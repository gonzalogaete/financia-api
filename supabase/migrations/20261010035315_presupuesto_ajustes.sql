-- Issue #14 (ajustes del PM):
-- 1. api.my_spaces agrega cycle_start_day e income_lookahead_days al final. Las funciones que
--    devuelven "la fila de my_spaces" (update_household, accept_invite, update_cycle) se recrean con
--    las mismas columnas. api.create_household no cambia: devuelve la forma de my_households (issue #1).
-- 2. api.period_funded_by(p_space_id, p_date): período (existente o calculado, sin crearlo) que
--    financia un pago en esa fecha.
-- 3. api.period_incomes agrega rule (regla de pago del miembro con esa etiqueta); upsert_income,
--    confirm_income y unconfirm_income devuelven la misma fila.
-- 4. api.set_pay_rule: p_day default null (y, por regla de Postgres, p_label y p_expected_amount
--    también llevan default: 'Sueldo' y 0, como upsert_income).

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. my_spaces con ciclo y anticipación
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.update_household(uuid, text);
drop function api.accept_invite(text);
drop function api.update_cycle(uuid, smallint, smallint);
drop function api.my_spaces();

create function api.my_spaces()
returns table (
  id uuid, name text, kind text, role text, member_count int, created_at timestamptz,
  cycle_start_day smallint, income_lookahead_days smallint
)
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
    h.created_at,
    h.cycle_start_day,
    h.income_lookahead_days
  from public.household_members m
  join public.households h on h.id = m.household_id
  where m.user_id = (select auth.uid())
    and m.left_at is null
    and h.deleted_at is null
  order by (h.kind = 'personal') desc, h.created_at, h.id;
$$;
comment on function api.my_spaces() is 'Espacios del usuario (D-030): primero el Personal, luego los hogares; con su ciclo.';

create function api.update_household(p_space_id uuid, p_name text)
returns table (
  id uuid, name text, kind text, role text, member_count int, created_at timestamptz,
  cycle_start_day smallint, income_lookahead_days smallint
)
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
  select ms.* from api.my_spaces() ms where ms.id = p_space_id;
end;
$$;

-- Aceptar (definer: verifica el token por su hash y da de alta en household_members, que no tiene
-- grants de escritura para la API). Mismo cuerpo que en el issue #9; solo cambia la fila devuelta.
create function api.accept_invite(p_token text)
returns table (
  id uuid, name text, kind text, role text, member_count int, created_at timestamptz,
  cycle_start_day smallint, income_lookahead_days smallint
)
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
  select ms.* from api.my_spaces() ms where ms.id = v_invite.household_id;
end;
$$;

create function api.update_cycle(p_space_id uuid, p_cycle_start_day smallint, p_income_lookahead_days smallint)
returns table (
  id uuid, name text, kind text, role text, member_count int, created_at timestamptz,
  cycle_start_day smallint, income_lookahead_days smallint
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  if p_space_id is null or not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede cambiar el ciclo' using errcode = '42501';
  end if;
  if p_cycle_start_day is null or p_cycle_start_day not between 1 and 28 then
    raise exception 'El día de inicio del ciclo va del 1 al 28' using errcode = '22023';
  end if;
  if p_income_lookahead_days is null or p_income_lookahead_days not between 0 and 15 then
    raise exception 'La anticipación de ingresos va de 0 a 15 días' using errcode = '22023';
  end if;

  update public.households h
  set cycle_start_day = p_cycle_start_day,
      income_lookahead_days = p_income_lookahead_days
  where h.id = p_space_id;

  return query
  select ms.* from api.my_spaces() ms where ms.id = p_space_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Período que financia un pago (sin crearlo)
-- ─────────────────────────────────────────────────────────────────────────────

-- El período que contiene p_date + income_lookahead_days. Si existe, ese; si no, el que crearía
-- ensure_period (mismo cálculo y mismos ajustes para no pisar períodos existentes). 0 filas si quien
-- llama no es miembro del espacio.
create function api.period_funded_by(p_space_id uuid, p_date date)
returns table (starts_on date, ends_on date)
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_cycle smallint;
  v_lookahead smallint;
  v_target date;
  v_start date;
  v_end date;
  v_prev_end date;
  v_next_start date;
begin
  if p_date is null then
    raise exception 'Falta la fecha' using errcode = '22023';
  end if;

  select h.cycle_start_day, h.income_lookahead_days into v_cycle, v_lookahead
  from public.households h
  where h.id = p_space_id and h.deleted_at is null;
  if v_cycle is null then
    return;
  end if;

  v_target := p_date + v_lookahead;

  select p.starts_on, p.ends_on into v_start, v_end
  from public.budget_periods p
  where p.household_id = p_space_id and v_target between p.starts_on and p.ends_on;
  if v_start is not null then
    return query select v_start, v_end;
    return;
  end if;

  v_start := public.cycle_start_for(v_target, v_cycle);
  v_end := (v_start + interval '1 month')::date - 1;

  select max(p.ends_on) into v_prev_end
  from public.budget_periods p
  where p.household_id = p_space_id and p.starts_on < v_target;
  if v_prev_end is not null and v_prev_end >= v_start then
    v_start := v_prev_end + 1;
  end if;

  select min(p.starts_on) into v_next_start
  from public.budget_periods p
  where p.household_id = p_space_id and p.starts_on > v_target;
  if v_next_start is not null then
    v_end := least(v_end, v_next_start - 1);
  end if;

  return query select v_start, v_end;
end;
$$;
comment on function api.period_funded_by(uuid, date) is
  'Período que financia un pago en p_date (el que contiene p_date + income_lookahead_days); no lo crea.';

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. period_incomes con la regla de pago
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.upsert_income(uuid, uuid, uuid, text, bigint);
drop function api.confirm_income(uuid, bigint, date, boolean);
drop function api.unconfirm_income(uuid);
drop function api.period_incomes(uuid);

create function api.period_incomes(p_period_id uuid)
returns table (
  id uuid, user_id uuid, user_name text, label text, expected_amount bigint, expected_on date,
  received_amount bigint, received_on date, status text, rule text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    i.id,
    i.user_id,
    p.display_name,
    i.label,
    i.expected_amount,
    i.expected_on,
    i.received_amount,
    i.received_on,
    case when i.received_amount is null then 'expected' else 'confirmed' end,
    r.rule
  from public.period_incomes i
  left join public.profiles p on p.id = i.user_id
  left join public.member_pay_rules r
    on r.household_id = i.household_id and r.user_id = i.user_id and r.label = i.label
  where i.period_id = p_period_id
  order by coalesce(i.received_on, i.expected_on) nulls last, p.display_name, i.label, i.id;
$$;

create function api.upsert_income(
  p_period_id uuid,
  p_id uuid default null,
  p_user_id uuid default null,
  p_label text default 'Sueldo',
  p_expected_amount bigint default 0
)
returns table (
  id uuid, user_id uuid, user_name text, label text, expected_amount bigint, expected_on date,
  received_amount bigint, received_on date, status text, rule text
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_space uuid;
  v_label text := btrim(coalesce(p_label, 'Sueldo'));
  v_amount bigint := coalesce(p_expected_amount, 0);
  v_user uuid;
  v_id uuid := p_id;
begin
  select bp.household_id into v_space from public.budget_periods bp where bp.id = p_period_id;
  if v_space is null then
    raise exception 'Período no encontrado' using errcode = 'P0002';
  end if;
  if char_length(v_label) not between 1 and 60 then
    raise exception 'La etiqueta debe tener entre 1 y 60 caracteres' using errcode = '22023';
  end if;
  if v_amount < 0 then
    raise exception 'El monto esperado no puede ser negativo' using errcode = '22023';
  end if;

  if p_id is null then
    v_user := coalesce(p_user_id, (select auth.uid()));
    if not exists (
      select 1 from public.household_members m
      where m.household_id = v_space and m.user_id = v_user and m.left_at is null
    ) then
      raise exception 'Esa persona no es miembro del espacio' using errcode = '22023';
    end if;
  else
    select i.user_id into v_user
    from public.period_incomes i
    where i.id = p_id and i.period_id = p_period_id;
    if v_user is null then
      raise exception 'Ingreso no encontrado' using errcode = 'P0002';
    end if;
    if p_user_id is not null and p_user_id <> v_user then
      raise exception 'No se puede cambiar la persona de un ingreso' using errcode = '22023';
    end if;
  end if;

  if exists (
    select 1 from public.period_incomes i
    where i.period_id = p_period_id and i.user_id = v_user and i.label = v_label
      and i.id is distinct from p_id
  ) then
    raise exception 'Ya hay un ingreso con esa etiqueta para esa persona en este período' using errcode = '22023';
  end if;

  if p_id is null then
    insert into public.period_incomes (household_id, period_id, user_id, label, expected_amount)
    values (v_space, p_period_id, v_user, v_label, v_amount)
    returning period_incomes.id into v_id;
  else
    update public.period_incomes i
    set label = v_label, expected_amount = v_amount
    where i.id = p_id;
  end if;

  return query
  select x.* from api.period_incomes(p_period_id) x where x.id = v_id;
end;
$$;

-- p_move_period (opcional): mueve el ingreso al período que financia la fecha recibida
-- (received_on + income_lookahead_days).
create function api.confirm_income(
  p_income_id uuid,
  p_received_amount bigint,
  p_received_on date,
  p_move_period boolean default false
)
returns table (
  id uuid, user_id uuid, user_name text, label text, expected_amount bigint, expected_on date,
  received_amount bigint, received_on date, status text, rule text
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_income public.period_incomes;
  v_target uuid;
  v_lookahead smallint;
begin
  select * into v_income from public.period_incomes i where i.id = p_income_id;
  if v_income.id is null then
    raise exception 'Ingreso no encontrado' using errcode = 'P0002';
  end if;
  if p_received_amount is null or p_received_amount <= 0 then
    raise exception 'El monto recibido debe ser mayor que 0' using errcode = '22023';
  end if;
  if p_received_on is null then
    raise exception 'Falta la fecha en que llegó' using errcode = '22023';
  end if;

  v_target := v_income.period_id;
  if coalesce(p_move_period, false) then
    select h.income_lookahead_days into v_lookahead from public.households h where h.id = v_income.household_id;
    select p.id into v_target from public.ensure_period(v_income.household_id, p_received_on + v_lookahead) p;
    if v_target <> v_income.period_id and exists (
      select 1 from public.period_incomes i
      where i.period_id = v_target and i.user_id = v_income.user_id and i.label = v_income.label
    ) then
      raise exception 'Ese período ya tiene un ingreso con la misma etiqueta para esa persona' using errcode = '22023';
    end if;
  end if;

  update public.period_incomes i
  set received_amount = p_received_amount,
      received_on = p_received_on,
      period_id = v_target
  where i.id = p_income_id;

  return query
  select x.* from api.period_incomes(v_target) x where x.id = p_income_id;
end;
$$;

create function api.unconfirm_income(p_income_id uuid)
returns table (
  id uuid, user_id uuid, user_name text, label text, expected_amount bigint, expected_on date,
  received_amount bigint, received_on date, status text, rule text
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_period uuid;
begin
  update public.period_incomes i
  set received_amount = null, received_on = null
  where i.id = p_income_id
  returning i.period_id into v_period;
  if v_period is null then
    raise exception 'Ingreso no encontrado' using errcode = 'P0002';
  end if;

  return query
  select x.* from api.period_incomes(v_period) x where x.id = p_income_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. set_pay_rule con p_day (y los siguientes) opcionales
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.set_pay_rule(
  p_space_id uuid,
  p_rule text,
  p_day smallint default null,
  p_label text default 'Sueldo',
  p_expected_amount bigint default 0
)
returns table (
  user_id uuid, user_name text, rule text, day smallint, label text, expected_amount bigint,
  next_expected_on date
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_day smallint := p_day;
  v_label text := btrim(coalesce(p_label, 'Sueldo'));
  v_amount bigint := coalesce(p_expected_amount, 0);
  v_old_label text;
  v_lookahead smallint;
  v_today date := (now() at time zone 'America/Santiago')::date;
  v_p record;
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;
  if p_rule is null or p_rule not in ('fixed_day', 'last_business_day', 'variable') then
    raise exception 'Regla inválida (fixed_day, last_business_day o variable)' using errcode = '22023';
  end if;
  if p_rule = 'fixed_day' and (v_day is null or v_day not between 1 and 31) then
    raise exception 'El día de pago fijo va del 1 al 31' using errcode = '22023';
  end if;
  if p_rule = 'variable' and v_day is not null and v_day not between 1 and 31 then
    raise exception 'El día aproximado va del 1 al 31' using errcode = '22023';
  end if;
  if p_rule = 'last_business_day' then
    v_day := null;
  end if;
  if char_length(v_label) not between 1 and 60 then
    raise exception 'La etiqueta debe tener entre 1 y 60 caracteres' using errcode = '22023';
  end if;
  if v_amount < 0 then
    raise exception 'El monto esperado no puede ser negativo' using errcode = '22023';
  end if;

  select r.label into v_old_label
  from public.member_pay_rules r
  where r.household_id = p_space_id and r.user_id = v_uid;

  insert into public.member_pay_rules (household_id, user_id, rule, day, label, expected_amount)
  values (p_space_id, v_uid, p_rule, v_day, v_label, v_amount)
  on conflict on constraint member_pay_rules_pkey
  do update set rule = excluded.rule, day = excluded.day, label = excluded.label,
                expected_amount = excluded.expected_amount;

  select h.income_lookahead_days into v_lookahead from public.households h where h.id = p_space_id;

  for v_p in
    select bp.id, bp.starts_on
    from public.budget_periods bp
    where bp.household_id = p_space_id and bp.ends_on >= v_today
  loop
    update public.period_incomes i
    set label = v_label,
        expected_amount = v_amount,
        expected_on = public.next_pay_on(p_rule, v_day, v_p.starts_on - v_lookahead)
    where i.period_id = v_p.id
      and i.user_id = v_uid
      and i.label = coalesce(v_old_label, v_label)
      and i.received_amount is null
      and not exists (
        select 1 from public.period_incomes j
        where j.period_id = v_p.id and j.user_id = v_uid and j.label = v_label and j.id <> i.id
      );
    if not found and v_amount > 0 and not exists (
      select 1 from public.period_incomes j
      where j.period_id = v_p.id and j.user_id = v_uid and j.label = v_label
    ) then
      insert into public.period_incomes (household_id, period_id, user_id, label, expected_amount, expected_on)
      values (p_space_id, v_p.id, v_uid, v_label, v_amount,
              public.next_pay_on(p_rule, v_day, v_p.starts_on - v_lookahead));
    end if;
  end loop;

  return query
  select x.* from api.pay_rules(p_space_id) x where x.user_id = v_uid;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Permisos: execute solo para authenticated
-- ─────────────────────────────────────────────────────────────────────────────

do $$
declare
  v_fn text;
begin
  foreach v_fn in array array[
    'api.my_spaces()',
    'api.update_household(uuid, text)',
    'api.accept_invite(text)',
    'api.update_cycle(uuid, smallint, smallint)',
    'api.period_funded_by(uuid, date)',
    'api.period_incomes(uuid)',
    'api.upsert_income(uuid, uuid, uuid, text, bigint)',
    'api.confirm_income(uuid, bigint, date, boolean)',
    'api.unconfirm_income(uuid)',
    'api.set_pay_rule(uuid, text, smallint, text, bigint)'
  ] loop
    execute format('revoke execute on function %s from public, anon', v_fn);
    execute format('grant execute on function %s to authenticated', v_fn);
  end loop;
end;
$$;
