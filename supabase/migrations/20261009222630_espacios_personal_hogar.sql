-- Issue #3 — Espacio Personal y espacio Hogar (D-030).
-- El espacio es el tenant: households.kind = 'personal' (uno por usuario, un solo miembro, creado al
-- registrarse) o 'shared' (el Hogar, opcional). Se retira lo privado dentro del hogar (D-030 punto 7,
-- revisa D-024 puntos 1 a 3): el Hogar solo tiene lo compartido.

-- ─────────────────────────────────────────────────────────────────────────────
-- Tipo de espacio
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.households
  add column kind text not null default 'shared' check (kind in ('personal', 'shared'));
comment on column public.households.kind is
  'personal: espacio propio de created_by (un solo miembro); shared: el Hogar (D-030).';

-- Un solo espacio personal por usuario.
create unique index households_personal_per_user_key
  on public.households (created_by)
  where kind = 'personal';

-- Un espacio personal tiene un solo miembro: quien lo creó.
create or replace function public.household_members_validate()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_kind text;
  v_owner uuid;
begin
  -- Bloquea el espacio para serializar altas concurrentes.
  select h.kind, h.created_by into v_kind, v_owner
  from public.households h
  where h.id = new.household_id
  for update;

  if v_kind = 'personal' and (
    new.user_id is distinct from v_owner
    or exists (
      select 1
      from public.household_members m
      where m.household_id = new.household_id
        and m.user_id <> new.user_id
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

-- ─────────────────────────────────────────────────────────────────────────────
-- Grupos por defecto: los mismos 3 para ambos tipos (sin grupo personal, D-030 punto 7)
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function public.create_default_groups()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.category_groups (household_id, kind, name, sort) values
    (new.id, 'fixed', 'Obligatorios', 1),
    (new.id, 'variable', 'Día a día', 2),
    (new.id, 'savings', 'Ahorro y metas', 3)
  on conflict (household_id, kind) do nothing;
  return new;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Se retira lo privado dentro del hogar
-- ─────────────────────────────────────────────────────────────────────────────

drop trigger if exists household_members_create_personal_category on public.household_members;
drop function if exists public.create_personal_category();

-- Limpieza: sobres personales sin movimientos, asignaciones ni metas, y grupos personales vacíos.
-- Lo que tenga datos se conserva (y las constraints de abajo quedan sin validar hasta revisarlo).
delete from public.categories c
where c.visibility = 'private'
  and not exists (select 1 from public.transactions t where t.category_id = c.id)
  and not exists (select 1 from public.budget_allocations a where a.category_id = c.id)
  and not exists (select 1 from public.goals g where g.category_id = c.id);

delete from public.category_groups g
where g.kind = 'personal'
  and not exists (select 1 from public.categories c where c.group_id = g.id);

-- Desde ahora, grupos, sobres y movimientos solo compartidos. NOT VALID: aplican a filas nuevas y
-- modificadas; se validan aquí mismo si no quedan restos de lo anterior.
alter table public.category_groups
  add constraint category_groups_no_personal check (kind <> 'personal') not valid;
alter table public.categories
  add constraint categories_shared_only check (visibility = 'shared') not valid;
alter table public.transactions
  add constraint transactions_shared_only check (visibility = 'shared') not valid;

do $$
begin
  if not exists (select 1 from public.category_groups where kind = 'personal') then
    alter table public.category_groups validate constraint category_groups_no_personal;
  end if;
  if not exists (select 1 from public.categories where visibility <> 'shared') then
    alter table public.categories validate constraint categories_shared_only;
  end if;
  if not exists (select 1 from public.transactions where visibility <> 'shared') then
    alter table public.transactions validate constraint transactions_shared_only;
  end if;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Espacio personal automático
-- ─────────────────────────────────────────────────────────────────────────────

-- Idempotente: devuelve el espacio personal del usuario, creándolo si no existe. Uso interno
-- (trigger de registro y backfill); no se expone a la API.
create or replace function public.ensure_personal_space(p_user_id uuid)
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

create or replace function public.handle_new_user()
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
      new.raw_user_meta_data ->> 'full_name',
      new.raw_user_meta_data ->> 'name',
      split_part(new.email, '@', 1),
      ''
    ), 80),
    left(new.raw_user_meta_data ->> 'avatar_url', 500)
  );
  perform public.ensure_personal_space(new.id);
  return new;
end;
$$;

-- Backfill: usuarios que ya existían.
do $$
declare
  v_user uuid;
begin
  for v_user in select u.id from auth.users u loop
    perform public.ensure_personal_space(v_user);
  end loop;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Crear hogar: siempre shared
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function public.create_household(p_name text)
returns public.households
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_household public.households;
begin
  if v_uid is null then
    raise exception 'Se requiere una sesión autenticada' using errcode = '28000';
  end if;

  insert into public.households (name, kind, created_by)
  values (btrim(p_name), 'shared', v_uid)
  returning * into v_household;

  insert into public.household_members (household_id, user_id, role)
  values (v_household.id, v_uid, 'owner');

  return v_household;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- API (contrato del issue #3)
-- ─────────────────────────────────────────────────────────────────────────────

-- me(): se agrega personal_space_id (cambia el tipo de retorno: drop + create).
drop function api.me();

create function api.me()
returns table (id uuid, display_name text, avatar_url text, email text, personal_space_id uuid)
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
      where m.user_id = p.id
        and h.kind = 'personal'
        and h.deleted_at is null
      limit 1
    )
  from public.profiles p
  where p.id = (select auth.uid());
$$;
comment on function api.me() is 'Una fila con el perfil del usuario actual; email sale del JWT; personal_space_id es su espacio Personal.';

-- my_spaces(): todos los espacios del usuario, primero el personal.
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
    (select count(*)::int from public.household_members x where x.household_id = h.id),
    h.created_at
  from public.household_members m
  join public.households h on h.id = m.household_id
  where m.user_id = (select auth.uid())
    and h.deleted_at is null
  order by (h.kind = 'personal') desc, h.created_at, h.id;
$$;
comment on function api.my_spaces() is 'Espacios del usuario (D-030): primero el Personal, luego los hogares por created_at.';

-- my_households(): misma firma; ahora solo hogares (shared).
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
    and h.kind = 'shared'
    and h.deleted_at is null
  order by h.created_at, h.id;
$$;
comment on function api.my_households() is 'Hogares (shared) donde el usuario es miembro, con su rol y el número de miembros.';

-- create_household(): misma firma; "Ya perteneces a un hogar" cuenta solo los shared.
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
      and h.kind = 'shared'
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

-- ─────────────────────────────────────────────────────────────────────────────
-- Permisos
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on function public.household_members_validate() from public, anon, authenticated;
revoke execute on function public.ensure_personal_space(uuid) from public, anon, authenticated;

revoke execute on function api.me() from public, anon;
revoke execute on function api.my_spaces() from public, anon;
grant execute on function api.me() to authenticated;
grant execute on function api.my_spaces() to authenticated;
