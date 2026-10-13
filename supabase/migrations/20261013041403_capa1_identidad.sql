-- Capa 1 — Identidad, espacios e invitaciones (modelo canónico, D-032).
--
-- Migración base: reemplaza todo el esquema anterior (no había datos que conservar). Se conservan
-- los usuarios de Auth (auth.users no se toca) y, si existían, los hogares compartidos con sus
-- miembros activos. En una base nueva, la limpieza inicial no hace nada.
--
-- Modelo (D-030, D-032):
--   * Espacio = tenant. 'personal' (uno por usuario, un solo miembro, creado al registrarse) o
--     'shared' (el Hogar, opcional, uno por persona por ahora).
--   * Roles del Hogar: owner (administra) y editor (escribe). En el Personal, su dueño es owner.
--   * Solo CLP y solo Chile: el perfil no lleva país, moneda ni idioma.
--   * Las tablas viven en public con RLS; la API pública son funciones del esquema api (D-028).

-- ─────────────────────────────────────────────────────────────────────────────
-- 0. Limpieza del esquema anterior, conservando los hogares compartidos y sus miembros
-- ─────────────────────────────────────────────────────────────────────────────

create temp table _legacy_spaces (id uuid, name text, created_by uuid, created_at timestamptz);
create temp table _legacy_members (household_id uuid, user_id uuid, role text, joined_at timestamptz);

do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'households' and column_name = 'kind'
  ) and exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'household_members' and column_name = 'left_at'
  ) then
    execute $q$
      insert into _legacy_spaces
      select h.id, h.name, h.created_by, h.created_at
      from public.households h
      where h.kind = 'shared' and h.deleted_at is null
    $q$;
    execute $q$
      insert into _legacy_members
      select m.household_id, m.user_id,
             case when m.role = 'owner' then 'owner' else 'editor' end,
             m.joined_at
      from public.household_members m
      join _legacy_spaces s on s.id = m.household_id
      where m.left_at is null
    $q$;
  end if;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
drop schema if exists api cascade;

do $$
declare
  r record;
begin
  for r in select t.tablename from pg_tables t where t.schemaname = 'public' loop
    execute format('drop table if exists public.%I cascade', r.tablename);
  end loop;
  -- Funciones propias de public (las de extensiones no se tocan).
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
  loop
    execute format('drop function if exists %s cascade', r.sig);
  end loop;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Utilidades
-- ─────────────────────────────────────────────────────────────────────────────

create function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Tablas
-- ─────────────────────────────────────────────────────────────────────────────

create table public.profiles (
  id                      uuid primary key references auth.users (id) on delete cascade,
  display_name            text not null default '' check (char_length(display_name) <= 80),
  avatar_url              text check (avatar_url is null or char_length(avatar_url) <= 500),
  onboarding_completed_at timestamptz,
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now()
);
comment on table public.profiles is 'La persona (1:1 con auth.users). Los métodos de acceso viven en Auth.';

create table public.households (
  id         uuid primary key default gen_random_uuid(),
  name       text not null check (char_length(btrim(name)) between 1 and 80),
  kind       text not null check (kind in ('personal', 'shared')),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);
comment on table public.households is
  'Espacio = tenant (D-030). personal: el de created_by, un solo miembro; shared: el Hogar.';
create unique index households_personal_per_user_key
  on public.households (created_by) where kind = 'personal';
create index households_created_by_idx on public.households (created_by);

create table public.household_members (
  household_id uuid not null references public.households (id) on delete cascade,
  user_id      uuid not null references auth.users (id) on delete cascade,
  role         text not null check (role in ('owner', 'editor')),
  joined_at    timestamptz not null default now(),
  left_at      timestamptz,
  primary key (household_id, user_id)
);
comment on column public.household_members.left_at is
  'Baja lógica: con valor, ya no es miembro, pero su historial se conserva.';
create index household_members_active_idx
  on public.household_members (user_id, household_id) where left_at is null;

create table public.household_invites (
  id           uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households (id) on delete cascade,
  token_hash   text not null unique check (token_hash ~ '^[0-9a-f]{64}$'),
  created_by   uuid default auth.uid() references auth.users (id) on delete set null,
  created_at   timestamptz not null default now(),
  expires_at   timestamptz not null default (now() + interval '7 days'),
  accepted_at  timestamptz,
  accepted_by  uuid references auth.users (id) on delete set null,
  revoked_at   timestamptz,
  check ((accepted_at is null) = (accepted_by is null))
);
comment on table public.household_invites is
  'Invitaciones de un solo uso al Hogar. token_hash = sha256 del token; el token en claro no se guarda.';
create index household_invites_household_idx on public.household_invites (household_id, created_at desc);
create index household_invites_created_by_idx on public.household_invites (created_by);
create index household_invites_accepted_by_idx on public.household_invites (accepted_by);

create trigger profiles_set_updated_at before update on public.profiles
  for each row execute function public.set_updated_at();
create trigger households_set_updated_at before update on public.households
  for each row execute function public.set_updated_at();

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Helpers de autorización (definer: leen household_members sin recursión de RLS)
-- ─────────────────────────────────────────────────────────────────────────────

create function public.is_household_member(p_household_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.household_members m
    where m.household_id = p_household_id
      and m.user_id = (select auth.uid())
      and m.left_at is null
  );
$$;

create function public.is_household_owner(p_household_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.household_members m
    where m.household_id = p_household_id
      and m.user_id = (select auth.uid())
      and m.role = 'owner'
      and m.left_at is null
  );
$$;

-- Quien llama debe ser miembro activo; el otro puede haber salido (su nombre sigue en el historial).
create function public.shares_household_with(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.household_members mine
    join public.household_members theirs on theirs.household_id = mine.household_id
    where mine.user_id = (select auth.uid())
      and mine.left_at is null
      and theirs.user_id = p_user_id
  );
$$;

-- ¿El usuario actual tiene clave? (los que entraron solo con Google no la tienen).
create function public.current_user_has_password()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select u.encrypted_password is not null and u.encrypted_password <> ''
     from auth.users u where u.id = (select auth.uid())),
    false
  );
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Reglas de negocio en la DB
-- ─────────────────────────────────────────────────────────────────────────────

-- El espacio personal tiene un solo miembro: quien lo creó, como owner.
create function public.household_members_validate()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_kind text;
  v_owner uuid;
begin
  select h.kind, h.created_by into v_kind, v_owner
  from public.households h
  where h.id = new.household_id
  for update;

  if v_kind = 'personal' and (
    new.user_id is distinct from v_owner
    or new.role <> 'owner'
    or exists (
      select 1 from public.household_members m
      where m.household_id = new.household_id and m.user_id <> new.user_id
    )
  ) then
    raise exception 'El espacio personal tiene un solo miembro' using errcode = '23514';
  end if;
  return new;
end;
$$;

create trigger household_members_validate
  before insert or update on public.household_members
  for each row execute function public.household_members_validate();

-- Invitaciones: solo a hogares vigentes y máximo 5 pendientes por hogar.
create function public.household_invites_before_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1 from public.households h
    where h.id = new.household_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Las invitaciones solo aplican a un hogar' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('household_invites:' || new.household_id::text, 0));
  if (
    select count(*) from public.household_invites i
    where i.household_id = new.household_id
      and i.revoked_at is null and i.accepted_at is null and i.expires_at > now()
  ) >= 5 then
    raise exception 'Máximo 5 invitaciones pendientes por hogar' using errcode = 'P0001';
  end if;
  return new;
end;
$$;

create trigger household_invites_before_insert
  before insert on public.household_invites
  for each row execute function public.household_invites_before_insert();

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. Funciones internas (no expuestas a la API)
-- ─────────────────────────────────────────────────────────────────────────────

-- Idempotente: devuelve el espacio personal del usuario, creándolo si no existe.
create function public.ensure_personal_space(p_user_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  select h.id into v_id
  from public.households h
  where h.created_by = p_user_id and h.kind = 'personal';

  if v_id is null then
    insert into public.households (name, kind, created_by)
    values ('Personal', 'personal', p_user_id)
    on conflict (created_by) where kind = 'personal' do nothing
    returning id into v_id;

    if v_id is null then
      select h.id into v_id
      from public.households h
      where h.created_by = p_user_id and h.kind = 'personal';
    end if;
  end if;

  insert into public.household_members (household_id, user_id, role)
  values (v_id, p_user_id, 'owner')
  on conflict (household_id, user_id) do nothing;

  return v_id;
end;
$$;

-- Perfil y espacio personal al registrarse (Google o correo con clave).
create function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name, avatar_url)
  values (
    new.id,
    left(coalesce(
      nullif(btrim(new.raw_user_meta_data ->> 'full_name'), ''),
      nullif(btrim(new.raw_user_meta_data ->> 'name'), ''),
      split_part(new.email, '@', 1),
      ''
    ), 80),
    left(new.raw_user_meta_data ->> 'avatar_url', 500)
  )
  on conflict (id) do nothing;
  perform public.ensure_personal_space(new.id);
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Baja lógica de un miembro (las capas siguientes agregan aquí lo que corresponda a sus datos).
create function public.deactivate_household_member(p_household_id uuid, p_user_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.household_members m
  set left_at = now()
  where m.household_id = p_household_id and m.user_id = p_user_id and m.left_at is null;
  return found;
end;
$$;

-- Hogar del usuario activo (shared), si tiene.
create function public.active_household_of(p_user_id uuid)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select h.id
  from public.household_members m
  join public.households h on h.id = m.household_id
  where m.user_id = p_user_id and m.left_at is null and h.kind = 'shared' and h.deleted_at is null
  limit 1;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. Permisos y RLS de las tablas
-- ─────────────────────────────────────────────────────────────────────────────

revoke all on public.profiles, public.households, public.household_members, public.household_invites
  from anon, authenticated;

grant select on public.profiles to authenticated;
grant update (display_name) on public.profiles to authenticated;
grant select on public.households to authenticated;
grant update (name) on public.households to authenticated;
grant select on public.household_members to authenticated;
-- Sin token_hash: el hash nunca sale por la API.
grant select (id, household_id, created_by, created_at, expires_at, accepted_at, accepted_by, revoked_at)
  on public.household_invites to authenticated;
grant insert (household_id, token_hash) on public.household_invites to authenticated;
grant update (revoked_at) on public.household_invites to authenticated;

alter table public.profiles enable row level security;
alter table public.households enable row level security;
alter table public.household_members enable row level security;
alter table public.household_invites enable row level security;

create policy profiles_select on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or public.shares_household_with(id));
create policy profiles_update on public.profiles
  for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

create policy households_select on public.households
  for select to authenticated
  using (deleted_at is null and public.is_household_member(id));
create policy households_update on public.households
  for update to authenticated
  using (kind = 'shared' and public.is_household_owner(id))
  with check (kind = 'shared' and public.is_household_owner(id));

create policy household_members_select on public.household_members
  for select to authenticated
  using (public.is_household_member(household_id));

create policy household_invites_select on public.household_invites
  for select to authenticated using (public.is_household_member(household_id));
create policy household_invites_insert on public.household_invites
  for insert to authenticated
  with check (public.is_household_owner(household_id) and created_by = (select auth.uid()));
create policy household_invites_update on public.household_invites
  for update to authenticated
  using (
    public.is_household_owner(household_id)
    and revoked_at is null and accepted_at is null and expires_at > now()
  )
  with check (public.is_household_owner(household_id) and revoked_at is not null);

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.is_household_member(uuid) to authenticated;
grant execute on function public.is_household_owner(uuid) to authenticated;
grant execute on function public.shares_household_with(uuid) to authenticated;
grant execute on function public.current_user_has_password() to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- 7. API pública (esquema api, D-028)
-- ─────────────────────────────────────────────────────────────────────────────

create schema api;
comment on schema api is 'API pública de Financia (D-028): funciones expuestas por PostgREST en /rest/v1/rpc.';
revoke all on schema api from public, anon;
grant usage on schema api to authenticated;
alter default privileges in schema api revoke execute on functions from public;

-- Perfil del usuario actual.
create function api.me()
returns table (
  id uuid,
  display_name text,
  avatar_url text,
  email text,
  personal_space_id uuid,
  has_password boolean,
  onboarding_completed_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    p.id,
    p.display_name,
    p.avatar_url,
    (select auth.jwt()) ->> 'email',
    (
      select h.id
      from public.household_members m
      join public.households h on h.id = m.household_id
      where m.user_id = p.id and m.left_at is null and h.kind = 'personal' and h.deleted_at is null
      limit 1
    ),
    public.current_user_has_password(),
    p.onboarding_completed_at
  from public.profiles p
  where p.id = (select auth.uid());
$$;
comment on function api.me() is 'Perfil del usuario actual: email del JWT, su espacio Personal y si tiene clave.';

create function api.update_profile(p_display_name text)
returns table (
  id uuid,
  display_name text,
  avatar_url text,
  email text,
  personal_space_id uuid,
  has_password boolean,
  onboarding_completed_at timestamptz
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_name text := btrim(p_display_name);
begin
  if v_name is null or char_length(v_name) not between 1 and 80 then
    raise exception 'El nombre debe tener entre 1 y 80 caracteres' using errcode = '22023';
  end if;
  update public.profiles p set display_name = v_name where p.id = (select auth.uid());
  return query select * from api.me();
end;
$$;

-- Marca el onboarding como completado (idempotente: conserva la primera fecha).
create function api.complete_onboarding()
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update public.profiles p
  set onboarding_completed_at = coalesce(p.onboarding_completed_at, now())
  where p.id = (select auth.uid());
$$;

-- Espacios del usuario: primero el Personal, luego el Hogar.
create function api.my_spaces()
returns table (id uuid, name text, kind text, role text, member_count int, created_at timestamptz)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    h.id,
    h.name,
    h.kind,
    m.role,
    (select count(*)::int from public.household_members x where x.household_id = h.id and x.left_at is null),
    h.created_at
  from public.household_members m
  join public.households h on h.id = m.household_id
  where m.user_id = (select auth.uid()) and m.left_at is null and h.deleted_at is null
  order by (h.kind = 'personal') desc, h.created_at, h.id;
$$;

-- Miembros activos del espacio, el owner primero.
create function api.space_members(p_space_id uuid)
returns table (user_id uuid, display_name text, avatar_url text, role text)
language sql
stable
security invoker
set search_path = ''
as $$
  select m.user_id, p.display_name, p.avatar_url, m.role
  from public.household_members m
  left join public.profiles p on p.id = m.user_id
  where m.household_id = p_space_id and m.left_at is null
  order by (m.role = 'owner') desc, m.joined_at, m.user_id;
$$;

-- Crear el Hogar (definer: el creador aún no es miembro cuando se inserta). Uno por persona.
create function api.create_household(p_name text)
returns table (id uuid, name text, kind text, role text, member_count int, created_at timestamptz)
language plpgsql
volatile
security definer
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

  -- Serializa altas del mismo usuario (también con accept_invite).
  perform pg_advisory_xact_lock(hashtextextended('household_join:' || v_uid::text, 0));
  if public.active_household_of(v_uid) is not null then
    raise exception 'Ya perteneces a un hogar' using errcode = 'P0001';
  end if;

  insert into public.households (name, kind, created_by)
  values (v_name, 'shared', v_uid)
  returning households.id into v_id;
  insert into public.household_members (household_id, user_id, role)
  values (v_id, v_uid, 'owner');

  return query select s.* from api.my_spaces() s where s.id = v_id;
end;
$$;

-- Renombrar el Hogar (solo owner).
create function api.update_household(p_space_id uuid, p_name text)
returns table (id uuid, name text, kind text, role text, member_count int, created_at timestamptz)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_name text := btrim(p_name);
begin
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;
  if not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede renombrar el hogar' using errcode = '42501';
  end if;
  if v_name is null or char_length(v_name) not between 1 and 80 then
    raise exception 'El nombre del hogar debe tener entre 1 y 80 caracteres' using errcode = '22023';
  end if;

  update public.households h set name = v_name where h.id = p_space_id;
  return query select s.* from api.my_spaces() s where s.id = p_space_id;
end;
$$;

-- Crear invitación (el token se devuelve una sola vez; solo se guarda su hash).
create function api.create_invite(p_space_id uuid)
returns table (invite_id uuid, token text, expires_at timestamptz)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_token text;
  v_id uuid;
  v_expires timestamptz;
begin
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;
  if not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede invitar' using errcode = '42501';
  end if;

  -- 64 caracteres hex de gen_random_uuid (generador criptográfico).
  v_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');

  insert into public.household_invites (household_id, token_hash)
  values (p_space_id, encode(sha256(convert_to(v_token, 'UTF8')), 'hex'))
  returning household_invites.id, household_invites.expires_at into v_id, v_expires;

  return query select v_id, v_token, v_expires;
end;
$$;

create function api.list_invites(p_space_id uuid)
returns table (id uuid, created_by_name text, created_at timestamptz, expires_at timestamptz, status text)
language plpgsql
stable
security invoker
set search_path = ''
as $$
begin
  if not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede ver las invitaciones' using errcode = '42501';
  end if;

  return query
  select
    i.id,
    p.display_name,
    i.created_at,
    i.expires_at,
    case
      when i.revoked_at is not null then 'revoked'
      when i.accepted_at is not null then 'accepted'
      when i.expires_at <= now() then 'expired'
      else 'pending'
    end
  from public.household_invites i
  left join public.profiles p on p.id = i.created_by
  where i.household_id = p_space_id
  order by i.created_at desc, i.id;
end;
$$;

create function api.revoke_invite(p_invite_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_household uuid;
  v_pending boolean;
begin
  select i.household_id,
         i.revoked_at is null and i.accepted_at is null and i.expires_at > now()
  into v_household, v_pending
  from public.household_invites i
  where i.id = p_invite_id;

  if v_household is null then
    raise exception 'Invitación no encontrada' using errcode = 'P0002';
  end if;
  if not public.is_household_owner(v_household) then
    raise exception 'Solo el owner puede revocar invitaciones' using errcode = '42501';
  end if;
  if not v_pending then
    raise exception 'Solo se pueden revocar invitaciones pendientes' using errcode = 'P0001';
  end if;

  update public.household_invites i set revoked_at = now() where i.id = p_invite_id;
end;
$$;

-- Vista previa del enlace (definer: quien la abre aún no es miembro). Solo nombre del hogar,
-- quién invita, vencimiento y estado.
create function api.invite_preview(p_token text)
returns table (household_name text, inviter_name text, expires_at timestamptz, status text)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if (select auth.uid()) is null then
    raise exception 'Se requiere una sesión autenticada' using errcode = '28000';
  end if;
  if p_token is null or btrim(p_token) = '' then
    raise exception 'Falta el código de la invitación' using errcode = '22023';
  end if;

  return query
  select
    h.name,
    p.display_name,
    i.expires_at,
    case
      when i.revoked_at is not null or h.deleted_at is not null then 'revoked'
      when i.accepted_at is not null then 'accepted'
      when i.expires_at <= now() then 'expired'
      else 'pending'
    end
  from public.household_invites i
  join public.households h on h.id = i.household_id
  left join public.profiles p on p.id = i.created_by
  where i.token_hash = encode(sha256(convert_to(btrim(p_token), 'UTF8')), 'hex');

  if not found then
    raise exception 'La invitación no existe' using errcode = 'P0001';
  end if;
end;
$$;

-- Aceptar (definer: verifica el token por su hash y da de alta como editor).
create function api.accept_invite(p_token text)
returns table (id uuid, name text, kind text, role text, member_count int, created_at timestamptz)
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_invite public.household_invites;
  v_deleted timestamptz;
begin
  if v_uid is null then
    raise exception 'Se requiere una sesión autenticada' using errcode = '28000';
  end if;
  if p_token is null or btrim(p_token) = '' then
    raise exception 'Falta el código de la invitación' using errcode = '22023';
  end if;

  select * into v_invite
  from public.household_invites i
  where i.token_hash = encode(sha256(convert_to(btrim(p_token), 'UTF8')), 'hex')
  for update;
  if v_invite.id is null then
    raise exception 'La invitación no existe' using errcode = 'P0001';
  end if;

  select h.deleted_at into v_deleted from public.households h where h.id = v_invite.household_id;
  if v_invite.revoked_at is not null or v_deleted is not null then
    raise exception 'La invitación fue revocada' using errcode = 'P0001';
  end if;
  if v_invite.accepted_at is not null then
    raise exception 'La invitación ya fue usada' using errcode = 'P0001';
  end if;
  if v_invite.expires_at <= now() then
    raise exception 'La invitación venció' using errcode = 'P0001';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('household_join:' || v_uid::text, 0));
  if public.active_household_of(v_uid) is not null then
    raise exception 'Ya perteneces a un hogar' using errcode = 'P0001';
  end if;

  -- Alta o reingreso (reactiva la fila: su historial vuelve a quedar asociado).
  insert into public.household_members (household_id, user_id, role)
  values (v_invite.household_id, v_uid, 'editor')
  on conflict (household_id, user_id)
  do update set left_at = null, role = 'editor', joined_at = now();

  update public.household_invites i
  set accepted_at = now(), accepted_by = v_uid
  where i.id = v_invite.id;

  return query select s.* from api.my_spaces() s where s.id = v_invite.household_id;
end;
$$;

-- Quitar a un miembro (solo owner).
create function api.remove_member(p_space_id uuid, p_user_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;
  if v_uid is null or not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede quitar miembros' using errcode = '42501';
  end if;
  if p_user_id is null or p_user_id = v_uid then
    raise exception 'No puedes quitarte a ti mismo: usa salir del hogar' using errcode = '22023';
  end if;
  if not public.deactivate_household_member(p_space_id, p_user_id) then
    raise exception 'Esa persona no es miembro del hogar' using errcode = '22023';
  end if;
end;
$$;

-- Salir del Hogar. El owner solo sale si es el último (y entonces el hogar se borra).
create function api.leave_household(p_space_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role text;
begin
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;

  select m.role into v_role
  from public.household_members m
  where m.household_id = p_space_id and m.user_id = v_uid and m.left_at is null
  for update;
  if v_role is null then
    raise exception 'No perteneces a este hogar' using errcode = '42501';
  end if;

  if v_role = 'owner' then
    if exists (
      select 1 from public.household_members m
      where m.household_id = p_space_id and m.user_id <> v_uid and m.left_at is null
    ) then
      raise exception 'Transfiere la propiedad antes de salir del hogar' using errcode = 'P0001';
    end if;
    update public.households h set deleted_at = now() where h.id = p_space_id;
    update public.household_invites i
    set revoked_at = now()
    where i.household_id = p_space_id and i.revoked_at is null and i.accepted_at is null;
  end if;

  perform public.deactivate_household_member(p_space_id, v_uid);
end;
$$;

-- Transferir la propiedad: el owner actual pasa a editor.
create function api.transfer_ownership(p_space_id uuid, p_user_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;
  if v_uid is null or not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede transferir la propiedad' using errcode = '42501';
  end if;
  if p_user_id is null or p_user_id = v_uid then
    raise exception 'Elige a otro miembro del hogar' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.household_members m
    where m.household_id = p_space_id and m.user_id = p_user_id and m.left_at is null
  ) then
    raise exception 'Esa persona no es miembro del hogar' using errcode = '22023';
  end if;

  update public.household_members m set role = 'editor'
  where m.household_id = p_space_id and m.user_id = v_uid;
  update public.household_members m set role = 'owner'
  where m.household_id = p_space_id and m.user_id = p_user_id;
end;
$$;

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- 8. Usuarios existentes: perfil, espacio Personal y su Hogar (si tenían)
-- ─────────────────────────────────────────────────────────────────────────────

insert into public.profiles (id, display_name, avatar_url)
select
  u.id,
  left(coalesce(
    nullif(btrim(u.raw_user_meta_data ->> 'full_name'), ''),
    nullif(btrim(u.raw_user_meta_data ->> 'name'), ''),
    split_part(u.email, '@', 1),
    ''
  ), 80),
  left(u.raw_user_meta_data ->> 'avatar_url', 500)
from auth.users u
on conflict (id) do nothing;

do $$
declare
  v_user uuid;
begin
  for v_user in select u.id from auth.users u loop
    perform public.ensure_personal_space(v_user);
  end loop;
end;
$$;

insert into public.households (id, name, kind, created_by, created_at)
select s.id, s.name, 'shared', s.created_by, s.created_at
from _legacy_spaces s
where exists (select 1 from _legacy_members m join auth.users u on u.id = m.user_id where m.household_id = s.id);

insert into public.household_members (household_id, user_id, role, joined_at)
select m.household_id, m.user_id, m.role, m.joined_at
from _legacy_members m
join public.households h on h.id = m.household_id
join auth.users u on u.id = m.user_id;

drop table _legacy_members;
drop table _legacy_spaces;
