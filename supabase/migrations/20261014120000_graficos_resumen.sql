-- Gráficos del resumen (Home): flujo de los últimos meses y saldo día a día.
-- Solo lectura y derivado de transactions (el único hecho); no hay tablas nuevas. Ingresos y
-- gastos cuentan todas las cuentas del espacio (como api.home); el saldo, las del presupuesto
-- (débito, crédito y dinero sin cuenta; no las de seguimiento).

-- Ingresos, gastos y saldo al cierre de cada uno de los últimos p_months meses (incluye el actual).
create function api.cash_flow(p_space_id uuid, p_months int default 6)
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
    select t.kind, t.amount, t.date, a.on_budget
    from public.transactions t
    join public.accounts a on a.id = t.account_id
    where a.household_id = p_space_id and a.deleted_at is null and t.deleted_at is null
  )
  select
    to_char(m.d0, 'YYYY-MM'),
    coalesce((select sum(x.amount) from tx x where x.kind = 'income'
      and x.date >= m.d0 and x.date < (m.d0 + interval '1 month')::date), 0)::bigint,
    coalesce((select -sum(x.amount) from tx x where x.kind = 'expense'
      and x.date >= m.d0 and x.date < (m.d0 + interval '1 month')::date), 0)::bigint,
    coalesce((select sum(x.amount) from tx x where x.on_budget
      and x.date < (m.d0 + interval '1 month')::date), 0)::bigint
  from months m
  order by m.d0;
end;
$$;

-- Día a día de un mes (hasta hoy si es el actual): lo que entró, lo que salió y el saldo al cierre.
create function api.daily_balance(p_space_id uuid, p_month text default null)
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
    select t.kind, t.amount, t.date, a.on_budget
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

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
