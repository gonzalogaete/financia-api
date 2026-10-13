-- Capa 3 — Movimientos e histórico (D-036).
-- Gastos, ingresos y transferencias son filas de transactions (la única fuente de hechos, D-032).
-- Reglas: gasto negativo y, si tiene sobre, del mismo espacio; ingreso positivo y sin sobre; una
-- transferencia son dos filas unidas por transfer_id, en cuentas del mismo espacio, con montos
-- opuestos (el aporte al Hogar entre espacios llega en la capa 4). Se puede registrar con fecha de
-- meses anteriores, nunca futura. Los sobres se reinician cada mes con su monto (sin arrastre).

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Destinatarios ("dónde") y columnas nuevas de transactions
-- ─────────────────────────────────────────────────────────────────────────────

create table public.payees (
  id           uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households (id) on delete cascade,
  name         text not null check (char_length(btrim(name)) between 1 and 60),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  deleted_at   timestamptz
);
create unique index payees_name_key
  on public.payees (household_id, lower(btrim(name))) where deleted_at is null;
create trigger payees_set_updated_at before update on public.payees
  for each row execute function public.set_updated_at();

alter table public.transactions
  add column payee_id    uuid references public.payees (id) on delete set null,
  add column transfer_id uuid references public.transactions (id) on delete set null,
  add constraint transactions_expense_negative check (kind <> 'expense' or amount < 0),
  add constraint transactions_income_positive check (kind <> 'income' or amount > 0),
  add constraint transactions_envelope_only_expense check (kind = 'expense' or envelope_id is null),
  add constraint transactions_transfer_pair check ((kind = 'transfer') = (transfer_id is not null)),
  add constraint transactions_transfer_not_self check (transfer_id is null or transfer_id <> id);
create index transactions_payee_idx on public.transactions (payee_id);
create index transactions_transfer_idx on public.transactions (transfer_id);

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Reglas en la DB (también protegen la escritura directa por la Data API)
-- ─────────────────────────────────────────────────────────────────────────────

-- Reemplaza la de la capa 2: la cuenta puede cambiar dentro del mismo espacio, y se validan
-- destinatario y fecha.
create or replace function public.transactions_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_space uuid;
begin
  if tg_op = 'UPDATE' then
    new.kind := old.kind;
    new.transfer_id := old.transfer_id;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    if new.account_id <> old.account_id then
      if old.kind in ('opening', 'transfer') or not exists (
        select 1 from public.accounts a, public.accounts b
        where a.id = old.account_id and b.id = new.account_id and a.household_id = b.household_id
      ) then
        raise exception 'El movimiento solo puede pasar a otra cuenta del mismo espacio' using errcode = '22023';
      end if;
    end if;
  end if;

  select a.household_id into v_space from public.accounts a where a.id = new.account_id;
  if new.envelope_id is not null and not exists (
    select 1 from public.envelopes e where e.id = new.envelope_id and e.household_id = v_space
  ) then
    raise exception 'La cuenta y el sobre deben ser del mismo espacio' using errcode = '22023';
  end if;
  if new.payee_id is not null and not exists (
    select 1 from public.payees p where p.id = new.payee_id and p.household_id = v_space
  ) then
    raise exception 'El destinatario no es de este espacio' using errcode = '22023';
  end if;
  if new.date > public.today_cl() and new.deleted_at is null then
    raise exception 'La fecha no puede ser futura' using errcode = '22023';
  end if;
  if new.date < date '2000-01-01' then
    raise exception 'Fecha inválida' using errcode = '22023';
  end if;
  return new;
end;
$$;

-- Al cerrar la transacción, cada transferencia tiene su par: misma fecha y espacio, monto opuesto,
-- y ambas vivas o ambas borradas.
create function public.transactions_check_transfer()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ok boolean;
begin
  select exists (
    select 1
    from public.transactions o
    join public.accounts a on a.id = new.account_id
    join public.accounts b on b.id = o.account_id
    where o.id = new.transfer_id
      and o.kind = 'transfer'
      and o.transfer_id = new.id
      and o.amount = -new.amount
      and o.date = new.date
      and o.account_id <> new.account_id
      and a.household_id = b.household_id
      and (o.deleted_at is null) = (new.deleted_at is null)
  ) into v_ok;
  if not v_ok then
    raise exception 'Transferencia inválida: debe tener su par en otra cuenta del mismo espacio' using errcode = '22023';
  end if;
  return null;
end;
$$;
create constraint trigger transactions_check_transfer
  after insert or update on public.transactions
  deferrable initially deferred
  for each row when (new.kind = 'transfer')
  execute function public.transactions_check_transfer();

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Permisos y RLS
-- ─────────────────────────────────────────────────────────────────────────────

revoke all on public.payees from anon, authenticated;
grant select on public.payees to authenticated;
grant insert (household_id, name) on public.payees to authenticated;
alter table public.payees enable row level security;
create policy payees_select on public.payees
  for select to authenticated using (public.is_household_member(household_id));
create policy payees_insert on public.payees
  for insert to authenticated with check (public.is_household_member(household_id));

grant insert (id, payee_id, transfer_id) on public.transactions to authenticated;
grant update (account_id, payee_id) on public.transactions to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Funciones internas
-- ─────────────────────────────────────────────────────────────────────────────

-- Destinatario por nombre en el espacio: lo reutiliza o lo crea. NULL si el nombre viene vacío.
create function public.payee_for(p_space_id uuid, p_name text)
returns uuid
language plpgsql
volatile
set search_path = ''
as $$
declare
  v_name text := nullif(btrim(p_name), '');
  v_id uuid;
begin
  if v_name is null then
    return null;
  end if;
  select p.id into v_id from public.payees p
  where p.household_id = p_space_id and p.deleted_at is null and lower(p.name) = lower(v_name);
  if v_id is null then
    insert into public.payees (household_id, name) values (p_space_id, v_name) returning id into v_id;
  end if;
  return v_id;
end;
$$;

-- Espacio de una cuenta viva visible para quien llama; 42501 si no existe para él.
create function public.account_space(p_account_id uuid)
returns uuid
language plpgsql
stable
set search_path = ''
as $$
declare
  v_space uuid;
begin
  select a.household_id into v_space from public.accounts a
  where a.id = p_account_id and a.deleted_at is null;
  if v_space is null then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
  return v_space;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. API: movimientos
-- ─────────────────────────────────────────────────────────────────────────────

-- Movimientos del espacio, los más recientes primero. Filtros opcionales: mes, cuenta, sobre y
-- "sin sobre" (gastos por clasificar).
create function api.transactions(
  p_space_id uuid,
  p_month text default null,
  p_account_id uuid default null,
  p_envelope_id uuid default null,
  p_uncategorized boolean default false,
  p_limit int default 300
)
returns table (
  id uuid, date date, kind text, amount bigint,
  account_id uuid, account_name text, envelope_id uuid, envelope_name text,
  payee_name text, notes text, transfer_account_id uuid, transfer_account_name text,
  created_by uuid, created_by_name text, created_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    t.id, t.date, t.kind, t.amount,
    a.id, a.name, e.id, e.name,
    p.name, t.notes, o.account_id, oa.name,
    t.created_by, pr.display_name, t.created_at
  from public.transactions t
  join public.accounts a on a.id = t.account_id
  left join public.envelopes e on e.id = t.envelope_id
  left join public.payees p on p.id = t.payee_id
  left join public.transactions o on o.id = t.transfer_id
  left join public.accounts oa on oa.id = o.account_id
  left join public.profiles pr on pr.id = t.created_by
  where a.household_id = p_space_id
    and a.deleted_at is null
    and t.deleted_at is null
    and (p_month is null or (
      t.date >= public.month_start(p_month)
      and t.date < (public.month_start(p_month) + interval '1 month')::date
    ))
    and (p_account_id is null or t.account_id = p_account_id)
    and (p_envelope_id is null or t.envelope_id = p_envelope_id)
    and (not coalesce(p_uncategorized, false) or (t.kind = 'expense' and t.envelope_id is null))
  order by t.date desc, t.created_at desc, t.id
  limit least(greatest(coalesce(p_limit, 300), 1), 1000);
$$;

-- Gasto o ingreso. p_amount va en positivo; el signo lo pone el tipo.
create function api.create_transaction(
  p_account_id uuid,
  p_kind text,
  p_amount bigint,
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
  v_space uuid := public.account_space(p_account_id);
  v_id uuid;
begin
  if p_kind is null or p_kind not in ('expense', 'income') then
    raise exception 'Tipo de movimiento inválido (gasto o ingreso)' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero' using errcode = '22023';
  end if;
  if exists (select 1 from public.accounts a where a.id = p_account_id and a.closed_at is not null) then
    raise exception 'La cuenta está archivada' using errcode = '22023';
  end if;
  if p_kind = 'income' and p_envelope_id is not null then
    raise exception 'Un ingreso no va en un sobre' using errcode = '22023';
  end if;

  insert into public.transactions (account_id, envelope_id, payee_id, kind, amount, date, notes)
  values (
    p_account_id, p_envelope_id, public.payee_for(v_space, p_payee), p_kind,
    case when p_kind = 'expense' then -p_amount else p_amount end,
    coalesce(p_date, public.today_cl()), nullif(btrim(p_notes), '')
  )
  returning id into v_id;
  return v_id;
end;
$$;

create function api.update_transaction(
  p_id uuid,
  p_account_id uuid,
  p_amount bigint,
  p_date date,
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
begin
  select t.kind into v_kind from public.transactions t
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

  update public.transactions t set
    account_id = p_account_id,
    amount = case when v_kind = 'expense' then -p_amount else p_amount end,
    date = coalesce(p_date, t.date),
    envelope_id = case when v_kind = 'expense' then p_envelope_id end,
    payee_id = public.payee_for(public.account_space(p_account_id), p_payee),
    notes = nullif(btrim(p_notes), '')
  where t.id = p_id;
end;
$$;

-- Clasificar un gasto (o sacarlo de su sobre con NULL).
create function api.set_transaction_envelope(p_id uuid, p_envelope_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.transactions t set envelope_id = p_envelope_id
  where t.id = p_id and t.kind = 'expense' and t.deleted_at is null;
  if not found then
    raise exception 'El gasto no existe' using errcode = '42501';
  end if;
end;
$$;

-- Transferencia entre dos cuentas del mismo espacio (por ejemplo, pagar la tarjeta de crédito).
create function api.create_transfer(
  p_from_account_id uuid,
  p_to_account_id uuid,
  p_amount bigint,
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
  v_from_space uuid := public.account_space(p_from_account_id);
  v_to_space uuid := public.account_space(p_to_account_id);
  v_out uuid := gen_random_uuid();
  v_in uuid := gen_random_uuid();
  v_date date := coalesce(p_date, public.today_cl());
  v_notes text := nullif(btrim(p_notes), '');
begin
  if p_from_account_id = p_to_account_id then
    raise exception 'Elige dos cuentas distintas' using errcode = '22023';
  end if;
  if v_from_space <> v_to_space then
    raise exception 'Las dos cuentas deben ser del mismo espacio' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero' using errcode = '22023';
  end if;
  if exists (
    select 1 from public.accounts a
    where a.id in (p_from_account_id, p_to_account_id) and a.closed_at is not null
  ) then
    raise exception 'La cuenta está archivada' using errcode = '22023';
  end if;

  insert into public.transactions (id, account_id, kind, amount, date, notes, transfer_id)
  values
    (v_out, p_from_account_id, 'transfer', -p_amount, v_date, v_notes, v_in),
    (v_in, p_to_account_id, 'transfer', p_amount, v_date, v_notes, v_out);
  return v_out;
end;
$$;

-- Elimina un movimiento (una transferencia, con su par). El saldo inicial se cambia desde la cuenta.
create function api.delete_transaction(p_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_kind text;
  v_pair uuid;
begin
  select t.kind, t.transfer_id into v_kind, v_pair
  from public.transactions t where t.id = p_id and t.deleted_at is null;
  if v_kind is null then
    raise exception 'El movimiento no existe' using errcode = '42501';
  end if;
  if v_kind = 'opening' then
    raise exception 'El saldo inicial se cambia desde la cuenta' using errcode = '22023';
  end if;
  update public.transactions t set deleted_at = now()
  where t.id in (p_id, v_pair) and t.deleted_at is null;
end;
$$;

-- Destinatarios del espacio para autocompletar, los más usados primero.
create function api.payees(p_space_id uuid)
returns table (id uuid, name text)
language sql
stable
security invoker
set search_path = ''
as $$
  select p.id, p.name
  from public.payees p
  where p.household_id = p_space_id and p.deleted_at is null
  order by (select count(*) from public.transactions t where t.payee_id = p.id and t.deleted_at is null) desc,
    p.name
  limit 200;
$$;

-- Histórico de un sobre: asignado, gastado y disponible de los últimos p_months meses hasta p_month.
create function api.envelope_history(p_envelope_id uuid, p_month text default null, p_months int default 6)
returns table (month text, budgeted bigint, spent bigint, available bigint)
language plpgsql
stable
security invoker
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_space uuid;
  v_last date := public.month_start(coalesce(p_month, public.current_month()));
  v_n int := least(greatest(coalesce(p_months, 6), 1), 24);
  v_m text;
begin
  select e.household_id into v_space from public.envelopes e where e.id = p_envelope_id;
  if v_space is null then
    raise exception 'El sobre no existe' using errcode = '42501';
  end if;
  for i in reverse (v_n - 1)..0 loop
    v_m := to_char((v_last - make_interval(months => i))::date, 'YYYY-MM');
    return query
      select v_m, b.budgeted, b.spent, b.available
      from api.budget(v_space, v_m) b
      where b.envelope_id = p_envelope_id;
  end loop;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. Home: agrega el cierre del mes anterior, lo del mes y los gastos sin sobre
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.home(uuid, text);

-- Resumen del espacio para el Home. El sueldo y su aviso solo aparecen en el espacio Personal.
-- "Te sobraron": ingresos menos gastos reales del mes anterior (sin transferencias ni saldo inicial).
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
    select a.type, a.on_budget, a.closed_at, x.balance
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
    (select count(*)::int from acc where acc.closed_at is null),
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
-- 7. Permisos de funciones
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

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
