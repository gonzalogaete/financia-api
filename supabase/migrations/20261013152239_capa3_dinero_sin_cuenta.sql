-- Capa 3 — Dinero sin cuenta (D-036, punto 8).
-- Cada espacio tiene un bolsillo "Sin cuenta" (accounts.is_unassigned) para el dinero que no se
-- quiere asignar a una cuenta. Se crea al primer uso, no se renombra, archiva ni elimina, y solo
-- se le cambia el saldo. Así todo movimiento sigue viviendo en una cuenta (modelo canónico) y la
-- app permite registrar "sin cuenta".

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Columna, índices y reglas
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.accounts add column is_unassigned boolean not null default false;
comment on column public.accounts.is_unassigned is
  'Bolsillo "Sin cuenta" del espacio (uno por espacio). Lo crea public.unassigned_account.';
create unique index accounts_unassigned_key
  on public.accounts (household_id) where is_unassigned and deleted_at is null;
drop index public.accounts_name_key;
create unique index accounts_name_key
  on public.accounts (household_id, lower(btrim(name))) where deleted_at is null and not is_unassigned;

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
      new.closed_at := null;
      new.deleted_at := old.deleted_at;
      return new;
    end if;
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

-- Bolsillo "Sin cuenta" del espacio: lo devuelve o lo crea. Definer porque is_unassigned no se
-- puede insertar desde la app; valida la membresía de quien llama.
create function public.unassigned_account(p_space_id uuid)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('public.unassigned_account:' || p_space_id::text, 0));
  select a.id into v_id from public.accounts a
  where a.household_id = p_space_id and a.is_unassigned and a.deleted_at is null;
  if v_id is null then
    insert into public.accounts (household_id, name, type, is_unassigned, sort_order, created_by)
    values (p_space_id, 'Sin cuenta', 'debit', true, 1000000, (select auth.uid()))
    returning id into v_id;
  end if;
  return v_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. API de cuentas: is_unassigned visible; el bolsillo solo cambia su saldo
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.create_account(uuid, text, text, text, bigint, date);
drop function api.accounts(uuid);

create function api.accounts(p_space_id uuid)
returns table (
  id uuid, name text, type text, institution_id text, institution_name text, on_budget boolean,
  closed_at timestamptz, sort_order int, balance bigint, opening_balance bigint, opening_date date,
  created_at timestamptz, is_unassigned boolean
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
    o.amount, o.date, a.created_at, a.is_unassigned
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
  p_opening_date date default null
)
returns table (
  id uuid, name text, type text, institution_id text, institution_name text, on_budget boolean,
  closed_at timestamptz, sort_order int, balance bigint, opening_balance bigint, opening_date date,
  created_at timestamptz, is_unassigned boolean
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

  insert into public.accounts (household_id, name, type, institution_id, sort_order)
  values (
    p_space_id, p_name, p_type, nullif(btrim(p_institution_id), ''),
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

-- Cuánto dinero hay sin cuenta en el espacio (queda como su saldo inicial).
create function api.set_unassigned_balance(p_space_id uuid, p_amount bigint)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  perform api.set_opening_balance(public.unassigned_account(p_space_id), p_amount, null);
end;
$$;

create or replace function api.update_account(p_account_id uuid, p_name text, p_type text, p_institution_id text default null)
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
  update public.accounts a
  set name = p_name, type = p_type, institution_id = nullif(btrim(p_institution_id), '')
  where a.id = p_account_id and a.deleted_at is null;
  if not found then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
end;
$$;

create or replace function api.close_account(p_account_id uuid, p_closed boolean)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  if exists (select 1 from public.accounts a where a.id = p_account_id and a.is_unassigned) then
    raise exception 'El dinero sin cuenta no se archiva' using errcode = '22023';
  end if;
  update public.accounts a
  set closed_at = case when p_closed then coalesce(a.closed_at, now()) end
  where a.id = p_account_id and a.deleted_at is null;
  if not found then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
end;
$$;

create or replace function api.delete_account(p_account_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  if not exists (select 1 from public.accounts a where a.id = p_account_id and a.deleted_at is null) then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
  if exists (select 1 from public.accounts a where a.id = p_account_id and a.is_unassigned) then
    raise exception 'El dinero sin cuenta no se elimina; deja su saldo en cero' using errcode = '22023';
  end if;
  if exists (
    select 1 from public.transactions t
    where t.account_id = p_account_id and t.kind <> 'opening' and t.deleted_at is null
  ) then
    raise exception 'La cuenta tiene movimientos: archívala en vez de eliminarla' using errcode = 'P0001';
  end if;
  update public.transactions t set deleted_at = now()
  where t.account_id = p_account_id and t.deleted_at is null;
  update public.accounts a set deleted_at = now() where a.id = p_account_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Movimientos: sin cuenta = el bolsillo del espacio (p_space_id)
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.create_transaction(uuid, text, bigint, date, uuid, text, text);
drop function api.update_transaction(uuid, uuid, bigint, date, uuid, text, text);
drop function api.create_transfer(uuid, uuid, bigint, date, text);

-- Gasto o ingreso. Sin p_account_id va al dinero sin cuenta de p_space_id.
create function api.create_transaction(
  p_kind text,
  p_amount bigint,
  p_account_id uuid default null,
  p_space_id uuid default null,
  p_date date default null,
  p_envelope_id uuid default null,
  p_payee text default null,
  p_notes text default null
)
returns uuid
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_account uuid := coalesce(p_account_id, public.unassigned_account(p_space_id));
  v_space uuid := public.account_space(coalesce(p_account_id, public.unassigned_account(p_space_id)));
  v_id uuid;
begin
  if p_kind is null or p_kind not in ('expense', 'income') then
    raise exception 'Tipo de movimiento inválido (gasto o ingreso)' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero' using errcode = '22023';
  end if;
  if exists (select 1 from public.accounts a where a.id = v_account and a.closed_at is not null) then
    raise exception 'La cuenta está archivada' using errcode = '22023';
  end if;
  if p_kind = 'income' and p_envelope_id is not null then
    raise exception 'Un ingreso no va en un sobre' using errcode = '22023';
  end if;

  insert into public.transactions (account_id, envelope_id, payee_id, kind, amount, date, notes)
  values (
    v_account, p_envelope_id, public.payee_for(v_space, p_payee), p_kind,
    case when p_kind = 'expense' then -p_amount else p_amount end,
    coalesce(p_date, public.today_cl()), nullif(btrim(p_notes), '')
  )
  returning id into v_id;
  return v_id;
end;
$$;

-- Sin p_account_id, el movimiento pasa al dinero sin cuenta de su espacio.
create function api.update_transaction(
  p_id uuid,
  p_amount bigint,
  p_date date,
  p_account_id uuid default null,
  p_envelope_id uuid default null,
  p_payee text default null,
  p_notes text default null
)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_kind text;
  v_space uuid;
  v_account uuid;
begin
  select t.kind, a.household_id into v_kind, v_space from public.transactions t
  join public.accounts a on a.id = t.account_id
  where t.id = p_id and t.deleted_at is null and a.deleted_at is null;
  if v_kind is null then
    raise exception 'El movimiento no existe' using errcode = '42501';
  end if;
  if v_kind not in ('expense', 'income') then
    raise exception 'Este movimiento se edita desde su cuenta o se elimina y se vuelve a crear' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero' using errcode = '22023';
  end if;
  v_account := coalesce(p_account_id, public.unassigned_account(v_space));

  update public.transactions t set
    account_id = v_account,
    amount = case when v_kind = 'expense' then -p_amount else p_amount end,
    date = coalesce(p_date, t.date),
    envelope_id = case when v_kind = 'expense' then p_envelope_id end,
    payee_id = public.payee_for(v_space, p_payee),
    notes = nullif(btrim(p_notes), '')
  where t.id = p_id;
end;
$$;

-- Transferencia dentro de un espacio. Una cuenta vacía (NULL) es el dinero sin cuenta de p_space_id.
create function api.create_transfer(
  p_amount bigint,
  p_from_account_id uuid default null,
  p_to_account_id uuid default null,
  p_space_id uuid default null,
  p_date date default null,
  p_notes text default null
)
returns uuid
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_from uuid := coalesce(p_from_account_id, public.unassigned_account(p_space_id));
  v_to uuid := coalesce(p_to_account_id, public.unassigned_account(p_space_id));
  v_out uuid := gen_random_uuid();
  v_in uuid := gen_random_uuid();
  v_date date := coalesce(p_date, public.today_cl());
  v_notes text := nullif(btrim(p_notes), '');
begin
  if v_from = v_to then
    raise exception 'Elige dos cuentas distintas' using errcode = '22023';
  end if;
  if public.account_space(v_from) <> public.account_space(v_to) then
    raise exception 'Las dos cuentas deben ser del mismo espacio' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero' using errcode = '22023';
  end if;
  if exists (select 1 from public.accounts a where a.id in (v_from, v_to) and a.closed_at is not null) then
    raise exception 'La cuenta está archivada' using errcode = '22023';
  end if;

  insert into public.transactions (id, account_id, kind, amount, date, notes, transfer_id)
  values
    (v_out, v_from, 'transfer', -p_amount, v_date, v_notes, v_in),
    (v_in, v_to, 'transfer', p_amount, v_date, v_notes, v_out);
  return v_out;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Home: el bolsillo no cuenta como "cuenta" en el resumen
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.home(p_space_id uuid, p_month text default null)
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
-- 5. Permisos de funciones
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.is_household_member(uuid) to authenticated;
grant execute on function public.is_household_owner(uuid) to authenticated;
grant execute on function public.shares_household_with(uuid) to authenticated;
grant execute on function public.current_user_has_password() to authenticated;
grant execute on function public.current_month() to authenticated;
grant execute on function public.today_cl() to authenticated;
grant execute on function public.month_start(text) to authenticated;
grant execute on function public.institutions_catalog() to authenticated;
grant execute on function public.rate_on(text, date) to authenticated;
grant execute on function public.to_clp(numeric, text, text) to authenticated;
grant execute on function public.payee_for(uuid, text) to authenticated;
grant execute on function public.account_space(uuid) to authenticated;
grant execute on function public.unassigned_account(uuid) to authenticated;

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
