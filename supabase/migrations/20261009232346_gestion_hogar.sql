-- Issue #9 — Gestión del hogar: renombrar, invitar con enlace, unirse, quitar, salir y transferir.
--
-- Baja lógica de miembros: household_members.left_at. La fila se conserva, así que las FK compuestas
-- de transactions.paid_by, settlements (from_user/to_user) y period_incomes siguen válidas y el
-- historial no se pierde. Los helpers is_household_member / is_household_owner exigen left_at nulo y
-- toda la RLS pasa por ellos: quien sale pierde el acceso de inmediato. Volver con una invitación
-- reactiva la misma fila (la historia se reconecta).

-- ─────────────────────────────────────────────────────────────────────────────
-- Baja lógica
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.household_members add column left_at timestamptz;
comment on column public.household_members.left_at is
  'Baja lógica (issue #9): con valor, la persona ya no es miembro, pero su historial se conserva.';
create index household_members_active_idx
  on public.household_members (user_id, household_id) where left_at is null;

create or replace function public.is_household_member(p_household_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.household_members m
    where m.household_id = p_household_id
      and m.user_id = (select auth.uid())
      and m.left_at is null
  );
$$;

create or replace function public.is_household_owner(p_household_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.household_members m
    where m.household_id = p_household_id
      and m.user_id = (select auth.uid())
      and m.role = 'owner'
      and m.left_at is null
  );
$$;

-- Quien llama debe ser miembro activo; el otro puede haber salido (su nombre sigue visible en el
-- historial del hogar). Quien salió ya no ve los perfiles del hogar.
create or replace function public.shares_household_with(p_user_id uuid)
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

-- Da de baja a un miembro conservando su historial. Uso interno (lo llaman las funciones de la API
-- que ya verificaron permisos); no es ejecutable por la API.
create or replace function public.deactivate_household_member(p_household_id uuid, p_user_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.household_members m
  set left_at = now()
  where m.household_id = p_household_id
    and m.user_id = p_user_id
    and m.left_at is null;
  if not found then
    return false;
  end if;

  -- Sus cuentas del hogar pasan a ser conjuntas.
  update public.accounts a
  set owner_id = null
  where a.household_id = p_household_id and a.owner_id = p_user_id;

  -- Su regla de pago es configuración, no historia: sin ella, los períodos nuevos no le esperan ingresos.
  delete from public.member_pay_rules r
  where r.household_id = p_household_id and r.user_id = p_user_id;

  return true;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Invitaciones (solo se guarda el hash SHA-256 del token)
-- ─────────────────────────────────────────────────────────────────────────────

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
  'Invitaciones de un solo uso a un hogar (issue #9). token_hash = sha256 del token; el token en claro no se guarda.';
create index household_invites_household_idx on public.household_invites (household_id, created_at desc);
create index household_invites_created_by_idx on public.household_invites (created_by);
create index household_invites_accepted_by_idx on public.household_invites (accepted_by);

-- Solo hogares vigentes y máximo 5 pendientes por hogar (también para escrituras directas).
create or replace function public.household_invites_before_insert()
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
    select count(*)
    from public.household_invites i
    where i.household_id = new.household_id
      and i.revoked_at is null
      and i.accepted_at is null
      and i.expires_at > now()
  ) >= 5 then
    raise exception 'Máximo 5 invitaciones pendientes por hogar' using errcode = 'P0001';
  end if;
  return new;
end;
$$;

create trigger household_invites_before_insert
  before insert on public.household_invites
  for each row execute function public.household_invites_before_insert();

alter table public.household_invites enable row level security;
revoke all on public.household_invites from anon, authenticated;
-- Sin token_hash: el hash nunca sale por la API, ni siquiera a quien creó la invitación.
grant select (id, household_id, created_by, created_at, expires_at, accepted_at, accepted_by, revoked_at)
  on public.household_invites to authenticated;
-- created_by y expires_at no se pueden fijar desde el cliente (los ponen los defaults).
grant insert (household_id, token_hash) on public.household_invites to authenticated;
grant update (revoked_at) on public.household_invites to authenticated;

create policy household_invites_select on public.household_invites
  for select to authenticated using (public.is_household_member(household_id));
create policy household_invites_insert on public.household_invites
  for insert to authenticated
  with check (public.is_household_owner(household_id) and created_by = (select auth.uid()));
-- Solo se revocan las pendientes.
create policy household_invites_update on public.household_invites
  for update to authenticated
  using (
    public.is_household_owner(household_id)
    and revoked_at is null and accepted_at is null and expires_at > now()
  )
  with check (public.is_household_owner(household_id) and revoked_at is not null);

-- ─────────────────────────────────────────────────────────────────────────────
-- Funciones existentes que deben respetar left_at
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.me()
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
        and m.left_at is null
        and h.kind = 'personal'
        and h.deleted_at is null
      limit 1
    )
  from public.profiles p
  where p.id = (select auth.uid());
$$;

create or replace function api.my_spaces()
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
  where m.user_id = (select auth.uid())
    and m.left_at is null
    and h.deleted_at is null
  order by (h.kind = 'personal') desc, h.created_at, h.id;
$$;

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
    (select count(*)::int from public.household_members x where x.household_id = h.id and x.left_at is null),
    h.created_at
  from public.household_members m
  join public.households h on h.id = m.household_id
  where m.user_id = (select auth.uid())
    and m.left_at is null
    and h.kind = 'shared'
    and h.deleted_at is null
  order by h.created_at, h.id;
$$;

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

  -- Serializa las altas del mismo usuario (también con accept_invite).
  perform pg_advisory_xact_lock(hashtextextended('api.create_household:' || v_uid::text, 0));

  if exists (
    select 1
    from public.household_members m
    join public.households h on h.id = m.household_id
    where m.user_id = v_uid
      and m.left_at is null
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

create or replace function api.space_members(p_space_id uuid)
returns table (user_id uuid, display_name text, avatar_url text, role text)
language sql
stable
security invoker
set search_path = ''
as $$
  select m.user_id, p.display_name, p.avatar_url, m.role
  from public.household_members m
  left join public.profiles p on p.id = m.user_id
  where m.household_id = p_space_id
    and m.left_at is null
  order by (m.role = 'owner') desc, m.joined_at, m.user_id;
$$;

-- Titular de cuentas: solo miembros activos.
create or replace function public.accounts_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_kind text;
begin
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.household_id := old.household_id;
    new.created_at := old.created_at;
  end if;

  new.name := btrim(new.name);
  if new.name is null or char_length(new.name) not between 1 and 60 then
    raise exception 'El nombre de la cuenta debe tener entre 1 y 60 caracteres' using errcode = '22023';
  end if;

  if new.type is null or new.type not in ('debit', 'credit', 'cash', 'savings') then
    raise exception 'Tipo de cuenta inválido (debit, credit, cash o savings)' using errcode = '22023';
  end if;

  if new.currency is null or new.currency not in ('CLP', 'USD') then
    raise exception 'Moneda inválida (CLP o USD)' using errcode = '22023';
  end if;

  -- Institución: del catálogo (activa) o nombre libre; en efectivo, ambos son opcionales.
  if new.institution_id is not null then
    if not exists (
      select 1 from public.institutions i
      where i.id = new.institution_id
        and (i.active or (tg_op = 'UPDATE' and new.institution_id = old.institution_id))
    ) then
      raise exception 'Institución desconocida' using errcode = '22023';
    end if;
    new.bank := null;
  else
    new.bank := nullif(btrim(new.bank), '');
    if new.bank is null and new.type <> 'cash' then
      raise exception 'Elige una institución o escribe su nombre' using errcode = '22023';
    end if;
    if char_length(new.bank) > 40 then
      raise exception 'El nombre de la institución debe tener hasta 40 caracteres' using errcode = '22023';
    end if;
  end if;

  -- Campos de crédito.
  if new.type = 'credit' then
    if new.statement_day is null or new.due_day is null then
      raise exception 'Una tarjeta de crédito requiere día de facturación y día de pago' using errcode = '22023';
    end if;
    if new.statement_day not between 1 and 31 or new.due_day not between 1 and 31 then
      raise exception 'Los días de facturación y de pago van del 1 al 31' using errcode = '22023';
    end if;
    if new.credit_limit is not null and new.credit_limit < 0 then
      raise exception 'El cupo no puede ser negativo' using errcode = '22023';
    end if;
  elsif new.credit_limit is not null or new.statement_day is not null or new.due_day is not null then
    raise exception 'Cupo, facturación y pago solo aplican a tarjetas de crédito' using errcode = '22023';
  end if;

  -- Saldo inicial: obligatorio; puede ser negativo (tarjetas, sobregiros).
  if new.initial_balance is null then
    raise exception 'El saldo inicial es obligatorio' using errcode = '22023';
  end if;

  -- Titular (miembros activos).
  select h.kind into v_kind from public.households h where h.id = new.household_id;
  if v_kind = 'personal' then
    select m.user_id into new.owner_id
    from public.household_members m
    where m.household_id = new.household_id and m.left_at is null
    limit 1;
  elsif new.owner_id is not null and not exists (
    select 1 from public.household_members m
    where m.household_id = new.household_id and m.user_id = new.owner_id and m.left_at is null
  ) then
    raise exception 'El titular debe ser miembro del espacio' using errcode = '22023';
  end if;

  return new;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- API de gestión del hogar (contrato del issue #9)
-- ─────────────────────────────────────────────────────────────────────────────

-- Renombrar (invoker: la RLS ya permite al owner editar el nombre).
create function api.update_household(p_space_id uuid, p_name text)
returns table (id uuid, name text, kind text, role text, member_count int, created_at timestamptz)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_kind text;
  v_name text := btrim(p_name);
begin
  select h.kind into v_kind from public.households h where h.id = p_space_id and h.deleted_at is null;
  if v_kind = 'personal' then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;
  if not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede renombrar el hogar' using errcode = '42501';
  end if;
  if v_name is null or char_length(v_name) not between 1 and 80 then
    raise exception 'El nombre del hogar debe tener entre 1 y 80 caracteres' using errcode = '22023';
  end if;

  update public.households h set name = v_name where h.id = p_space_id;

  return query
  select ms.id, ms.name, ms.kind, ms.role, ms.member_count, ms.created_at
  from api.my_spaces() ms
  where ms.id = p_space_id;
end;
$$;

-- Crear invitación (invoker: inserta bajo RLS; el trigger valida hogar y máximo de pendientes).
create function api.create_invite(p_space_id uuid)
returns table (invite_id uuid, token text, expires_at timestamptz)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_kind text;
  v_token text;
  v_id uuid;
  v_expires timestamptz;
begin
  select h.kind into v_kind from public.households h where h.id = p_space_id and h.deleted_at is null;
  if v_kind = 'personal' then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;
  if not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede invitar' using errcode = '42501';
  end if;

  -- 64 caracteres hex de gen_random_uuid (generador criptográfico; 244 bits aleatorios).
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
declare
  v_kind text;
begin
  select h.kind into v_kind from public.households h where h.id = p_space_id and h.deleted_at is null;
  if v_kind = 'personal' then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;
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
  v_status text;
begin
  select
    i.household_id,
    case
      when i.revoked_at is not null then 'revoked'
      when i.accepted_at is not null then 'accepted'
      when i.expires_at <= now() then 'expired'
      else 'pending'
    end
  into v_household, v_status
  from public.household_invites i
  where i.id = p_invite_id;

  if v_household is null then
    raise exception 'Invitación no encontrada' using errcode = 'P0002';
  end if;
  if not public.is_household_owner(v_household) then
    raise exception 'Solo el owner puede revocar invitaciones' using errcode = '42501';
  end if;
  if v_status <> 'pending' then
    raise exception 'Solo se pueden revocar invitaciones pendientes' using errcode = 'P0001';
  end if;

  update public.household_invites i set revoked_at = now() where i.id = p_invite_id;
end;
$$;

-- Vista previa del enlace (definer: quien la abre aún no es miembro y no puede leer el hogar por RLS).
-- Solo expone el nombre del hogar, quién invita, el vencimiento y el estado.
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

-- Aceptar (definer: verifica el token por su hash y da de alta en household_members, que no tiene
-- grants de escritura para la API).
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

  -- Mismo lock que api.create_household: un usuario no termina en dos hogares.
  perform pg_advisory_xact_lock(hashtextextended('api.create_household:' || v_uid::text, 0));
  if exists (
    select 1
    from public.household_members m
    join public.households h on h.id = m.household_id
    where m.user_id = v_uid
      and m.left_at is null
      and h.kind = 'shared'
      and h.deleted_at is null
  ) then
    raise exception 'Ya perteneces a un hogar' using errcode = 'P0001';
  end if;

  -- Alta o reingreso (reactiva la fila: su historial anterior vuelve a quedar asociado).
  insert into public.household_members (household_id, user_id, role)
  values (v_invite.household_id, v_uid, 'member')
  on conflict (household_id, user_id)
  do update set left_at = null, role = 'member', joined_at = now();

  update public.household_invites i
  set accepted_at = now(), accepted_by = v_uid
  where i.id = v_invite.id;

  return query
  select ms.id, ms.name, ms.kind, ms.role, ms.member_count, ms.created_at
  from api.my_spaces() ms
  where ms.id = v_invite.household_id;
end;
$$;

-- Quitar a un miembro (definer: escribe en household_members; verifica que quien llama sea owner).
create function api.remove_member(p_space_id uuid, p_user_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_kind text;
begin
  select h.kind into v_kind from public.households h where h.id = p_space_id and h.deleted_at is null;
  if v_kind = 'personal' then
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

-- Salir (definer: escribe en household_members y, si es el último, borra el hogar).
create function api.leave_household(p_space_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_kind text;
  v_role text;
begin
  select h.kind into v_kind from public.households h where h.id = p_space_id and h.deleted_at is null;
  if v_kind = 'personal' then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;

  select m.role into v_role
  from public.household_members m
  join public.households h on h.id = m.household_id
  where m.household_id = p_space_id
    and m.user_id = v_uid
    and m.left_at is null
    and h.deleted_at is null
  for update of m;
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
    -- Único miembro: el hogar se borra (lógico) y sus invitaciones pendientes se revocan.
    update public.households h set deleted_at = now() where h.id = p_space_id;
    update public.household_invites i
    set revoked_at = now()
    where i.household_id = p_space_id and i.revoked_at is null and i.accepted_at is null;
  end if;

  perform public.deactivate_household_member(p_space_id, v_uid);
end;
$$;

-- Transferir la propiedad (definer: cambia roles en household_members).
create function api.transfer_ownership(p_space_id uuid, p_user_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_kind text;
begin
  select h.kind into v_kind from public.households h where h.id = p_space_id and h.deleted_at is null;
  if v_kind = 'personal' then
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

  update public.household_members m
  set role = 'member'
  where m.household_id = p_space_id and m.user_id = v_uid;
  update public.household_members m
  set role = 'owner'
  where m.household_id = p_space_id and m.user_id = p_user_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Permisos
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on function public.deactivate_household_member(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.household_invites_before_insert() from public, anon, authenticated;

revoke execute on function api.update_household(uuid, text) from public, anon;
revoke execute on function api.create_invite(uuid) from public, anon;
revoke execute on function api.list_invites(uuid) from public, anon;
revoke execute on function api.revoke_invite(uuid) from public, anon;
revoke execute on function api.invite_preview(text) from public, anon;
revoke execute on function api.accept_invite(text) from public, anon;
revoke execute on function api.remove_member(uuid, uuid) from public, anon;
revoke execute on function api.leave_household(uuid) from public, anon;
revoke execute on function api.transfer_ownership(uuid, uuid) from public, anon;
grant execute on function api.update_household(uuid, text) to authenticated;
grant execute on function api.create_invite(uuid) to authenticated;
grant execute on function api.list_invites(uuid) to authenticated;
grant execute on function api.revoke_invite(uuid) to authenticated;
grant execute on function api.invite_preview(text) to authenticated;
grant execute on function api.accept_invite(text) to authenticated;
grant execute on function api.remove_member(uuid, uuid) to authenticated;
grant execute on function api.leave_household(uuid) to authenticated;
grant execute on function api.transfer_ownership(uuid, uuid) to authenticated;
