-- Issue #14 — Presupuesto del mes: períodos, ingresos, reglas de pago y asignaciones (D-008, D-018, D-030).
-- Además: balance en api.accounts (pedido de QA) y default null en p_pace_share/p_pace_days de
-- api.update_envelope.
--
-- Algoritmo de fechas (documentado también en el PR):
--   · Período que financia un pago en la fecha d: el que contiene d + income_lookahead_days.
--     Ej.: ciclo día 1, anticipación 5. Pago el 30-sep → 05-oct → financia octubre.
--   · Fecha esperada de una regla en el período P: el primer pago de la regla en o después de
--     P.starts_on − income_lookahead_days (next_pay_on). Ese pago es el que financia P.
--   · Fecha de pago de un mes: fixed_day → día N (si el mes es más corto, su último día);
--     last_business_day → último día del mes que no sea sábado, domingo ni feriado (holidays);
--     variable → día aproximado si se indicó, si no, sin fecha.

-- ─────────────────────────────────────────────────────────────────────────────
-- Helpers de fechas (puros o de solo lectura; sin datos de usuarios)
-- ─────────────────────────────────────────────────────────────────────────────

-- Inicio del ciclo que contiene p_date, para un día de inicio de ciclo (1–28).
create or replace function public.cycle_start_for(p_date date, p_cycle_day smallint)
returns date
language sql
immutable
parallel safe
set search_path = ''
as $$
  select case
    when make_date(extract(year from p_date)::int, extract(month from p_date)::int, p_cycle_day::int) > p_date
      then (make_date(extract(year from p_date)::int, extract(month from p_date)::int, p_cycle_day::int)
            - interval '1 month')::date
    else make_date(extract(year from p_date)::int, extract(month from p_date)::int, p_cycle_day::int)
  end;
$$;

-- Último día hábil del mes: retrocede desde fin de mes saltando sábados, domingos y feriados.
create or replace function public.last_business_day(p_year int, p_month int)
returns date
language plpgsql
stable
set search_path = ''
as $$
declare
  v date := (make_date(p_year, p_month, 1) + interval '1 month')::date - 1;
begin
  while extract(isodow from v) in (6, 7) or exists (select 1 from public.holidays h where h.date = v) loop
    v := v - 1;
  end loop;
  return v;
end;
$$;

-- Fecha de pago de una regla en un mes (null si la regla variable no tiene día).
create or replace function public.pay_date(p_rule text, p_day smallint, p_year int, p_month int)
returns date
language sql
stable
set search_path = ''
as $$
  select case
    when p_rule = 'last_business_day' then public.last_business_day(p_year, p_month)
    when p_rule in ('fixed_day', 'variable') and p_day is not null then
      make_date(
        p_year, p_month,
        least(p_day::int, extract(day from (make_date(p_year, p_month, 1) + interval '1 month' - interval '1 day'))::int)
      )
  end;
$$;

-- Primer pago de la regla en o después de p_from.
create or replace function public.next_pay_on(p_rule text, p_day smallint, p_from date)
returns date
language plpgsql
stable
set search_path = ''
as $$
declare
  v date;
  v_next date;
begin
  if p_from is null then
    return null;
  end if;
  v := public.pay_date(p_rule, p_day, extract(year from p_from)::int, extract(month from p_from)::int);
  if v is null or v >= p_from then
    return v;
  end if;
  v_next := (date_trunc('month', p_from) + interval '1 month')::date;
  return public.pay_date(p_rule, p_day, extract(year from v_next)::int, extract(month from v_next)::int);
end;
$$;

revoke execute on function public.cycle_start_for(date, smallint) from public, anon;
revoke execute on function public.last_business_day(int, int) from public, anon;
revoke execute on function public.pay_date(text, smallint, int, int) from public, anon;
revoke execute on function public.next_pay_on(text, smallint, date) from public, anon;
grant execute on function public.cycle_start_for(date, smallint) to authenticated, service_role;
grant execute on function public.last_business_day(int, int) to authenticated, service_role;
grant execute on function public.pay_date(text, smallint, int, int) to authenticated, service_role;
grant execute on function public.next_pay_on(text, smallint, date) to authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────────────
-- Ingresos: fecha esperada
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.period_incomes add column expected_on date;
comment on column public.period_incomes.expected_on is
  'Fecha esperada del pago que financia el período (next_pay_on desde starts_on − income_lookahead_days).';

grant insert (expected_on) on public.period_incomes to authenticated;
grant update (expected_on, period_id) on public.period_incomes to authenticated;

-- ensure_period: igual que antes, pero los ingresos esperados llevan su fecha y solo de miembros activos.
create or replace function public.ensure_period(
  p_household_id uuid,
  p_date date default (now() at time zone 'America/Santiago')::date
)
returns public.budget_periods
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_period public.budget_periods;
  v_prev public.budget_periods;
  v_day smallint;
  v_lookahead smallint;
  v_start date;
  v_end date;
begin
  if not public.is_household_member(p_household_id) then
    raise exception 'No perteneces a este hogar' using errcode = '42501';
  end if;
  if p_date is null then
    raise exception 'Falta la fecha' using errcode = '22023';
  end if;

  select * into v_period
  from public.budget_periods p
  where p.household_id = p_household_id and p_date between p.starts_on and p.ends_on;
  if found then
    return v_period;
  end if;

  select h.cycle_start_day, h.income_lookahead_days into v_day, v_lookahead
  from public.households h where h.id = p_household_id;
  v_start := public.cycle_start_for(p_date, v_day);
  v_end := (v_start + interval '1 month')::date - 1;

  -- Si cambió el día de inicio del ciclo, no se pisa con el período anterior ni con el siguiente.
  select * into v_prev
  from public.budget_periods p
  where p.household_id = p_household_id and p.starts_on < p_date
  order by p.starts_on desc
  limit 1;
  if found and v_prev.ends_on >= v_start then
    v_start := v_prev.ends_on + 1;
  end if;
  select least(v_end, min(p.starts_on) - 1) into v_end
  from public.budget_periods p
  where p.household_id = p_household_id and p.starts_on > p_date;
  v_end := coalesce(v_end, (v_start + interval '1 month')::date - 1);

  insert into public.budget_periods (household_id, starts_on, ends_on)
  values (p_household_id, v_start, v_end)
  on conflict (household_id, starts_on) do nothing
  returning * into v_period;

  if v_period.id is null then
    select * into v_period
    from public.budget_periods p
    where p.household_id = p_household_id and p.starts_on = v_start;
    return v_period;
  end if;

  -- Arrastre: mismas asignaciones que el período anterior (sobres no archivados).
  if v_prev.id is not null then
    insert into public.budget_allocations (household_id, period_id, category_id, amount, rollover_mode)
    select a.household_id, v_period.id, a.category_id, a.amount, a.rollover_mode
    from public.budget_allocations a
    join public.categories c on c.household_id = a.household_id and c.id = a.category_id
    where a.period_id = v_prev.id and c.archived_at is null;
  end if;

  -- Ingresos esperados según las reglas de pago de los miembros activos, con su fecha esperada.
  insert into public.period_incomes (household_id, period_id, user_id, label, expected_amount, expected_on)
  select r.household_id, v_period.id, r.user_id, r.label, r.expected_amount,
         public.next_pay_on(r.rule, r.day, v_period.starts_on - v_lookahead)
  from public.member_pay_rules r
  join public.household_members m
    on m.household_id = r.household_id and m.user_id = r.user_id and m.left_at is null
  where r.household_id = p_household_id and r.expected_amount > 0;

  return v_period;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- API: período
-- ─────────────────────────────────────────────────────────────────────────────

create function api.period_for(
  p_space_id uuid,
  p_date date default (now() at time zone 'America/Santiago')::date
)
returns table (
  id uuid, space_id uuid, starts_on date, ends_on date, day_index int, days_total int,
  prev_starts_on date, next_starts_on date
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_period public.budget_periods;
  v_date date := coalesce(p_date, (now() at time zone 'America/Santiago')::date);
  v_cycle smallint;
  v_prev date;
begin
  select * into v_period from public.ensure_period(p_space_id, v_date);

  select p.starts_on into v_prev
  from public.budget_periods p
  where p.household_id = p_space_id and p.ends_on = v_period.starts_on - 1;
  if v_prev is null then
    select h.cycle_start_day into v_cycle from public.households h where h.id = p_space_id;
    v_prev := public.cycle_start_for(v_period.starts_on - 1, v_cycle);
  end if;

  return query select
    v_period.id,
    v_period.household_id,
    v_period.starts_on,
    v_period.ends_on,
    (v_date - v_period.starts_on + 1)::int,
    (v_period.ends_on - v_period.starts_on + 1)::int,
    v_prev,
    v_period.ends_on + 1;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- API: asignaciones y resumen
-- ─────────────────────────────────────────────────────────────────────────────

create function api.budget_lines(p_period_id uuid)
returns table (
  envelope_id uuid, group_kind text, name text, icon text, color text, pace_profile text,
  pace_share numeric, pace_days int, sort smallint, allocated bigint
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    c.id,
    g.kind,
    c.name,
    c.icon,
    c.color,
    c.pace_profile,
    case when c.pace_profile = 'front_loaded' then (c.pace_params ->> 'share')::numeric end,
    case when c.pace_profile = 'front_loaded' then (c.pace_params ->> 'days')::int end,
    c.sort,
    coalesce(a.amount, 0)::bigint
  from public.budget_periods p
  join public.categories c on c.household_id = p.household_id and c.archived_at is null
  join public.category_groups g on g.household_id = c.household_id and g.id = c.group_id
  left join public.budget_allocations a on a.period_id = p.id and a.category_id = c.id
  where p.id = p_period_id
  order by g.sort, c.sort, c.created_at, c.id;
$$;

create function api.budget_summary(p_period_id uuid)
returns table (income_expected bigint, income_confirmed bigint, allocated bigint, unassigned bigint)
language sql
stable
security invoker
set search_path = ''
as $$
  with p as (
    select bp.id from public.budget_periods bp where bp.id = p_period_id
  ),
  inc as (
    select
      coalesce(sum(i.expected_amount) filter (where i.received_amount is null), 0)::bigint as expected,
      coalesce(sum(i.received_amount), 0)::bigint as confirmed
    from public.period_incomes i
    join p on i.period_id = p.id
  ),
  al as (
    select coalesce(sum(a.amount), 0)::bigint as total
    from public.budget_allocations a
    join p on a.period_id = p.id
    join public.categories c on c.household_id = a.household_id and c.id = a.category_id and c.archived_at is null
  )
  select inc.expected, inc.confirmed, al.total, inc.expected + inc.confirmed - al.total
  from p, inc, al;
$$;

create function api.set_allocation(p_period_id uuid, p_envelope_id uuid, p_amount bigint)
returns table (
  envelope_id uuid, group_kind text, name text, icon text, color text, pace_profile text,
  pace_share numeric, pace_days int, sort smallint, allocated bigint
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_space uuid;
begin
  select bp.household_id into v_space from public.budget_periods bp where bp.id = p_period_id;
  if v_space is null then
    raise exception 'Período no encontrado' using errcode = 'P0002';
  end if;
  if p_amount is null or p_amount < 0 then
    raise exception 'El monto asignado no puede ser negativo' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.categories c
    where c.id = p_envelope_id and c.household_id = v_space and c.archived_at is null
  ) then
    raise exception 'El sobre no está disponible en este espacio (es de otro espacio o está archivado)'
      using errcode = '22023';
  end if;

  if p_amount = 0 then
    delete from public.budget_allocations a
    where a.period_id = p_period_id and a.category_id = p_envelope_id;
  else
    insert into public.budget_allocations (household_id, period_id, category_id, amount)
    values (v_space, p_period_id, p_envelope_id, p_amount)
    on conflict (period_id, category_id) do update set amount = excluded.amount;
  end if;

  return query
  select l.* from api.budget_lines(p_period_id) l where l.envelope_id = p_envelope_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- API: ingresos del período
-- ─────────────────────────────────────────────────────────────────────────────

create function api.period_incomes(p_period_id uuid)
returns table (
  id uuid, user_id uuid, user_name text, label text, expected_amount bigint, expected_on date,
  received_amount bigint, received_on date, status text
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
    case when i.received_amount is null then 'expected' else 'confirmed' end
  from public.period_incomes i
  left join public.profiles p on p.id = i.user_id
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
  received_amount bigint, received_on date, status text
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

-- p_move_period (opcional, desvío anotado en el PR): mueve el ingreso al período que financia la
-- fecha recibida (received_on + income_lookahead_days).
create function api.confirm_income(
  p_income_id uuid,
  p_received_amount bigint,
  p_received_on date,
  p_move_period boolean default false
)
returns table (
  id uuid, user_id uuid, user_name text, label text, expected_amount bigint, expected_on date,
  received_amount bigint, received_on date, status text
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
  received_amount bigint, received_on date, status text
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

create function api.delete_income(p_income_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  delete from public.period_incomes i where i.id = p_income_id;
  if not found then
    raise exception 'Ingreso no encontrado' using errcode = 'P0002';
  end if;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- API: reglas de pago y ciclo
-- ─────────────────────────────────────────────────────────────────────────────

create function api.pay_rules(p_space_id uuid)
returns table (
  user_id uuid, user_name text, rule text, day smallint, label text, expected_amount bigint,
  next_expected_on date
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    r.user_id,
    p.display_name,
    r.rule,
    r.day,
    r.label,
    r.expected_amount,
    public.next_pay_on(r.rule, r.day, (now() at time zone 'America/Santiago')::date)
  from public.member_pay_rules r
  join public.household_members m
    on m.household_id = r.household_id and m.user_id = r.user_id and m.left_at is null
  left join public.profiles p on p.id = r.user_id
  where r.household_id = p_space_id
  order by p.display_name, r.user_id;
$$;

-- Regla de pago de quien llama. Sincroniza sus ingresos esperados (no confirmados) en los períodos
-- vigentes y futuros ya creados, para que la regla se vea en el mes actual.
create function api.set_pay_rule(
  p_space_id uuid,
  p_rule text,
  p_day smallint,
  p_label text,
  p_expected_amount bigint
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

create function api.update_cycle(p_space_id uuid, p_cycle_start_day smallint, p_income_lookahead_days smallint)
returns table (id uuid, name text, kind text, role text, member_count int, created_at timestamptz)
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
  select ms.id, ms.name, ms.kind, ms.role, ms.member_count, ms.created_at
  from api.my_spaces() ms
  where ms.id = p_space_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Cuentas: balance (cambia el tipo de retorno de las 4 funciones; se recrean)
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.set_account_archived(uuid, boolean);
drop function api.update_account(uuid, text, text, text, text, text, uuid, bigint, bigint, smallint, smallint);
drop function api.create_account(uuid, text, text, text, text, text, uuid, bigint, bigint, smallint, smallint);
drop function api.accounts(uuid, boolean);

-- balance = saldo inicial + ingresos − gastos − transferencias salientes + transferencias entrantes,
-- con movimientos confirmados y no borrados. Monto en la moneda de la cuenta: el del movimiento si
-- coincide; en cuentas CLP, amount_clp; en cuentas USD, los movimientos en CLP no se suman (sin tasa).
create function api.accounts(p_space_id uuid, p_include_archived boolean default false)
returns table (
  id uuid, space_id uuid, institution_id text, institution_name text, type text, name text,
  currency text, owner_id uuid, owner_name text, initial_balance bigint, credit_limit bigint,
  statement_day smallint, due_day smallint, archived_at timestamptz, sort smallint, balance bigint
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    a.id,
    a.household_id,
    a.institution_id,
    coalesce(i.name, a.bank, case when a.type = 'cash' then 'Efectivo' end),
    a.type,
    a.name,
    a.currency,
    a.owner_id,
    p.display_name,
    a.initial_balance,
    a.credit_limit,
    a.statement_day,
    a.due_day,
    a.archived_at,
    a.sort,
    (a.initial_balance + coalesce((
      select sum(
        case
          when t.kind = 'income' and t.account_id = a.id then x.v
          when t.kind in ('expense', 'transfer') and t.account_id = a.id then -x.v
          when t.kind = 'transfer' and t.transfer_account_id = a.id then x.v
          else 0
        end)
      from public.transactions t
      cross join lateral (
        select case
          when t.currency = a.currency then t.amount
          when a.currency = 'CLP' then t.amount_clp
        end as v
      ) x
      where t.household_id = a.household_id
        and (t.account_id = a.id or t.transfer_account_id = a.id)
        and t.status = 'confirmed'
        and t.deleted_at is null
    ), 0))::bigint
  from public.accounts a
  left join public.institutions i on i.id = a.institution_id
  left join public.profiles p on p.id = a.owner_id
  where a.household_id = p_space_id
    and (coalesce(p_include_archived, false) or a.archived_at is null)
  order by a.archived_at nulls first, a.sort, a.created_at, a.id;
$$;
comment on function api.accounts(uuid, boolean) is 'Cuentas de un espacio con su saldo (la RLS limita a sus miembros).';

create function api.create_account(
  p_space_id uuid,
  p_type text,
  p_name text,
  p_institution_id text default null,
  p_institution_name text default null,
  p_currency text default 'CLP',
  p_owner_id uuid default null,
  p_initial_balance bigint default 0,
  p_credit_limit bigint default null,
  p_statement_day smallint default null,
  p_due_day smallint default null
)
returns table (
  id uuid, space_id uuid, institution_id text, institution_name text, type text, name text,
  currency text, owner_id uuid, owner_name text, initial_balance bigint, credit_limit bigint,
  statement_day smallint, due_day smallint, archived_at timestamptz, sort smallint, balance bigint
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;

  insert into public.accounts (
    household_id, institution_id, bank, type, name, currency, owner_id,
    initial_balance, credit_limit, statement_day, due_day
  )
  values (
    p_space_id, p_institution_id, p_institution_name, p_type, p_name, coalesce(p_currency, 'CLP'),
    p_owner_id, coalesce(p_initial_balance, 0), p_credit_limit, p_statement_day, p_due_day
  )
  returning accounts.id into v_id;

  return query
  select x.* from api.accounts(p_space_id, true) x where x.id = v_id;
end;
$$;

create function api.update_account(
  p_id uuid,
  p_type text,
  p_name text,
  p_institution_id text default null,
  p_institution_name text default null,
  p_currency text default 'CLP',
  p_owner_id uuid default null,
  p_initial_balance bigint default 0,
  p_credit_limit bigint default null,
  p_statement_day smallint default null,
  p_due_day smallint default null
)
returns table (
  id uuid, space_id uuid, institution_id text, institution_name text, type text, name text,
  currency text, owner_id uuid, owner_name text, initial_balance bigint, credit_limit bigint,
  statement_day smallint, due_day smallint, archived_at timestamptz, sort smallint, balance bigint
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_space uuid;
begin
  -- Reemplazo completo de los campos editables. La RLS limita a cuentas de espacios propios.
  update public.accounts a
  set institution_id = p_institution_id,
      bank = p_institution_name,
      type = p_type,
      name = p_name,
      currency = coalesce(p_currency, 'CLP'),
      owner_id = p_owner_id,
      initial_balance = coalesce(p_initial_balance, 0),
      credit_limit = p_credit_limit,
      statement_day = p_statement_day,
      due_day = p_due_day
  where a.id = p_id
  returning a.household_id into v_space;

  if v_space is null then
    raise exception 'Cuenta no encontrada' using errcode = 'P0002';
  end if;

  return query
  select x.* from api.accounts(v_space, true) x where x.id = p_id;
end;
$$;

create function api.set_account_archived(p_id uuid, p_archived boolean)
returns table (
  id uuid, space_id uuid, institution_id text, institution_name text, type text, name text,
  currency text, owner_id uuid, owner_name text, initial_balance bigint, credit_limit bigint,
  statement_day smallint, due_day smallint, archived_at timestamptz, sort smallint, balance bigint
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_space uuid;
begin
  if p_archived is null then
    raise exception 'Indica si la cuenta se archiva o no' using errcode = '22023';
  end if;

  update public.accounts a
  set archived_at = case when p_archived then coalesce(a.archived_at, now()) else null end
  where a.id = p_id
  returning a.household_id into v_space;

  if v_space is null then
    raise exception 'Cuenta no encontrada' using errcode = 'P0002';
  end if;

  return query
  select x.* from api.accounts(v_space, true) x where x.id = p_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Sobres: default null en los parámetros de ritmo de update_envelope (pedido del PM)
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.update_envelope(
  p_id uuid,
  p_group_kind text,
  p_name text,
  p_icon text,
  p_color text,
  p_pace_profile text,
  p_pace_share numeric default null,
  p_pace_days int default null
)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  pace_profile text, pace_share numeric, pace_days int, sort smallint, archived_at timestamptz
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_space uuid;
  v_old_group uuid;
  v_sort smallint;
  v_group uuid;
begin
  -- La RLS limita a sobres de espacios propios.
  select c.household_id, c.group_id, c.sort into v_space, v_old_group, v_sort
  from public.categories c
  where c.id = p_id;
  if v_space is null then
    raise exception 'Sobre no encontrado' using errcode = 'P0002';
  end if;

  select g.id into v_group
  from public.category_groups g
  where g.household_id = v_space and g.kind = p_group_kind and g.kind in ('fixed', 'variable', 'savings');
  if v_group is null then
    raise exception 'Grupo inválido (fixed, variable o savings)' using errcode = '22023';
  end if;

  -- Al cambiar de grupo, queda al final del nuevo.
  if v_group <> v_old_group then
    select coalesce(max(c.sort), 0) + 1 into v_sort
    from public.categories c
    where c.household_id = v_space and c.group_id = v_group;
  end if;

  update public.categories c
  set group_id = v_group,
      name = p_name,
      icon = coalesce(p_icon, 'wallet'),
      color = coalesce(p_color, 'violet'),
      pace_profile = coalesce(p_pace_profile, 'linear'),
      pace_params = case when p_pace_share is not null or p_pace_days is not null
        then jsonb_strip_nulls(jsonb_build_object('share', p_pace_share, 'days', p_pace_days)) end,
      sort = v_sort
  where c.id = p_id;

  return query
  select x.* from api.envelopes(v_space, true) x where x.id = p_id;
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
    'api.period_for(uuid, date)',
    'api.budget_lines(uuid)',
    'api.budget_summary(uuid)',
    'api.set_allocation(uuid, uuid, bigint)',
    'api.period_incomes(uuid)',
    'api.upsert_income(uuid, uuid, uuid, text, bigint)',
    'api.confirm_income(uuid, bigint, date, boolean)',
    'api.unconfirm_income(uuid)',
    'api.delete_income(uuid)',
    'api.pay_rules(uuid)',
    'api.set_pay_rule(uuid, text, smallint, text, bigint)',
    'api.update_cycle(uuid, smallint, smallint)',
    'api.accounts(uuid, boolean)',
    'api.create_account(uuid, text, text, text, text, text, uuid, bigint, bigint, smallint, smallint)',
    'api.update_account(uuid, text, text, text, text, text, uuid, bigint, bigint, smallint, smallint)',
    'api.set_account_archived(uuid, boolean)'
  ] loop
    execute format('revoke execute on function %s from public, anon', v_fn);
    execute format('grant execute on function %s to authenticated', v_fn);
  end loop;
end;
$$;
