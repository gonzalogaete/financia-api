-- Finan-042: las tarjetas de crédito van aparte (D-044). El saldo es tu dinero (débito y dinero sin
-- cuenta); la deuda de las tarjetas se muestra separada, con su cupo (accounts.credit_limit) y lo
-- disponible. Pagar la tarjeta sigue siendo una transferencia: sale de tu dinero y baja la deuda.

alter table public.accounts add column credit_limit bigint check (credit_limit > 0);
comment on column public.accounts.credit_limit is 'Cupo total de una tarjeta de crédito (CLP).';
grant insert (credit_limit) on public.accounts to authenticated;
grant update (credit_limit) on public.accounts to authenticated;

-- El cupo, como el día de facturación, solo existe en tarjetas de crédito.
create or replace function public.accounts_before_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.household_id := old.household_id;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    new.is_unassigned := old.is_unassigned;
    -- El bolsillo "Sin cuenta" no se renombra, archiva ni elimina.
    if old.is_unassigned then
      new.name := old.name;
      new.type := old.type;
      new.institution_id := null;
      new.statement_day := null;
      new.credit_limit := null;
      new.closed_at := null;
      new.deleted_at := old.deleted_at;
      return new;
    end if;
  end if;
  if new.type <> 'credit' then
    new.statement_day := null;
    new.credit_limit := null;
  end if;
  if new.is_unassigned then
    return new;
  end if;
  new.name := btrim(new.name);
  if new.institution_id is not null
     and not exists (select 1 from public.institutions_catalog() c where c.id = new.institution_id) then
    raise exception 'Institución desconocida' using errcode = '22023';
  end if;
  if new.deleted_at is null and exists (
    select 1 from public.accounts a
    where a.household_id = new.household_id and a.id <> new.id and a.deleted_at is null
      and not a.is_unassigned and lower(a.name) = lower(new.name)
  ) then
    raise exception 'Ya existe una cuenta llamada "%" en este espacio', new.name using errcode = '23505';
  end if;
  return new;
end;
$$;

drop function api.create_account(uuid, text, text, text, bigint, date, int);
drop function api.accounts(uuid);
drop function api.update_account(uuid, text, text, text, int);

create function api.accounts(p_space_id uuid)
returns table (
  id uuid, name text, type text, institution_id text, institution_name text, on_budget boolean,
  closed_at timestamptz, sort_order int, balance bigint, opening_balance bigint, opening_date date,
  created_at timestamptz, is_unassigned boolean, reserved bigint, statement_day int, credit_limit bigint
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    a.id, a.name, a.type, a.institution_id, c.name, a.on_budget, a.closed_at, a.sort_order,
    coalesce((
      select sum(t.amount) from public.transactions t where t.account_id = a.id and t.deleted_at is null
    ), 0)::bigint,
    o.amount, o.date, a.created_at, a.is_unassigned,
    coalesce((
      select sum(gc.amount) from public.goal_contributions gc
      join public.goals g on g.id = gc.goal_id and g.deleted_at is null
      where gc.account_id = a.id and gc.deleted_at is null and gc.user_id = (select auth.uid())
    ), 0)::bigint,
    a.statement_day::int,
    a.credit_limit
  from public.accounts a
  left join public.institutions_catalog() c on c.id = a.institution_id
  left join public.transactions o on o.account_id = a.id and o.kind = 'opening' and o.deleted_at is null
  where a.household_id = p_space_id and a.deleted_at is null
  order by (a.closed_at is null) desc, a.is_unassigned, a.sort_order, a.created_at, a.id;
$$;

create function api.create_account(
  p_space_id uuid,
  p_name text,
  p_type text,
  p_institution_id text default null,
  p_opening_balance bigint default 0,
  p_opening_date date default null,
  p_statement_day int default null,
  p_credit_limit bigint default null
)
returns table (
  id uuid, name text, type text, institution_id text, institution_name text, on_budget boolean,
  closed_at timestamptz, sort_order int, balance bigint, opening_balance bigint, opening_date date,
  created_at timestamptz, is_unassigned boolean, reserved bigint, statement_day int, credit_limit bigint
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_id uuid;
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;
  if p_type is null or p_type not in ('debit', 'credit', 'tracking') then
    raise exception 'Tipo de cuenta inválido (débito, crédito o solo seguimiento)' using errcode = '22023';
  end if;

  insert into public.accounts (household_id, name, type, institution_id, statement_day, credit_limit, sort_order)
  values (
    p_space_id, p_name, p_type, nullif(btrim(p_institution_id), ''), p_statement_day, p_credit_limit,
    coalesce((
      select max(a.sort_order) + 1 from public.accounts a
      where a.household_id = p_space_id and not a.is_unassigned
    ), 0)
  )
  returning accounts.id into v_id;

  if coalesce(p_opening_balance, 0) <> 0 then
    perform api.set_opening_balance(v_id, p_opening_balance, p_opening_date);
  end if;

  return query select * from api.accounts(p_space_id) x where x.id = v_id;
end;
$$;

-- Una tarjeta con compras en cuotas vivas no deja de ser de crédito.
create function api.update_account(
  p_account_id uuid,
  p_name text,
  p_type text,
  p_institution_id text default null,
  p_statement_day int default null,
  p_credit_limit bigint default null
)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  if exists (select 1 from public.accounts a where a.id = p_account_id and a.is_unassigned) then
    raise exception 'El dinero sin cuenta solo cambia su saldo' using errcode = '22023';
  end if;
  if p_type is null or p_type not in ('debit', 'credit', 'tracking') then
    raise exception 'Tipo de cuenta inválido (débito, crédito o solo seguimiento)' using errcode = '22023';
  end if;
  if p_type <> 'credit' and exists (
    select 1 from public.transactions t
    where t.account_id = p_account_id and t.installments is not null and t.deleted_at is null
  ) then
    raise exception 'La tarjeta tiene compras en cuotas: no puede dejar de ser de crédito' using errcode = '22023';
  end if;
  update public.accounts a
  set name = p_name, type = p_type, institution_id = nullif(btrim(p_institution_id), ''),
    statement_day = p_statement_day, credit_limit = p_credit_limit
  where a.id = p_account_id and a.deleted_at is null;
  if not found then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
end;
$$;

-- El saldo al cierre de cada mes es tu dinero: sin la deuda de las tarjetas.
create or replace function api.cash_flow(p_space_id uuid, p_months int default 6)
returns table (month text, income bigint, expense bigint, end_balance bigint)
language plpgsql
stable
security invoker
set search_path = ''
as $$
#variable_conflict use_column
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;
  if p_months is null or p_months < 1 or p_months > 24 then
    raise exception 'Entre 1 y 24 meses' using errcode = '22023';
  end if;

  return query
  with months as (
    select (public.month_start(public.current_month()) - make_interval(months => g))::date as d0
    from generate_series(p_months - 1, 0, -1) as g
  ),
  tx as (
    select t.kind, t.amount, t.date, a.on_budget and a.type <> 'credit' as on_budget
    from public.transactions t
    join public.accounts a on a.id = t.account_id
    where a.household_id = p_space_id and a.deleted_at is null and t.deleted_at is null
  ),
  spending as (
    select s.month, s.amount
    from public.monthly_spending s
    join public.accounts a on a.id = s.account_id
    where a.household_id = p_space_id and a.deleted_at is null
  )
  select
    to_char(m.d0, 'YYYY-MM'),
    coalesce((select sum(x.amount) from tx x where x.kind = 'income'
      and x.date >= m.d0 and x.date < (m.d0 + interval '1 month')::date), 0)::bigint,
    coalesce((select sum(s.amount) from spending s where s.month = to_char(m.d0, 'YYYY-MM')), 0)::bigint,
    coalesce((select sum(x.amount) from tx x where x.on_budget
      and x.date < (m.d0 + interval '1 month')::date), 0)::bigint
  from months m
  order by m.d0;
end;
$$;

-- Saldo día a día: también sin la deuda de las tarjetas.
create or replace function api.daily_balance(p_space_id uuid, p_month text default null)
returns table (day date, income bigint, expense bigint, balance bigint)
language plpgsql
stable
security invoker
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_d0 date := public.month_start(coalesce(p_month, public.current_month()));
  v_last date;
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;
  v_last := least((v_d0 + interval '1 month')::date - 1, public.today_cl());

  return query
  with days as (
    select gs::date as d from generate_series(v_d0, v_last, interval '1 day') as gs
  ),
  tx as (
    select t.kind, t.amount, t.date, a.on_budget and a.type <> 'credit' as on_budget
    from public.transactions t
    join public.accounts a on a.id = t.account_id
    where a.household_id = p_space_id and a.deleted_at is null and t.deleted_at is null
      and t.date <= v_last
  )
  select
    d.d,
    coalesce((select sum(x.amount) from tx x where x.kind = 'income' and x.date = d.d), 0)::bigint,
    coalesce((select -sum(x.amount) from tx x where x.kind = 'expense' and x.date = d.d), 0)::bigint,
    coalesce((select sum(x.amount) from tx x where x.on_budget and x.date <= d.d), 0)::bigint
  from days d
  order by d.d;
end;
$$;

-- Home: el saldo es tu dinero; la deuda va aparte con el cupo total y lo disponible de las tarjetas.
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
  usd_date date,
  installments_month bigint,
  installments_next bigint,
  credit_limit bigint,
  credit_available bigint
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
    select a.type, a.on_budget, a.closed_at, a.is_unassigned, a.credit_limit, x.balance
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
  spending as (
    select s.month, s.amount, s.installment_no
    from public.monthly_spending s
    join public.accounts a on a.id = s.account_id
    where a.household_id = p_space_id and a.deleted_at is null
  ),
  bud as (select * from api.budget(p_space_id, v_month)),
  uf as (select r.value_clp, r.date from public.exchange_rates r
         where r.currency = 'UF' and r.date <= public.today_cl() order by r.date desc limit 1),
  usd as (select r.value_clp, r.date from public.exchange_rates r
          where r.currency = 'USD' and r.date <= public.today_cl() order by r.date desc limit 1)
  select
    v_month,
    coalesce((select sum(acc.balance) from acc where acc.on_budget and acc.type <> 'credit'), 0)::bigint,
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
    coalesce((select sum(s.amount) from spending s where s.month = v_month), 0)::bigint,
    to_char(v_p0, 'YYYY-MM'),
    coalesce((select sum(mov.amount) from mov where mov.kind = 'income'
      and mov.date >= v_p0 and mov.date < v_d0), 0)::bigint,
    coalesce((select sum(s.amount) from spending s where s.month = to_char(v_p0, 'YYYY-MM')), 0)::bigint,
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
    (select usd.date from usd),
    coalesce((select sum(s.amount) from spending s
      where s.month = v_month and s.installment_no is not null), 0)::bigint,
    coalesce((select sum(s.amount) from spending s
      where s.month = public.month_add(v_month, 1) and s.installment_no is not null), 0)::bigint,
    (select sum(acc.credit_limit) from acc where acc.type = 'credit' and acc.closed_at is null)::bigint,
    (select sum(acc.credit_limit + acc.balance) from acc
      where acc.type = 'credit' and acc.closed_at is null and acc.credit_limit is not null)::bigint;
end;
$$;

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
