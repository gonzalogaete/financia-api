-- Fix sobre capa 5 (QA de Gonzalo): sobres de pago único y botón "Pagar".
-- Algunos sobres se pagan una vez al mes (suscripciones, arriendo, cuentas). Se marcan como de pago
-- único y el presupuesto ofrece "Pagar": registra el gasto por lo que falta en un toque. No hay
-- tablas nuevas: es una columna del sobre; el pago es una transacción más (el único hecho).

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Columna
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.envelopes
  add column pays_once boolean not null default false,
  add constraint envelopes_pays_once_regular check (not (pays_once and kind = 'contribution_out'));
comment on column public.envelopes.pays_once is
  'Se paga una vez al mes (suscripción, arriendo, cuenta): el presupuesto ofrece "Pagar" hasta cubrir lo asignado.';

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Presupuesto: pago único y la cuenta con que se pagó la última vez
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.budget(uuid, text);
create function api.budget(p_space_id uuid, p_month text default null)
returns table (
  envelope_id uuid, group_id uuid, name text, is_mandatory boolean, sort_order int,
  plan_amount numeric, plan_currency text, plan_from text,
  planned bigint, budgeted bigint, is_override boolean, spent bigint, available bigint,
  pays_once boolean, last_account_id uuid
)
language sql
stable
security invoker
set search_path = ''
as $$
  with m as (
    select
      coalesce(p_month, public.current_month()) as month,
      public.month_start(coalesce(p_month, public.current_month())) as d0
  ),
  base as (
    select
      e.id, e.group_id, e.name, e.is_mandatory, e.sort_order, e.pays_once,
      p.amount as plan_amount, p.currency as plan_currency, p.effective_from::text as plan_from,
      case
        when e.kind = 'contribution_out' then public.my_required_contribution(e.linked_household_id, m.month)
        else public.to_clp(p.amount, p.currency, m.month)
      end as planned,
      em.budgeted as override,
      coalesce((
        select -sum(t.amount) from public.transactions t
        where t.envelope_id = e.id and t.kind = 'expense' and t.deleted_at is null
          and t.date >= m.d0 and t.date < (m.d0 + interval '1 month')::date
      ), 0)::bigint as spent,
      (
        select t.account_id from public.transactions t
        join public.accounts a on a.id = t.account_id
        where t.envelope_id = e.id and t.kind = 'expense' and t.deleted_at is null
          and a.deleted_at is null and a.closed_at is null
        order by t.date desc, t.created_at desc
        limit 1
      ) as last_account_id
    from public.envelopes e
    cross join m
    left join lateral (
      select pl.amount, pl.currency, pl.effective_from
      from public.envelope_plans pl
      where pl.envelope_id = e.id and pl.effective_from <= m.month
      order by pl.effective_from desc
      limit 1
    ) p on true
    left join public.envelope_months em on em.envelope_id = e.id and em.month = m.month
    where e.household_id = p_space_id and e.deleted_at is null and not e.hidden
  )
  select
    b.id, b.group_id, b.name, b.is_mandatory, b.sort_order,
    b.plan_amount, b.plan_currency, b.plan_from,
    b.planned,
    coalesce(b.override, b.planned, 0),
    b.override is not null,
    b.spent,
    coalesce(b.override, b.planned, 0) - b.spent,
    b.pays_once,
    b.last_account_id
  from base b
  order by b.sort_order, b.name, b.id;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Crear y editar sobres con la marca
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.create_envelope(uuid, text, numeric, text, boolean);
create function api.create_envelope(
  p_group_id uuid,
  p_name text,
  p_amount numeric default null,
  p_currency text default 'CLP',
  p_is_mandatory boolean default false,
  p_pays_once boolean default false
)
returns uuid
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_space uuid;
  v_id uuid;
begin
  select g.household_id into v_space
  from public.envelope_groups g where g.id = p_group_id and g.deleted_at is null;
  if v_space is null then
    raise exception 'El grupo no existe' using errcode = '42501';
  end if;

  insert into public.envelopes (household_id, group_id, name, is_mandatory, pays_once, sort_order)
  values (
    v_space, p_group_id, p_name, coalesce(p_is_mandatory, false), coalesce(p_pays_once, false),
    coalesce((select max(e.sort_order) + 1 from public.envelopes e where e.group_id = p_group_id), 0)
  )
  returning id into v_id;

  if coalesce(p_amount, 0) > 0 then
    perform api.set_envelope_plan(v_id, p_amount, p_currency, null);
  end if;
  return v_id;
end;
$$;

drop function api.update_envelope(uuid, text, uuid, boolean);
create function api.update_envelope(
  p_envelope_id uuid,
  p_name text,
  p_group_id uuid,
  p_is_mandatory boolean default false,
  p_pays_once boolean default null
)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.envelopes e
  set name = p_name, group_id = p_group_id, is_mandatory = coalesce(p_is_mandatory, false),
      pays_once = coalesce(p_pays_once, e.pays_once)
  where e.id = p_envelope_id and e.deleted_at is null;
  if not found then
    raise exception 'El sobre no existe' using errcode = '42501';
  end if;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Sobres sugeridos: suscripciones, vivienda y servicios son de pago único
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.seed_default_envelopes(p_space_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_kind text;
  v_group uuid;
  r record;
begin
  select h.kind into v_kind from public.households h where h.id = p_space_id and h.deleted_at is null;
  if v_kind is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('api.seed_default_envelopes:' || p_space_id::text, 0));
  if exists (select 1 from public.envelope_groups g where g.household_id = p_space_id and g.deleted_at is null) then
    raise exception 'Este espacio ya tiene sobres' using errcode = 'P0001';
  end if;

  for r in
    select * from (values
      ('personal', 1, 'Gastos del mes', 1, 'Supermercado', false, false),
      ('personal', 1, 'Gastos del mes', 2, 'Comida fuera y delivery', false, false),
      ('personal', 1, 'Gastos del mes', 3, 'Transporte', false, false),
      ('personal', 1, 'Gastos del mes', 4, 'Salud y farmacia', false, false),
      ('personal', 2, 'Personal', 1, 'Ropa y cuidado personal', false, false),
      ('personal', 2, 'Personal', 2, 'Entretención', false, false),
      ('personal', 2, 'Personal', 3, 'Suscripciones', false, true),
      ('personal', 2, 'Personal', 4, 'Regalos', false, false),
      ('shared', 1, 'Vivienda', 1, 'Arriendo o dividendo', true, true),
      ('shared', 1, 'Vivienda', 2, 'Gastos comunes', true, true),
      ('shared', 2, 'Servicios', 1, 'Luz', true, true),
      ('shared', 2, 'Servicios', 2, 'Agua', true, true),
      ('shared', 2, 'Servicios', 3, 'Gas', true, true),
      ('shared', 2, 'Servicios', 4, 'Internet y teléfono', true, true),
      ('shared', 3, 'Casa', 1, 'Supermercado', false, false),
      ('shared', 3, 'Casa', 2, 'Aseo y mantención', false, false)
    ) as d(kind, group_sort, group_name, sort, name, mandatory, pays_once)
    where d.kind = v_kind
    order by d.group_sort, d.sort
  loop
    select g.id into v_group from public.envelope_groups g
    where g.household_id = p_space_id and g.name = r.group_name and g.deleted_at is null;
    if v_group is null then
      insert into public.envelope_groups (household_id, name, sort_order)
      values (p_space_id, r.group_name, r.group_sort)
      returning id into v_group;
    end if;
    insert into public.envelopes (household_id, group_id, name, is_mandatory, pays_once, sort_order)
    values (p_space_id, v_group, r.name, r.mandatory, r.pays_once, r.sort);
  end loop;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. Home: pagos pendientes del mes
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.home(uuid, text);
create function api.home(p_space_id uuid, p_month text default null)
returns table (
  month text,
  balance bigint,
  credit_debt bigint,
  tracking_balance bigint,
  account_count int,
  budgeted bigint,
  spent bigint,
  available bigint,
  envelope_count int,
  overspent_count int,
  month_income bigint,
  month_expense bigint,
  prev_month text,
  prev_income bigint,
  prev_expense bigint,
  uncategorized_count int,
  pending_payments int,
  pending_amount bigint,
  salary bigint,
  pay_date date,
  income_received boolean,
  awaiting_income boolean,
  uf_value numeric,
  uf_date date,
  usd_value numeric,
  usd_date date
)
language plpgsql
stable
security invoker
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_month text := coalesce(p_month, public.current_month());
  v_d0 date := public.month_start(coalesce(p_month, public.current_month()));
  v_p0 date := (public.month_start(coalesce(p_month, public.current_month())) - interval '1 month')::date;
  v_personal boolean;
  v_salary bigint;
  v_pay_day int;
  v_pay_date date;
  v_received boolean := false;
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;
  select h.kind = 'personal' into v_personal from public.households h where h.id = p_space_id;

  if v_personal then
    select s.amount, s.pay_day into v_salary, v_pay_day
    from public.user_salaries s
    where s.user_id = (select auth.uid()) and s.effective_from <= v_month
    order by s.effective_from desc
    limit 1;
    if v_salary is not null then
      v_pay_date := least(v_d0 + (v_pay_day - 1), ((v_d0 + interval '1 month')::date - 1));
      v_received := exists (
        select 1 from public.transactions t
        join public.accounts a on a.id = t.account_id
        where a.household_id = p_space_id and a.deleted_at is null
          and t.kind = 'income' and t.deleted_at is null
          and t.date >= v_d0 and t.date < (v_d0 + interval '1 month')::date
      );
    end if;
  end if;

  return query
  with acc as (
    select a.type, a.on_budget, a.closed_at, a.is_unassigned, x.balance
    from public.accounts a
    cross join lateral (
      select coalesce(sum(t.amount), 0)::bigint as balance
      from public.transactions t where t.account_id = a.id and t.deleted_at is null
    ) x
    where a.household_id = p_space_id and a.deleted_at is null
  ),
  mov as (
    select t.kind, t.amount, t.date, t.envelope_id
    from public.transactions t
    join public.accounts a on a.id = t.account_id
    where a.household_id = p_space_id and a.deleted_at is null and t.deleted_at is null
      and t.kind in ('income', 'expense')
  ),
  bud as (select * from api.budget(p_space_id, v_month)),
  uf as (select r.value_clp, r.date from public.exchange_rates r
         where r.currency = 'UF' and r.date <= public.today_cl() order by r.date desc limit 1),
  usd as (select r.value_clp, r.date from public.exchange_rates r
          where r.currency = 'USD' and r.date <= public.today_cl() order by r.date desc limit 1)
  select
    v_month,
    coalesce((select sum(acc.balance) from acc where acc.on_budget), 0)::bigint,
    coalesce((select -sum(acc.balance) from acc where acc.type = 'credit' and acc.balance < 0), 0)::bigint,
    coalesce((select sum(acc.balance) from acc where not acc.on_budget), 0)::bigint,
    (select count(*)::int from acc where acc.closed_at is null and not acc.is_unassigned),
    coalesce((select sum(bud.budgeted) from bud), 0)::bigint,
    coalesce((select sum(bud.spent) from bud), 0)::bigint,
    coalesce((select sum(bud.available) from bud), 0)::bigint,
    (select count(*)::int from bud),
    (select count(*)::int from bud where bud.available < 0),
    coalesce((select sum(mov.amount) from mov where mov.kind = 'income'
      and mov.date >= v_d0 and mov.date < (v_d0 + interval '1 month')::date), 0)::bigint,
    coalesce((select -sum(mov.amount) from mov where mov.kind = 'expense'
      and mov.date >= v_d0 and mov.date < (v_d0 + interval '1 month')::date), 0)::bigint,
    to_char(v_p0, 'YYYY-MM'),
    coalesce((select sum(mov.amount) from mov where mov.kind = 'income'
      and mov.date >= v_p0 and mov.date < v_d0), 0)::bigint,
    coalesce((select -sum(mov.amount) from mov where mov.kind = 'expense'
      and mov.date >= v_p0 and mov.date < v_d0), 0)::bigint,
    (select count(*)::int from mov where mov.kind = 'expense' and mov.envelope_id is null),
    (select count(*)::int from bud where bud.pays_once and bud.spent < bud.budgeted),
    coalesce((select sum(bud.budgeted - bud.spent) from bud where bud.pays_once and bud.spent < bud.budgeted), 0)::bigint,
    v_salary,
    v_pay_date,
    v_received,
    v_salary is not null and v_month = public.current_month()
      and public.today_cl() >= v_pay_date and not v_received,
    (select uf.value_clp from uf),
    (select uf.date from uf),
    (select usd.value_clp from usd),
    (select usd.date from usd);
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. Permisos de funciones
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
