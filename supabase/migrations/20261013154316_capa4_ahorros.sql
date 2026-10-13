-- Capa 4 — Ahorros: metas, apartados y proyección (D-037).
-- Tablas del modelo canónico (D-032): goals y goal_contributions, adaptadas:
--   · Una meta vive en un espacio (Personal u Hogar). Objetivo opcional, en CLP o UF; fecha opcional;
--     "cuánto destino al mes" en CLP.
--   · Lo que llevas = saldo de la cuenta ligada (si tiene, p. ej. Fintual) + lo apartado.
--   · Apartar: el dinero queda en tu cuenta, mezclado, pero marcado para la meta (goal_contributions,
--     positivo). Usar: negativo. En una meta del Hogar cada miembro aparta lo suyo y se ve cuánto
--     lleva cada uno (nunca el sueldo).
--   · Proyección: con lo que destinas al mes y, con 3 meses de historia, con tu ritmo real.

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Tablas
-- ─────────────────────────────────────────────────────────────────────────────

create table public.goals (
  id             uuid primary key default gen_random_uuid(),
  household_id   uuid not null references public.households (id) on delete cascade,
  name           text not null check (char_length(btrim(name)) between 1 and 60),
  currency       text not null default 'CLP' check (currency in ('CLP', 'UF')),
  target_amount  numeric(14, 4) check (target_amount is null or (target_amount > 0 and target_amount <= 1000000000000)),
  target_date    date,
  monthly_amount bigint check (monthly_amount is null or monthly_amount > 0),
  account_id     uuid references public.accounts (id) on delete set null,
  created_by     uuid default auth.uid() references auth.users (id) on delete set null,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  deleted_at     timestamptz,
  check (currency <> 'CLP' or target_amount is null or target_amount = trunc(target_amount))
);
comment on table public.goals is
  'Metas de ahorro de un espacio. Lo que llevas = saldo de account_id (opcional) + goal_contributions.';
comment on column public.goals.monthly_amount is 'Cuánto se destina al mes, en CLP.';
create index goals_household_idx on public.goals (household_id) where deleted_at is null;
create index goals_account_idx on public.goals (account_id);
create index goals_created_by_idx on public.goals (created_by);

create table public.goal_contributions (
  id         uuid primary key default gen_random_uuid(),
  goal_id    uuid not null references public.goals (id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  account_id uuid references public.accounts (id) on delete set null,
  amount     bigint not null check (amount <> 0),
  date       date not null,
  notes      text check (notes is null or char_length(notes) <= 200),
  created_at timestamptz not null default now(),
  deleted_at timestamptz
);
comment on table public.goal_contributions is
  'Apartados (positivo) y usos (negativo) de una meta, en CLP. account_id: cuenta propia donde queda el dinero.';
create index goal_contributions_goal_idx on public.goal_contributions (goal_id, date) where deleted_at is null;
create index goal_contributions_user_idx on public.goal_contributions (user_id);
create index goal_contributions_account_idx on public.goal_contributions (account_id) where deleted_at is null;

create trigger goals_set_updated_at before update on public.goals
  for each row execute function public.set_updated_at();

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Reglas en la DB
-- ─────────────────────────────────────────────────────────────────────────────

-- La cuenta ligada es del mismo espacio que la meta.
create function public.goals_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.household_id := old.household_id;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.name := btrim(new.name);
  if new.account_id is not null and not exists (
    select 1 from public.accounts a
    where a.id = new.account_id and a.household_id = new.household_id and a.deleted_at is null
  ) then
    raise exception 'La cuenta de la meta debe ser del mismo espacio' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger goals_before_write before insert or update on public.goals
  for each row execute function public.goals_before_write();

-- Quien aparta es miembro del espacio de la meta; la cuenta, si se indica, es una que ve (suya o
-- del mismo espacio). Sin fechas futuras.
create function public.goal_contributions_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_space uuid;
begin
  if tg_op = 'UPDATE' then
    new.goal_id := old.goal_id;
    new.user_id := old.user_id;
    new.created_at := old.created_at;
  end if;
  select g.household_id into v_space from public.goals g where g.id = new.goal_id and g.deleted_at is null;
  if v_space is null or not exists (
    select 1 from public.household_members m
    where m.household_id = v_space and m.user_id = new.user_id and m.left_at is null
  ) then
    raise exception 'La meta no existe' using errcode = '42501';
  end if;
  if new.account_id is not null and not exists (
    select 1 from public.accounts a
    join public.household_members m on m.household_id = a.household_id
    where a.id = new.account_id and a.deleted_at is null and m.user_id = new.user_id and m.left_at is null
  ) then
    raise exception 'Esa cuenta no es tuya' using errcode = '22023';
  end if;
  if new.date > public.today_cl() and new.deleted_at is null then
    raise exception 'La fecha no puede ser futura' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger goal_contributions_before_write before insert or update on public.goal_contributions
  for each row execute function public.goal_contributions_before_write();

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Permisos y RLS
-- ─────────────────────────────────────────────────────────────────────────────

revoke all on public.goals, public.goal_contributions from anon, authenticated;
grant select on public.goals to authenticated;
grant insert (household_id, name, currency, target_amount, target_date, monthly_amount, account_id)
  on public.goals to authenticated;
grant update (name, currency, target_amount, target_date, monthly_amount, account_id, deleted_at)
  on public.goals to authenticated;
grant select on public.goal_contributions to authenticated;
grant insert (goal_id, account_id, amount, date, notes) on public.goal_contributions to authenticated;
grant update (deleted_at) on public.goal_contributions to authenticated;

alter table public.goals enable row level security;
alter table public.goal_contributions enable row level security;

create policy goals_select on public.goals
  for select to authenticated using (public.is_household_member(household_id));
create policy goals_insert on public.goals
  for insert to authenticated with check (public.is_household_member(household_id));
create policy goals_update on public.goals
  for update to authenticated
  using (public.is_household_member(household_id))
  with check (public.is_household_member(household_id));

create policy goal_contributions_select on public.goal_contributions
  for select to authenticated using (exists (select 1 from public.goals g where g.id = goal_id));
create policy goal_contributions_insert on public.goal_contributions
  for insert to authenticated
  with check (user_id = (select auth.uid()) and exists (select 1 from public.goals g where g.id = goal_id));
-- Cada uno borra solo sus apartados.
create policy goal_contributions_update on public.goal_contributions
  for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Cálculos
-- ─────────────────────────────────────────────────────────────────────────────

-- Lo que lleva la meta (CLP) al cierre de p_at: saldo de su cuenta + apartados netos.
create function public.goal_saved(p_goal_id uuid, p_at date)
returns bigint
language sql
stable
set search_path = ''
as $$
  select (
    coalesce((
      select sum(t.amount) from public.goals g
      join public.transactions t on t.account_id = g.account_id
      where g.id = p_goal_id and t.deleted_at is null and t.date <= p_at
    ), 0)
    + coalesce((
      select sum(c.amount) from public.goal_contributions c
      where c.goal_id = p_goal_id and c.deleted_at is null and c.date <= p_at
    ), 0)
  )::bigint;
$$;

-- Meses calendario desde el actual hasta el de la fecha (marzo visto en octubre = 5).
create function public.months_until(p_date date)
returns int
language sql
stable
set search_path = ''
as $$
  select greatest(
    (extract(year from p_date)::int * 12 + extract(month from p_date)::int)
    - (extract(year from public.today_cl())::int * 12 + extract(month from public.today_cl())::int),
    0
  );
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. API
-- ─────────────────────────────────────────────────────────────────────────────

-- Metas del espacio con su avance y proyección (todo en CLP; una meta en UF se convierte con la UF
-- de hoy). pace_monthly: promedio real de los últimos 3 meses cerrados, si hay esa historia.
create function api.goals(p_space_id uuid)
returns table (
  id uuid, name text, currency text, target_amount numeric, target_date date, monthly_amount bigint,
  account_id uuid, account_name text,
  saved bigint, my_saved bigint, target_clp bigint, progress numeric,
  months_left int, needed_monthly bigint, months_to_goal int,
  pace_monthly bigint, months_at_pace int, projected_at_date bigint,
  created_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  with base as (
    select
      g.*,
      a.name as acc_name,
      public.goal_saved(g.id, public.today_cl()) as saved_now,
      public.goal_saved(g.id, public.month_start(public.current_month()) - 1) as saved_last,
      public.goal_saved(g.id, (public.month_start(public.current_month()) - interval '3 months')::date - 1) as saved_4,
      least(
        (select min(c.date) from public.goal_contributions c where c.goal_id = g.id and c.deleted_at is null),
        (select min(t.date) from public.transactions t where t.account_id = g.account_id and t.deleted_at is null)
      ) as first_date,
      case
        when g.target_amount is null then null
        when g.currency = 'UF' then round(g.target_amount * public.rate_on('UF', public.today_cl()))::bigint
        else g.target_amount::bigint
      end as target,
      case when g.target_date is null then null else public.months_until(g.target_date) end as left_months
    from public.goals g
    left join public.accounts a on a.id = g.account_id and a.deleted_at is null
    where g.household_id = p_space_id and g.deleted_at is null
  ),
  calc as (
    select
      b.*,
      greatest(coalesce(b.target, 0) - b.saved_now, 0) as remaining,
      case
        when b.first_date <= (public.month_start(public.current_month()) - interval '3 months')::date
          then round((b.saved_last - b.saved_4) / 3.0)::bigint
      end as pace
    from base b
  )
  select
    c.id, c.name, c.currency, c.target_amount, c.target_date, c.monthly_amount,
    c.account_id, c.acc_name,
    c.saved_now,
    coalesce((
      select sum(x.amount) from public.goal_contributions x
      where x.goal_id = c.id and x.deleted_at is null and x.user_id = (select auth.uid())
    ), 0)::bigint,
    c.target,
    case when c.target > 0 then round(least(c.saved_now::numeric / c.target, 1), 4) end,
    c.left_months,
    case
      when c.target is null or c.left_months is null or c.remaining = 0 then null
      else ceil(c.remaining::numeric / greatest(c.left_months, 1))::bigint
    end,
    case
      when c.target is null then null
      when c.remaining = 0 then 0
      when c.monthly_amount is null then null
      else ceil(c.remaining::numeric / c.monthly_amount)::int
    end,
    c.pace,
    case
      when c.target is null then null
      when c.remaining = 0 then 0
      when c.pace is null or c.pace <= 0 then null
      else ceil(c.remaining::numeric / c.pace)::int
    end,
    case
      when c.left_months is null then null
      else c.saved_now + coalesce(c.monthly_amount, greatest(c.pace, 0), 0) * c.left_months
    end,
    c.created_at
  from calc c
  order by c.created_at, c.id;
$$;

create function api.create_goal(
  p_space_id uuid,
  p_name text,
  p_currency text default 'CLP',
  p_target_amount numeric default null,
  p_target_date date default null,
  p_monthly_amount bigint default null,
  p_account_id uuid default null
)
returns uuid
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
  if p_currency is null or p_currency not in ('CLP', 'UF') then
    raise exception 'Moneda inválida (CLP o UF)' using errcode = '22023';
  end if;
  if p_target_date is not null and p_target_date < public.today_cl() then
    raise exception 'La fecha de la meta no puede ser pasada' using errcode = '22023';
  end if;
  insert into public.goals (household_id, name, currency, target_amount, target_date, monthly_amount, account_id)
  values (p_space_id, p_name, p_currency, p_target_amount, p_target_date, p_monthly_amount, p_account_id)
  returning id into v_id;
  return v_id;
end;
$$;

create function api.update_goal(
  p_goal_id uuid,
  p_name text,
  p_currency text default 'CLP',
  p_target_amount numeric default null,
  p_target_date date default null,
  p_monthly_amount bigint default null,
  p_account_id uuid default null
)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  if p_currency is null or p_currency not in ('CLP', 'UF') then
    raise exception 'Moneda inválida (CLP o UF)' using errcode = '22023';
  end if;
  update public.goals g set
    name = p_name, currency = p_currency, target_amount = p_target_amount,
    target_date = p_target_date, monthly_amount = p_monthly_amount, account_id = p_account_id
  where g.id = p_goal_id and g.deleted_at is null;
  if not found then
    raise exception 'La meta no existe' using errcode = '42501';
  end if;
end;
$$;

create function api.delete_goal(p_goal_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.goals g set deleted_at = now() where g.id = p_goal_id and g.deleted_at is null;
  if not found then
    raise exception 'La meta no existe' using errcode = '42501';
  end if;
end;
$$;

-- Apartar (p_amount > 0) o usar (p_amount < 0). No se puede usar más de lo apartado en la meta.
create function api.add_goal_contribution(
  p_goal_id uuid,
  p_amount bigint,
  p_date date default null,
  p_account_id uuid default null,
  p_notes text default null
)
returns uuid
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_id uuid;
  v_total bigint;
begin
  if p_amount is null or p_amount = 0 then
    raise exception 'El monto no puede ser cero' using errcode = '22023';
  end if;
  if not exists (select 1 from public.goals g where g.id = p_goal_id and g.deleted_at is null) then
    raise exception 'La meta no existe' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('api.add_goal_contribution:' || p_goal_id::text, 0));
  select coalesce(sum(c.amount), 0) into v_total
  from public.goal_contributions c where c.goal_id = p_goal_id and c.deleted_at is null;
  if v_total + p_amount < 0 then
    raise exception 'No puedes usar más de lo apartado en la meta' using errcode = '22023';
  end if;
  insert into public.goal_contributions (goal_id, account_id, amount, date, notes)
  values (p_goal_id, p_account_id, p_amount, coalesce(p_date, public.today_cl()), nullif(btrim(p_notes), ''))
  returning id into v_id;
  return v_id;
end;
$$;

create function api.delete_goal_contribution(p_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.goal_contributions c set deleted_at = now()
  where c.id = p_id and c.deleted_at is null and c.user_id = (select auth.uid());
  if not found then
    raise exception 'Solo puedes eliminar tus propios apartados' using errcode = '42501';
  end if;
end;
$$;

-- Apartados y usos de la meta. La cuenta solo se muestra en los propios.
create function api.goal_contributions(p_goal_id uuid)
returns table (
  id uuid, date date, amount bigint, user_id uuid, user_name text, account_name text,
  notes text, is_mine boolean
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    c.id, c.date, c.amount, c.user_id, p.display_name,
    case when c.user_id = (select auth.uid()) then a.name end,
    c.notes, c.user_id = (select auth.uid())
  from public.goal_contributions c
  left join public.profiles p on p.id = c.user_id
  left join public.accounts a on a.id = c.account_id
  where c.goal_id = p_goal_id and c.deleted_at is null
  order by c.date desc, c.created_at desc;
$$;

-- Cuánto lleva cada miembro en la meta (lo apartado). Lo de la cuenta ligada va aparte.
create function api.goal_members(p_goal_id uuid)
returns table (user_id uuid, display_name text, saved bigint)
language sql
stable
security invoker
set search_path = ''
as $$
  select c.user_id, p.display_name, sum(c.amount)::bigint
  from public.goal_contributions c
  left join public.profiles p on p.id = c.user_id
  where c.goal_id = p_goal_id and c.deleted_at is null
  group by c.user_id, p.display_name
  order by sum(c.amount) desc;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. Cuentas: cuánto de su saldo está apartado (mis apartados en esa cuenta)
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.create_account(uuid, text, text, text, bigint, date);
drop function api.accounts(uuid);

create function api.accounts(p_space_id uuid)
returns table (
  id uuid, name text, type text, institution_id text, institution_name text, on_budget boolean,
  closed_at timestamptz, sort_order int, balance bigint, opening_balance bigint, opening_date date,
  created_at timestamptz, is_unassigned boolean, reserved bigint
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
    ), 0)::bigint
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
  created_at timestamptz, is_unassigned boolean, reserved bigint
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
grant execute on function public.unassigned_account(uuid) to authenticated;
grant execute on function public.goal_saved(uuid, date) to authenticated;
grant execute on function public.months_until(date) to authenticated;

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
