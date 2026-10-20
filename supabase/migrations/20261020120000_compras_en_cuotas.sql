-- Finan-038: compras en cuotas con tarjeta de crédito (D-009, D-043).
-- Sin tablas nuevas: la compra es un solo movimiento (el hecho) por el total, y sabe en cuántas
-- cuotas se paga (transactions.installments) y en qué mes se factura la primera
-- (transactions.installments_from). La deuda de la tarjeta sube completa el día de la compra; el
-- presupuesto cuenta cada cuota en el mes en que se factura. Las cuotas se derivan: nunca se
-- guardan filas futuras. Cada tarjeta guarda su día de facturación (accounts.statement_day), con el
-- que se propone el mes de la primera cuota.

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Columnas
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.accounts
  add column statement_day smallint check (statement_day between 1 and 31);
comment on column public.accounts.statement_day is
  'Día de facturación de una tarjeta de crédito: lo comprado hasta ese día entra en la facturación del mes.';

alter table public.transactions
  add column installments smallint check (installments between 2 and 48),
  add column installments_from text check (installments_from ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  add constraint transactions_installments_expense check (installments is null or kind = 'expense'),
  add constraint transactions_installments_from check ((installments is null) = (installments_from is null));
comment on column public.transactions.installments is 'Compra en cuotas: cuántas (el monto es el total).';
comment on column public.transactions.installments_from is 'Mes (AAAA-MM) en que se factura la primera cuota.';

grant insert (statement_day) on public.accounts to authenticated;
grant update (statement_day) on public.accounts to authenticated;
grant insert (installments, installments_from) on public.transactions to authenticated;
grant update (installments, installments_from) on public.transactions to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Utilidades de cuotas
-- ─────────────────────────────────────────────────────────────────────────────

-- Meses desde el año 0 ('2026-10' → 2026*12 + 9), para restar meses.
create function public.month_index(p_month text)
returns int
language sql
immutable
set search_path = ''
as $$
  select substr(p_month, 1, 4)::int * 12 + substr(p_month, 6, 2)::int - 1;
$$;

create function public.month_add(p_month text, p_months int)
returns text
language sql
immutable
set search_path = ''
as $$
  select to_char(public.month_start(p_month) + make_interval(months => p_months), 'YYYY-MM');
$$;

-- Cuota k (1..n) de un total en n cuotas: el total dividido en partes iguales y la última absorbe el
-- redondeo. Con interés, el total ya es n × cuota y todas quedan iguales.
create function public.installment_amount(p_total bigint, p_n int, p_k int)
returns bigint
language sql
immutable
set search_path = ''
as $$
  select case
    when p_k < 1 or p_k > p_n then 0
    when p_k < p_n then p_total / p_n
    else p_total - (p_total / p_n) * (p_n - 1)
  end;
$$;

-- Mes en que se factura la primera cuota: lo comprado hasta el día de facturación entra en la de ese
-- mes; después, en la del mes siguiente. Sin día de facturación, el mes siguiente.
create function public.first_installment_month(p_statement_day int, p_date date)
returns text
language sql
immutable
set search_path = ''
as $$
  select to_char(
    case
      when p_statement_day is not null and extract(day from p_date)::int <= least(
        p_statement_day,
        extract(day from (date_trunc('month', p_date) + interval '1 month - 1 day'))::int
      ) then date_trunc('month', p_date)
      else date_trunc('month', p_date) + interval '1 month'
    end,
    'YYYY-MM'
  );
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Lo que pesa en el presupuesto cada mes (un solo cálculo)
-- ─────────────────────────────────────────────────────────────────────────────

-- Gastos por mes: los normales en el mes de su fecha; las compras en cuotas, una cuota por mes.
-- security_invoker: respeta la RLS de transactions.
create view public.monthly_spending with (security_invoker = true) as
  select t.id as transaction_id, t.account_id, t.envelope_id,
    to_char(t.date, 'YYYY-MM') as month, -t.amount as amount, null::int as installment_no
  from public.transactions t
  where t.kind = 'expense' and t.deleted_at is null and t.installments is null
  union all
  select t.id, t.account_id, t.envelope_id,
    public.month_add(t.installments_from, k - 1),
    public.installment_amount(-t.amount, t.installments, k), k
  from public.transactions t
  cross join lateral generate_series(1, t.installments::int) as k
  where t.kind = 'expense' and t.deleted_at is null and t.installments is not null;

revoke all on public.monthly_spending from anon, authenticated;
grant select on public.monthly_spending to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Reglas en la DB
-- ─────────────────────────────────────────────────────────────────────────────

-- Igual que antes, y el día de facturación solo existe en tarjetas de crédito.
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
      new.closed_at := null;
      new.deleted_at := old.deleted_at;
      return new;
    end if;
  end if;
  if new.type <> 'credit' then
    new.statement_day := null;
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

-- Igual que en la capa 3, más las cuotas: solo un gasto en tarjeta de crédito; sin mes de la primera
-- cuota, se propone con el día de facturación; la primera cuota no puede ser antes de la compra ni
-- más de 12 meses después.
create or replace function public.transactions_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_space uuid;
  v_type text;
  v_statement_day int;
  v_from int;
  v_bought int;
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

  select a.household_id, a.type, a.statement_day into v_space, v_type, v_statement_day
  from public.accounts a where a.id = new.account_id;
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

  if new.installments is null then
    new.installments_from := null;
  else
    if new.kind <> 'expense' or v_type <> 'credit' then
      raise exception 'Solo una compra con tarjeta de crédito va en cuotas' using errcode = '22023';
    end if;
    if new.installments_from is null then
      new.installments_from := public.first_installment_month(v_statement_day, new.date);
    end if;
    v_from := public.month_index(new.installments_from);
    v_bought := public.month_index(to_char(new.date, 'YYYY-MM'));
    if v_from < v_bought or v_from > v_bought + 12 then
      raise exception 'La primera cuota va entre el mes de la compra y 12 meses después' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. Cuentas: día de facturación
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.create_account(uuid, text, text, text, bigint, date);
drop function api.accounts(uuid);
drop function api.update_account(uuid, text, text, text);

create function api.accounts(p_space_id uuid)
returns table (
  id uuid, name text, type text, institution_id text, institution_name text, on_budget boolean,
  closed_at timestamptz, sort_order int, balance bigint, opening_balance bigint, opening_date date,
  created_at timestamptz, is_unassigned boolean, reserved bigint, statement_day int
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
    a.statement_day::int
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
  p_statement_day int default null
)
returns table (
  id uuid, name text, type text, institution_id text, institution_name text, on_budget boolean,
  closed_at timestamptz, sort_order int, balance bigint, opening_balance bigint, opening_date date,
  created_at timestamptz, is_unassigned boolean, reserved bigint, statement_day int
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

  insert into public.accounts (household_id, name, type, institution_id, statement_day, sort_order)
  values (
    p_space_id, p_name, p_type, nullif(btrim(p_institution_id), ''), p_statement_day,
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
  p_statement_day int default null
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
    statement_day = p_statement_day
  where a.id = p_account_id and a.deleted_at is null;
  if not found then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. Movimientos: registrar y editar en cuotas
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.transactions(uuid, text, uuid, uuid, boolean, int);
drop function api.create_transaction(text, bigint, uuid, uuid, date, uuid, text, text);
drop function api.update_transaction(uuid, bigint, date, uuid, uuid, text, text);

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
  created_by uuid, created_by_name text, created_at timestamptz,
  installments int, installments_from text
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
    t.created_by, pr.display_name, t.created_at,
    t.installments::int, t.installments_from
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

-- Gasto o ingreso. Sin p_account_id va al dinero sin cuenta de p_space_id. Un gasto con tarjeta de
-- crédito puede ir en p_installments cuotas (el monto es el total); sin p_installments_from, la
-- primera cuota se propone con el día de facturación.
create function api.create_transaction(
  p_kind text,
  p_amount bigint,
  p_account_id uuid default null,
  p_space_id uuid default null,
  p_date date default null,
  p_envelope_id uuid default null,
  p_payee text default null,
  p_notes text default null,
  p_installments int default null,
  p_installments_from text default null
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
  if p_installments is not null and (p_installments < 2 or p_installments > 48) then
    raise exception 'Entre 2 y 48 cuotas' using errcode = '22023';
  end if;

  insert into public.transactions (
    account_id, envelope_id, payee_id, kind, amount, date, notes, installments, installments_from
  )
  values (
    v_account, p_envelope_id, public.payee_for(v_space, p_payee), p_kind,
    case when p_kind = 'expense' then -p_amount else p_amount end,
    coalesce(p_date, public.today_cl()), nullif(btrim(p_notes), ''),
    p_installments, case when p_installments is not null then p_installments_from end
  )
  returning id into v_id;
  return v_id;
end;
$$;

-- Sin p_account_id, el movimiento pasa al dinero sin cuenta de su espacio. Sin p_installments, la
-- compra deja de ir en cuotas.
create function api.update_transaction(
  p_id uuid,
  p_amount bigint,
  p_date date,
  p_account_id uuid default null,
  p_envelope_id uuid default null,
  p_payee text default null,
  p_notes text default null,
  p_installments int default null,
  p_installments_from text default null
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
  if p_installments is not null and (p_installments < 2 or p_installments > 48) then
    raise exception 'Entre 2 y 48 cuotas' using errcode = '22023';
  end if;
  v_account := coalesce(p_account_id, public.unassigned_account(v_space));

  update public.transactions t set
    account_id = v_account,
    amount = case when v_kind = 'expense' then -p_amount else p_amount end,
    date = coalesce(p_date, t.date),
    envelope_id = case when v_kind = 'expense' then p_envelope_id end,
    payee_id = public.payee_for(v_space, p_payee),
    notes = nullif(btrim(p_notes), ''),
    installments = p_installments,
    installments_from = case when p_installments is not null then p_installments_from end
  where t.id = p_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 7. Cuotas de un mes
-- ─────────────────────────────────────────────────────────────────────────────

-- Compras en cuotas del espacio que siguen vigentes en p_month (ya compradas y con alguna cuota en
-- ese mes o después): qué cuota se factura ese mes, cuánto va facturado, cuánto falta y la cuota del
-- mes siguiente.
create function api.installments(p_space_id uuid, p_month text default null)
returns table (
  id uuid, date date, account_id uuid, account_name text, envelope_id uuid, envelope_name text,
  payee_name text, notes text, total bigint, installments int, installments_from text,
  last_month text, installment_no int, month_amount bigint, billed bigint, remaining bigint,
  next_amount bigint
)
language plpgsql
stable
security invoker
set search_path = ''
as $$
#variable_conflict use_column
declare
  v_month text := coalesce(p_month, public.current_month());
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;
  return query
  with plan as (
    select t.*, -t.amount as total_amount,
      public.month_index(v_month) - public.month_index(t.installments_from) + 1 as k
    from public.transactions t
    join public.accounts a on a.id = t.account_id
    where a.household_id = p_space_id and a.deleted_at is null and t.deleted_at is null
      and t.installments is not null
      and t.date < (public.month_start(v_month) + interval '1 month')::date
      and public.month_index(t.installments_from) + t.installments - 1 >= public.month_index(v_month)
  ),
  calc as (
    select x.*, greatest(least(x.k, x.installments), 0) as done from plan x
  )
  select
    c.id, c.date, a.id, a.name, e.id, e.name, p.name, c.notes,
    c.total_amount, c.installments::int, c.installments_from,
    public.month_add(c.installments_from, c.installments - 1),
    case when c.k between 1 and c.installments then c.k end,
    public.installment_amount(c.total_amount, c.installments, c.k),
    case when c.done = c.installments then c.total_amount else (c.total_amount / c.installments) * c.done end,
    c.total_amount - case when c.done = c.installments then c.total_amount
                          else (c.total_amount / c.installments) * c.done end,
    public.installment_amount(c.total_amount, c.installments, c.k + 1)
  from calc c
  join public.accounts a on a.id = c.account_id
  left join public.envelopes e on e.id = c.envelope_id
  left join public.payees p on p.id = c.payee_id
  order by c.date desc, c.created_at desc, c.id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 8. Presupuesto, Home y flujo: los gastos del mes salen de monthly_spending
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function api.budget(p_space_id uuid, p_month text default null)
returns table (
  envelope_id uuid, group_id uuid, name text, is_mandatory boolean, sort_order int,
  plan_amount numeric, plan_currency text, plan_from text,
  planned bigint, budgeted bigint, is_override boolean, spent bigint, available bigint,
  pays_once boolean, last_account_id uuid, is_contribution boolean, movement_count int
)
language sql
stable
security invoker
set search_path = ''
as $$
  with m as (
    select coalesce(p_month, public.current_month()) as month
  ),
  base as (
    select
      e.id, e.group_id, e.name, e.is_mandatory, e.sort_order, e.pays_once, e.kind = 'contribution_out' as is_contribution,
      p.amount as plan_amount, p.currency as plan_currency, p.effective_from::text as plan_from,
      case
        when e.kind = 'contribution_out' then public.my_required_contribution(e.linked_household_id, m.month)
        else public.to_clp(p.amount, p.currency, m.month)
      end as planned,
      em.budgeted as override,
      coalesce((
        select sum(s.amount) from public.monthly_spending s
        where s.envelope_id = e.id and s.month = m.month
      ), 0)::bigint as spent,
      (
        select t.account_id from public.transactions t
        join public.accounts a on a.id = t.account_id
        where t.envelope_id = e.id and t.kind = 'expense' and t.deleted_at is null
          and a.deleted_at is null and a.closed_at is null
        order by t.date desc, t.created_at desc
        limit 1
      ) as last_account_id,
      (
        select count(*)::int from public.transactions t
        where t.envelope_id = e.id and t.deleted_at is null
      ) as movement_count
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
    b.last_account_id,
    b.is_contribution,
    b.movement_count
  from base b
  order by b.sort_order, b.name, b.id;
$$;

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
    select t.kind, t.amount, t.date, a.on_budget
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

-- Igual que antes, con los gastos del mes según monthly_spending y las cuotas de este mes y el próximo.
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
  installments_next bigint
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
      where s.month = public.month_add(v_month, 1) and s.installment_no is not null), 0)::bigint;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 9. Permisos de funciones
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on function public.month_index(text) from public, anon;
revoke execute on function public.month_add(text, int) from public, anon;
revoke execute on function public.installment_amount(bigint, int, int) from public, anon;
revoke execute on function public.first_installment_month(int, date) from public, anon;
grant execute on function public.month_index(text) to authenticated;
grant execute on function public.month_add(text, int) to authenticated;
grant execute on function public.installment_amount(bigint, int, int) to authenticated;
grant execute on function public.first_installment_month(int, date) to authenticated;
revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
