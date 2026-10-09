-- Issue #1 — Primeras funciones de la API pública (D-028): perfil, hogares y crear hogar.
-- Reglas: el esquema api solo tiene funciones security invoker (la RLS de public sigue aplicando),
-- con search_path vacío y execute solo para authenticated. Nada para anon.

-- ─────────────────────────────────────────────────────────────────────────────
-- Esquema
-- ─────────────────────────────────────────────────────────────────────────────

create schema if not exists api;
comment on schema api is 'API pública de Financia (D-028): funciones expuestas por PostgREST en /rest/v1/rpc.';

revoke all on schema api from public, anon;
grant usage on schema api to authenticated;

-- Las funciones futuras de api no quedan ejecutables por public (incluye anon) por defecto:
-- cada una declara su grant explícito.
alter default privileges in schema api revoke execute on functions from public;

-- ─────────────────────────────────────────────────────────────────────────────
-- api.me(): perfil del usuario actual
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.me()
returns table (id uuid, display_name text, avatar_url text, email text)
language sql
stable
security invoker
set search_path = ''
as $$
  select p.id, p.display_name, p.avatar_url, (select auth.jwt()) ->> 'email'
  from public.profiles p
  where p.id = (select auth.uid());
$$;
comment on function api.me() is 'Una fila con el perfil del usuario actual; email sale del JWT.';

-- ─────────────────────────────────────────────────────────────────────────────
-- api.my_households(): hogares del usuario actual (no borrados)
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.my_households()
returns table (id uuid, name text, role text, member_count int, created_at timestamptz)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    h.id,
    h.name,
    m.role,
    (select count(*)::int from public.household_members x where x.household_id = h.id),
    h.created_at
  from public.household_members m
  join public.households h on h.id = m.household_id
  where m.user_id = (select auth.uid())
    and h.deleted_at is null
  order by h.created_at, h.id;
$$;
comment on function api.my_households() is 'Hogares donde el usuario es miembro, con su rol y el número de miembros.';

-- ─────────────────────────────────────────────────────────────────────────────
-- api.create_household(p_name): crea el hogar del usuario (uno por persona, por ahora)
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.create_household(p_name text)
returns table (id uuid, name text, role text, member_count int, created_at timestamptz)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_name text := btrim(p_name);
  v_id uuid;
begin
  if v_uid is null then
    raise exception 'Se requiere una sesión autenticada' using errcode = '28000';
  end if;

  if v_name is null or char_length(v_name) not between 1 and 80 then
    raise exception 'El nombre del hogar debe tener entre 1 y 80 caracteres' using errcode = '22023';
  end if;

  -- Serializa las altas del mismo usuario (dos clics seguidos no crean dos hogares).
  perform pg_advisory_xact_lock(hashtextextended('api.create_household:' || v_uid::text, 0));

  if exists (
    select 1
    from public.household_members m
    join public.households h on h.id = m.household_id
    where m.user_id = v_uid
      and h.deleted_at is null
  ) then
    raise exception 'Ya perteneces a un hogar' using errcode = 'P0001';
  end if;

  select h.id into v_id
  from public.create_household(v_name) h;

  return query
  select mh.id, mh.name, mh.role, mh.member_count, mh.created_at
  from api.my_households() mh
  where mh.id = v_id;
end;
$$;
comment on function api.create_household(text) is 'Crea un hogar con quien llama como owner (y sus 4 grupos). Errores: 22023 nombre inválido; P0001 ya pertenece a un hogar.';

-- ─────────────────────────────────────────────────────────────────────────────
-- Permisos: execute solo para authenticated
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on function api.me() from public, anon;
revoke execute on function api.my_households() from public, anon;
revoke execute on function api.create_household(text) from public, anon;
grant execute on function api.me() to authenticated;
grant execute on function api.my_households() to authenticated;
grant execute on function api.create_household(text) to authenticated;
