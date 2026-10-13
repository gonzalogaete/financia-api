-- Capa 2 — Cuentas, sobres, primer ingreso y saldo inicial (D-035).
-- Solo tablas del modelo canónico (D-032): accounts, envelope_groups, envelopes, envelope_plans,
-- envelope_months, transactions (por ahora solo el saldo inicial) y user_salaries; más exchange_rates
-- (D-007), que llena la Edge Function fx-sync con la CMF.
-- Reglas: todo vive en un espacio (Personal u Hogar) y no se mezcla; los sobres son solo de gasto;
-- montos en CLP (bigint); un sobre puede planificarse en CLP o UF y se convierte con la UF del día 1
-- del mes; el período es el mes calendario (AAAA-MM, hora de Chile).

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Utilidades
-- ─────────────────────────────────────────────────────────────────────────────

create function public.current_month()
returns text
language sql
stable
set search_path = ''
as $$
  select to_char((now() at time zone 'America/Santiago')::date, 'YYYY-MM');
$$;

create function public.today_cl()
returns date
language sql
stable
set search_path = ''
as $$
  select (now() at time zone 'America/Santiago')::date;
$$;

-- Primer día del mes 'AAAA-MM'; 22023 si el formato es inválido.
create function public.month_start(p_month text)
returns date
language plpgsql
immutable
set search_path = ''
as $$
begin
  if p_month is null or p_month !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' then
    raise exception 'Mes inválido (formato AAAA-MM)' using errcode = '22023';
  end if;
  return to_date(p_month || '-01', 'YYYY-MM-DD');
end;
$$;

-- Catálogo de instituciones de Chile (fuente: CMF, consultado el 2026-10-09). Es una lista fija en
-- código, sin tabla: cambia muy poco y no es un dato del usuario.
create function public.institutions_catalog()
returns table (id text, name text, kind text, sort int)
language sql
immutable
set search_path = ''
as $$
  values
    -- Bancos (código CMF entre paréntesis)
    ('bancoestado',             'BancoEstado',             'bank', 1),   -- 012
    ('banco-de-chile',          'Banco de Chile',          'bank', 2),   -- 001
    ('santander',               'Santander',               'bank', 3),   -- 037
    ('bci',                     'Bci',                     'bank', 4),   -- 016
    ('scotiabank',              'Scotiabank',              'bank', 5),   -- 014
    ('itau',                    'Itaú',                    'bank', 6),   -- 039
    ('bice',                    'Banco BICE',              'bank', 7),   -- 028 (sucesor de Security)
    ('banco-falabella',         'Banco Falabella',         'bank', 8),   -- 051
    ('banco-ripley',            'Banco Ripley',            'bank', 9),   -- 053
    ('banco-consorcio',         'Banco Consorcio',         'bank', 10),  -- 055
    ('banco-internacional',     'Banco Internacional',     'bank', 11),  -- 009
    ('tanner',                  'Tanner Banco Digital',    'bank', 12),  -- 062
    ('btg-pactual',             'BTG Pactual',             'bank', 13),  -- 059
    ('hsbc',                    'HSBC',                    'bank', 14),  -- 031
    ('jp-morgan',               'JP Morgan',               'bank', 15),  -- 041
    ('china-construction-bank', 'China Construction Bank', 'bank', 16),  -- 060
    ('bank-of-china',           'Bank of China',           'bank', 17),  -- 061
    -- Cooperativas de ahorro y crédito fiscalizadas por la CMF
    ('coopeuch',   'Coopeuch',   'cooperative', 1),
    ('ahorrocoop', 'Ahorrocoop', 'cooperative', 2),
    ('oriencoop',  'Oriencoop',  'cooperative', 3),
    ('capual',     'Capual',     'cooperative', 4),
    ('detacoop',   'Detacoop',   'cooperative', 5),
    ('coocretal',  'Coocretal',  'cooperative', 6),
    ('coonfia',    'Coonfia',    'cooperative', 7),
    -- Prepago y billeteras (registro CMF de emisores no bancarios; MACH es de Bci)
    ('mach',         'MACH',               'prepaid', 1),
    ('tenpo',        'Tenpo',              'prepaid', 2),
    ('mercado-pago', 'Mercado Pago',       'prepaid', 3),
    ('copec-pay',    'Copec Pay',          'prepaid', 4),
    ('tapp',         'Tapp',               'prepaid', 5),
    ('prex',         'Prex',               'prepaid', 6),
    ('global66',     'Global66',           'prepaid', 7),
    ('fintual',      'Fintual',            'prepaid', 8),
    ('los-heroes',   'Prepago Los Héroes', 'prepaid', 9),
    ('tricot',       'Tricot',             'prepaid', 10),
    ('la-polar',     'La Polar',           'prepaid', 11),
    ('metro',        'Metro',              'prepaid', 12),
    ('fintoc',       'Fintoc',             'prepaid', 13),
    ('haulmer',      'Haulmer',            'prepaid', 14),
    ('pomelo',       'Pomelo',             'prepaid', 15),
    ('sumup',        'SumUp',              'prepaid', 16)
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Tablas
-- ─────────────────────────────────────────────────────────────────────────────

create table public.exchange_rates (
  date       date not null,
  currency   text not null check (currency in ('UF', 'USD')),
  value_clp  numeric(14, 4) not null check (value_clp > 0),
  source     text not null check (source in ('cmf', 'mindicador')),
  fetched_at timestamptz not null default now(),
  primary key (currency, date)
);
comment on table public.exchange_rates is
  'CLP por UF y por USD, por día (D-007). La escribe solo la Edge Function fx-sync; la app solo lee.';

create table public.accounts (
  id             uuid primary key default gen_random_uuid(),
  household_id   uuid not null references public.households (id) on delete cascade,
  name           text not null check (char_length(btrim(name)) between 1 and 60),
  type           text not null check (type in ('debit', 'credit', 'tracking')),
  institution_id text,
  currency       char(3) not null default 'CLP' check (currency = 'CLP'),
  on_budget      boolean not null generated always as (type <> 'tracking') stored,
  closed_at      timestamptz,
  sort_order     int not null default 0,
  created_by     uuid default auth.uid() references auth.users (id) on delete set null,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  deleted_at     timestamptz
);
comment on table public.accounts is
  'Cuentas de un espacio. El saldo no se guarda: es la suma de sus transactions. tracking = solo seguimiento.';
create unique index accounts_name_key
  on public.accounts (household_id, lower(btrim(name))) where deleted_at is null;
create index accounts_created_by_idx on public.accounts (created_by);

create table public.envelope_groups (
  id           uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households (id) on delete cascade,
  name         text not null check (char_length(btrim(name)) between 1 and 40),
  sort_order   int not null default 0,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  deleted_at   timestamptz
);
create unique index envelope_groups_name_key
  on public.envelope_groups (household_id, lower(btrim(name))) where deleted_at is null;

create table public.envelopes (
  id           uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households (id) on delete cascade,
  group_id     uuid not null references public.envelope_groups (id) on delete cascade,
  name         text not null check (char_length(btrim(name)) between 1 and 40),
  is_mandatory boolean not null default false,
  hidden       boolean not null default false,
  sort_order   int not null default 0,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  deleted_at   timestamptz
);
comment on table public.envelopes is
  'Sobres de gasto (no hay sobres de ingreso). is_mandatory: gasto fijo del Hogar, base de lo que el Hogar exige (capa 4).';
create unique index envelopes_name_key
  on public.envelopes (household_id, lower(btrim(name))) where deleted_at is null;
create index envelopes_group_idx on public.envelopes (group_id);

-- Monto mensual del sobre por versión: vale desde effective_from hasta la versión siguiente (0 = deja de aplicar).
create table public.envelope_plans (
  envelope_id    uuid not null references public.envelopes (id) on delete cascade,
  effective_from char(7) not null check (effective_from ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  amount         numeric(14, 4) not null check (amount >= 0 and amount <= 1000000000000),
  currency       text not null default 'CLP' check (currency in ('CLP', 'UF')),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  primary key (envelope_id, effective_from),
  check (currency <> 'CLP' or amount = trunc(amount))
);

-- Asignado de un mes cuando difiere del plan (en CLP). Sin fila, rige el plan.
create table public.envelope_months (
  envelope_id uuid not null references public.envelopes (id) on delete cascade,
  month       char(7) not null check (month ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  budgeted    bigint not null check (budgeted >= 0),
  carryover   boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  primary key (envelope_id, month)
);

-- Única fuente de hechos (D-032). En la capa 2 solo se crea el saldo inicial (kind = 'opening').
create table public.transactions (
  id          uuid primary key default gen_random_uuid(),
  account_id  uuid not null references public.accounts (id) on delete cascade,
  envelope_id uuid references public.envelopes (id) on delete set null,
  kind        text not null check (kind in ('opening', 'income', 'expense', 'transfer')),
  amount      bigint not null,
  date        date not null,
  notes       text check (notes is null or char_length(notes) <= 200),
  created_by  uuid default auth.uid() references auth.users (id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  deleted_at  timestamptz,
  check (kind <> 'opening' or envelope_id is null)
);
comment on column public.transactions.amount is 'CLP. Negativo = sale de la cuenta, positivo = entra.';
create unique index transactions_one_opening_key
  on public.transactions (account_id) where kind = 'opening' and deleted_at is null;
create index transactions_account_date_idx on public.transactions (account_id, date desc) where deleted_at is null;
create index transactions_envelope_date_idx on public.transactions (envelope_id, date) where deleted_at is null;
create index transactions_created_by_idx on public.transactions (created_by);

-- Sueldo líquido mensual por versión, privado de su dueño. pay_day: día en que se espera.
create table public.user_salaries (
  user_id        uuid not null default auth.uid() references auth.users (id) on delete cascade,
  effective_from char(7) not null check (effective_from ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  amount         bigint not null check (amount > 0),
  pay_day        smallint not null check (pay_day between 1 and 31),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  primary key (user_id, effective_from)
);
comment on table public.user_salaries is 'Sueldo declarado. Solo lo ve su dueño; ninguna vista del Hogar lo expone.';

create trigger accounts_set_updated_at before update on public.accounts
  for each row execute function public.set_updated_at();
create trigger envelope_groups_set_updated_at before update on public.envelope_groups
  for each row execute function public.set_updated_at();
create trigger envelopes_set_updated_at before update on public.envelopes
  for each row execute function public.set_updated_at();
create trigger envelope_plans_set_updated_at before update on public.envelope_plans
  for each row execute function public.set_updated_at();
create trigger envelope_months_set_updated_at before update on public.envelope_months
  for each row execute function public.set_updated_at();
create trigger transactions_set_updated_at before update on public.transactions
  for each row execute function public.set_updated_at();
create trigger user_salaries_set_updated_at before update on public.user_salaries
  for each row execute function public.set_updated_at();

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Conversión a CLP
-- ─────────────────────────────────────────────────────────────────────────────

-- Valor en CLP de la moneda en la fecha: el último publicado hasta ese día; si no hay, el primero posterior.
create function public.rate_on(p_currency text, p_date date)
returns numeric
language sql
stable
set search_path = ''
as $$
  select coalesce(
    (select r.value_clp from public.exchange_rates r
     where r.currency = p_currency and r.date <= p_date order by r.date desc limit 1),
    (select r.value_clp from public.exchange_rates r
     where r.currency = p_currency and r.date > p_date order by r.date limit 1)
  );
$$;

-- Monto de un plan en CLP para el mes (UF del día 1). NULL si es UF y aún no hay valores.
create function public.to_clp(p_amount numeric, p_currency text, p_month text)
returns bigint
language sql
stable
set search_path = ''
as $$
  select case p_currency
    when 'CLP' then round(p_amount)::bigint
    when 'UF' then round(p_amount * public.rate_on('UF', public.month_start(p_month)))::bigint
  end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Reglas de negocio en la DB (mismo espacio, nombres, inmutables)
-- ─────────────────────────────────────────────────────────────────────────────

create function public.accounts_before_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.household_id := old.household_id;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.name := btrim(new.name);
  if new.institution_id is not null
     and not exists (select 1 from public.institutions_catalog() c where c.id = new.institution_id) then
    raise exception 'Institución desconocida' using errcode = '22023';
  end if;
  if new.deleted_at is null and exists (
    select 1 from public.accounts a
    where a.household_id = new.household_id and a.id <> new.id and a.deleted_at is null
      and lower(a.name) = lower(new.name)
  ) then
    raise exception 'Ya existe una cuenta llamada "%" en este espacio', new.name using errcode = '23505';
  end if;
  return new;
end;
$$;
create trigger accounts_before_write before insert or update on public.accounts
  for each row execute function public.accounts_before_write();

create function public.envelope_groups_before_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.household_id := old.household_id;
    new.created_at := old.created_at;
  end if;
  new.name := btrim(new.name);
  if new.deleted_at is null and exists (
    select 1 from public.envelope_groups g
    where g.household_id = new.household_id and g.id <> new.id and g.deleted_at is null
      and lower(g.name) = lower(new.name)
  ) then
    raise exception 'Ya existe un grupo llamado "%"', new.name using errcode = '23505';
  end if;
  return new;
end;
$$;
create trigger envelope_groups_before_write before insert or update on public.envelope_groups
  for each row execute function public.envelope_groups_before_write();

-- Definer: lee el tipo de espacio y el grupo sin depender de la RLS del llamador.
create function public.envelopes_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.household_id := old.household_id;
    new.created_at := old.created_at;
  end if;
  new.name := btrim(new.name);
  if not exists (
    select 1 from public.envelope_groups g
    where g.id = new.group_id and g.household_id = new.household_id and g.deleted_at is null
  ) then
    raise exception 'El grupo no existe en este espacio' using errcode = '22023';
  end if;
  if new.is_mandatory and not exists (
    select 1 from public.households h where h.id = new.household_id and h.kind = 'shared'
  ) then
    raise exception 'Solo los sobres del Hogar pueden ser gastos fijos del Hogar' using errcode = '22023';
  end if;
  if new.deleted_at is null and exists (
    select 1 from public.envelopes e
    where e.household_id = new.household_id and e.id <> new.id and e.deleted_at is null
      and lower(e.name) = lower(new.name)
  ) then
    raise exception 'Ya existe un sobre llamado "%"', new.name using errcode = '23505';
  end if;
  return new;
end;
$$;
create trigger envelopes_before_write before insert or update on public.envelopes
  for each row execute function public.envelopes_before_write();

-- Cuenta y sobre del mismo espacio; cuenta y tipo inmutables.
create function public.transactions_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.account_id := old.account_id;
    new.kind := old.kind;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  if new.envelope_id is not null and not exists (
    select 1
    from public.accounts a
    join public.envelopes e on e.household_id = a.household_id
    where a.id = new.account_id and e.id = new.envelope_id
  ) then
    raise exception 'La cuenta y el sobre deben ser del mismo espacio' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger transactions_before_write before insert or update on public.transactions
  for each row execute function public.transactions_before_write();

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. Permisos y RLS
-- ─────────────────────────────────────────────────────────────────────────────

revoke all on public.exchange_rates, public.accounts, public.envelope_groups, public.envelopes,
  public.envelope_plans, public.envelope_months, public.transactions, public.user_salaries
  from anon, authenticated;

grant select on public.exchange_rates to authenticated;
grant select on public.accounts to authenticated;
grant insert (household_id, name, type, institution_id, sort_order) on public.accounts to authenticated;
grant update (name, type, institution_id, closed_at, sort_order, deleted_at) on public.accounts to authenticated;
grant select on public.envelope_groups to authenticated;
grant insert (household_id, name, sort_order) on public.envelope_groups to authenticated;
grant update (name, sort_order, deleted_at) on public.envelope_groups to authenticated;
grant select on public.envelopes to authenticated;
grant insert (household_id, group_id, name, is_mandatory, sort_order) on public.envelopes to authenticated;
grant update (group_id, name, is_mandatory, hidden, sort_order, deleted_at) on public.envelopes to authenticated;
grant select, delete on public.envelope_plans to authenticated;
grant insert (envelope_id, effective_from, amount, currency) on public.envelope_plans to authenticated;
grant update (amount, currency) on public.envelope_plans to authenticated;
grant select, delete on public.envelope_months to authenticated;
grant insert (envelope_id, month, budgeted, carryover) on public.envelope_months to authenticated;
grant update (budgeted, carryover) on public.envelope_months to authenticated;
grant select on public.transactions to authenticated;
grant insert (account_id, envelope_id, kind, amount, date, notes) on public.transactions to authenticated;
grant update (envelope_id, amount, date, notes, deleted_at) on public.transactions to authenticated;
grant select, delete on public.user_salaries to authenticated;
grant insert (effective_from, amount, pay_day) on public.user_salaries to authenticated;
grant update (amount, pay_day) on public.user_salaries to authenticated;

alter table public.exchange_rates enable row level security;
alter table public.accounts enable row level security;
alter table public.envelope_groups enable row level security;
alter table public.envelopes enable row level security;
alter table public.envelope_plans enable row level security;
alter table public.envelope_months enable row level security;
alter table public.transactions enable row level security;
alter table public.user_salaries enable row level security;

-- Las políticas de lectura no filtran deleted_at (el borrado lógico es un UPDATE); lo filtra la API.
create policy exchange_rates_select on public.exchange_rates
  for select to authenticated using (true);

create policy accounts_select on public.accounts
  for select to authenticated using (public.is_household_member(household_id));
create policy accounts_insert on public.accounts
  for insert to authenticated with check (public.is_household_member(household_id));
create policy accounts_update on public.accounts
  for update to authenticated
  using (public.is_household_member(household_id))
  with check (public.is_household_member(household_id));

create policy envelope_groups_select on public.envelope_groups
  for select to authenticated using (public.is_household_member(household_id));
create policy envelope_groups_insert on public.envelope_groups
  for insert to authenticated with check (public.is_household_member(household_id));
create policy envelope_groups_update on public.envelope_groups
  for update to authenticated
  using (public.is_household_member(household_id))
  with check (public.is_household_member(household_id));

create policy envelopes_select on public.envelopes
  for select to authenticated using (public.is_household_member(household_id));
create policy envelopes_insert on public.envelopes
  for insert to authenticated with check (public.is_household_member(household_id));
create policy envelopes_update on public.envelopes
  for update to authenticated
  using (public.is_household_member(household_id))
  with check (public.is_household_member(household_id));

create policy envelope_plans_all on public.envelope_plans
  for all to authenticated
  using (exists (select 1 from public.envelopes e where e.id = envelope_id))
  with check (exists (select 1 from public.envelopes e where e.id = envelope_id));

create policy envelope_months_all on public.envelope_months
  for all to authenticated
  using (exists (select 1 from public.envelopes e where e.id = envelope_id))
  with check (exists (select 1 from public.envelopes e where e.id = envelope_id));

create policy transactions_select on public.transactions
  for select to authenticated using (exists (select 1 from public.accounts a where a.id = account_id));
create policy transactions_insert on public.transactions
  for insert to authenticated
  with check (created_by = (select auth.uid()) and exists (select 1 from public.accounts a where a.id = account_id));
create policy transactions_update on public.transactions
  for update to authenticated
  using (exists (select 1 from public.accounts a where a.id = account_id))
  with check (exists (select 1 from public.accounts a where a.id = account_id));

create policy user_salaries_all on public.user_salaries
  for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. API: catálogo, cuentas y saldo inicial
-- ─────────────────────────────────────────────────────────────────────────────

create function api.institutions()
returns table (id text, name text, kind text)
language sql
stable
security invoker
set search_path = ''
as $$
  select c.id, c.name, c.kind
  from public.institutions_catalog() c
  order by case c.kind when 'bank' then 1 when 'cooperative' then 2 else 3 end, c.sort;
$$;

-- Cuentas del espacio con su saldo (suma de transactions) y su saldo inicial. Abiertas primero.
create function api.accounts(p_space_id uuid)
returns table (
  id uuid, name text, type text, institution_id text, institution_name text, on_budget boolean,
  closed_at timestamptz, sort_order int, balance bigint, opening_balance bigint, opening_date date,
  created_at timestamptz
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
    o.amount, o.date, a.created_at
  from public.accounts a
  left join public.institutions_catalog() c on c.id = a.institution_id
  left join public.transactions o on o.account_id = a.id and o.kind = 'opening' and o.deleted_at is null
  where a.household_id = p_space_id and a.deleted_at is null
  order by (a.closed_at is null) desc, a.sort_order, a.created_at, a.id;
$$;

-- Crea, actualiza o quita (monto 0) el saldo inicial de la cuenta. Interna a la API.
create function api.set_opening_balance(p_account_id uuid, p_amount bigint, p_date date default null)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_date date := coalesce(p_date, public.today_cl());
begin
  if not exists (select 1 from public.accounts a where a.id = p_account_id and a.deleted_at is null) then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
  if p_amount is null then
    raise exception 'Indica el saldo inicial' using errcode = '22023';
  end if;
  if v_date > public.today_cl() then
    raise exception 'La fecha del saldo inicial no puede ser futura' using errcode = '22023';
  end if;

  if p_amount = 0 then
    update public.transactions t set deleted_at = now()
    where t.account_id = p_account_id and t.kind = 'opening' and t.deleted_at is null;
    return;
  end if;

  -- Sin fecha nueva, el saldo inicial conserva la suya.
  update public.transactions t set amount = p_amount, date = coalesce(p_date, t.date)
  where t.account_id = p_account_id and t.kind = 'opening' and t.deleted_at is null;
  if not found then
    insert into public.transactions (account_id, kind, amount, date, notes)
    values (p_account_id, 'opening', p_amount, v_date, 'Saldo inicial');
  end if;
end;
$$;

-- p_opening_balance: lo que hay hoy en la cuenta (en crédito, la deuda va en negativo).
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
  created_at timestamptz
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
    coalesce((select max(a.sort_order) + 1 from public.accounts a where a.household_id = p_space_id), 0)
  )
  returning accounts.id into v_id;

  if coalesce(p_opening_balance, 0) <> 0 then
    perform api.set_opening_balance(v_id, p_opening_balance, p_opening_date);
  end if;

  return query select * from api.accounts(p_space_id) x where x.id = v_id;
end;
$$;

create function api.update_account(p_account_id uuid, p_name text, p_type text, p_institution_id text default null)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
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

-- Archivar (p_closed = true) o reabrir. La cuenta archivada conserva su historial.
create function api.close_account(p_account_id uuid, p_closed boolean)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.accounts a
  set closed_at = case when p_closed then coalesce(a.closed_at, now()) end
  where a.id = p_account_id and a.deleted_at is null;
  if not found then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
end;
$$;

-- Eliminar solo si no tiene movimientos aparte del saldo inicial; si los tiene, se archiva.
create function api.delete_account(p_account_id uuid)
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
-- 7. API: sobres y presupuesto del mes
-- ─────────────────────────────────────────────────────────────────────────────

create function api.envelope_groups(p_space_id uuid)
returns table (id uuid, name text, sort_order int, envelope_count int)
language sql
stable
security invoker
set search_path = ''
as $$
  select g.id, g.name, g.sort_order,
    (select count(*)::int from public.envelopes e where e.group_id = g.id and e.deleted_at is null)
  from public.envelope_groups g
  where g.household_id = p_space_id and g.deleted_at is null
  order by g.sort_order, g.created_at, g.id;
$$;

create function api.create_envelope_group(p_space_id uuid, p_name text)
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
  insert into public.envelope_groups (household_id, name, sort_order)
  values (
    p_space_id, p_name,
    coalesce((select max(g.sort_order) + 1 from public.envelope_groups g where g.household_id = p_space_id), 0)
  )
  returning id into v_id;
  return v_id;
end;
$$;

create function api.rename_envelope_group(p_group_id uuid, p_name text)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.envelope_groups g set name = p_name where g.id = p_group_id and g.deleted_at is null;
  if not found then
    raise exception 'El grupo no existe' using errcode = '42501';
  end if;
end;
$$;

create function api.delete_envelope_group(p_group_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  if not exists (select 1 from public.envelope_groups g where g.id = p_group_id and g.deleted_at is null) then
    raise exception 'El grupo no existe' using errcode = '42501';
  end if;
  if exists (select 1 from public.envelopes e where e.group_id = p_group_id and e.deleted_at is null) then
    raise exception 'El grupo tiene sobres: muévelos o elimínalos primero' using errcode = 'P0001';
  end if;
  update public.envelope_groups g set deleted_at = now() where g.id = p_group_id;
end;
$$;

-- Guarda una versión del monto mensual desde p_from_month (por defecto, el mes actual).
create function api.set_envelope_plan(
  p_envelope_id uuid,
  p_amount numeric,
  p_currency text default 'CLP',
  p_from_month text default null
)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_month text := coalesce(p_from_month, public.current_month());
begin
  perform public.month_start(v_month);
  if not exists (select 1 from public.envelopes e where e.id = p_envelope_id and e.deleted_at is null) then
    raise exception 'El sobre no existe' using errcode = '42501';
  end if;
  if p_currency is null or p_currency not in ('CLP', 'UF') then
    raise exception 'Moneda inválida (CLP o UF)' using errcode = '22023';
  end if;
  if p_amount is null or p_amount < 0 then
    raise exception 'El monto debe ser cero o positivo' using errcode = '22023';
  end if;
  if p_currency = 'CLP' and p_amount <> trunc(p_amount) then
    raise exception 'Un monto en pesos no lleva decimales' using errcode = '22023';
  end if;
  if p_currency = 'UF' and p_amount <> round(p_amount, 4) then
    raise exception 'Un monto en UF lleva hasta 4 decimales' using errcode = '22023';
  end if;

  insert into public.envelope_plans (envelope_id, effective_from, amount, currency)
  values (p_envelope_id, v_month, p_amount, p_currency)
  on conflict (envelope_id, effective_from)
  do update set amount = excluded.amount, currency = excluded.currency;
end;
$$;

create function api.create_envelope(
  p_group_id uuid,
  p_name text,
  p_amount numeric default null,
  p_currency text default 'CLP',
  p_is_mandatory boolean default false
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

  insert into public.envelopes (household_id, group_id, name, is_mandatory, sort_order)
  values (
    v_space, p_group_id, p_name, coalesce(p_is_mandatory, false),
    coalesce((select max(e.sort_order) + 1 from public.envelopes e where e.group_id = p_group_id), 0)
  )
  returning id into v_id;

  if coalesce(p_amount, 0) > 0 then
    perform api.set_envelope_plan(v_id, p_amount, p_currency, null);
  end if;
  return v_id;
end;
$$;

create function api.update_envelope(
  p_envelope_id uuid,
  p_name text,
  p_group_id uuid,
  p_is_mandatory boolean default false
)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.envelopes e
  set name = p_name, group_id = p_group_id, is_mandatory = coalesce(p_is_mandatory, false)
  where e.id = p_envelope_id and e.deleted_at is null;
  if not found then
    raise exception 'El sobre no existe' using errcode = '42501';
  end if;
end;
$$;

create function api.delete_envelope(p_envelope_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.envelopes e set deleted_at = now() where e.id = p_envelope_id and e.deleted_at is null;
  if not found then
    raise exception 'El sobre no existe' using errcode = '42501';
  end if;
end;
$$;

-- Asignado del mes distinto al plan (CLP). NULL vuelve a usar el plan.
create function api.set_month_budget(p_envelope_id uuid, p_month text, p_amount bigint)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  perform public.month_start(p_month);
  if not exists (select 1 from public.envelopes e where e.id = p_envelope_id and e.deleted_at is null) then
    raise exception 'El sobre no existe' using errcode = '42501';
  end if;
  if p_amount is null then
    delete from public.envelope_months m where m.envelope_id = p_envelope_id and m.month = p_month;
    return;
  end if;
  if p_amount < 0 then
    raise exception 'El monto debe ser cero o positivo' using errcode = '22023';
  end if;
  insert into public.envelope_months (envelope_id, month, budgeted)
  values (p_envelope_id, p_month, p_amount)
  on conflict (envelope_id, month) do update set budgeted = excluded.budgeted;
end;
$$;

-- Presupuesto del mes: por sobre, el plan vigente, lo asignado (en CLP), lo gastado y lo disponible.
create function api.budget(p_space_id uuid, p_month text default null)
returns table (
  envelope_id uuid, group_id uuid, name text, is_mandatory boolean, sort_order int,
  plan_amount numeric, plan_currency text, plan_from text,
  planned bigint, budgeted bigint, is_override boolean, spent bigint, available bigint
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
      e.id, e.group_id, e.name, e.is_mandatory, e.sort_order,
      p.amount as plan_amount, p.currency as plan_currency, p.effective_from::text as plan_from,
      public.to_clp(p.amount, p.currency, m.month) as planned,
      em.budgeted as override,
      coalesce((
        select -sum(t.amount) from public.transactions t
        where t.envelope_id = e.id and t.kind = 'expense' and t.deleted_at is null
          and t.date >= m.d0 and t.date < (m.d0 + interval '1 month')::date
      ), 0)::bigint as spent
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
    coalesce(b.override, b.planned, 0) - b.spent
  from base b
  order by b.sort_order, b.name, b.id;
$$;

-- Sobres sugeridos al empezar: uno para Personal y otro para el Hogar. Solo si el espacio no tiene grupos.
create function api.seed_default_envelopes(p_space_id uuid)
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
      ('personal', 1, 'Gastos del mes', 1, 'Supermercado', false),
      ('personal', 1, 'Gastos del mes', 2, 'Comida fuera y delivery', false),
      ('personal', 1, 'Gastos del mes', 3, 'Transporte', false),
      ('personal', 1, 'Gastos del mes', 4, 'Salud y farmacia', false),
      ('personal', 2, 'Personal', 1, 'Ropa y cuidado personal', false),
      ('personal', 2, 'Personal', 2, 'Entretención', false),
      ('personal', 2, 'Personal', 3, 'Suscripciones', false),
      ('personal', 2, 'Personal', 4, 'Regalos', false),
      ('shared', 1, 'Vivienda', 1, 'Arriendo o dividendo', true),
      ('shared', 1, 'Vivienda', 2, 'Gastos comunes', true),
      ('shared', 2, 'Servicios', 1, 'Luz', true),
      ('shared', 2, 'Servicios', 2, 'Agua', true),
      ('shared', 2, 'Servicios', 3, 'Gas', true),
      ('shared', 2, 'Servicios', 4, 'Internet y teléfono', true),
      ('shared', 3, 'Casa', 1, 'Supermercado', false),
      ('shared', 3, 'Casa', 2, 'Aseo y mantención', false)
    ) as d(kind, group_sort, group_name, sort, name, mandatory)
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
    insert into public.envelopes (household_id, group_id, name, is_mandatory, sort_order)
    values (p_space_id, v_group, r.name, r.mandatory, r.sort);
  end loop;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 8. API: sueldo (privado) y resumen del Home
-- ─────────────────────────────────────────────────────────────────────────────

-- Sueldo vigente este mes (o el próximo a regir, si todos son futuros).
create function api.my_salary()
returns table (amount bigint, pay_day int, effective_from text)
language sql
stable
security invoker
set search_path = ''
as $$
  select s.amount, s.pay_day::int, s.effective_from::text
  from public.user_salaries s
  where s.user_id = (select auth.uid())
  order by (s.effective_from <= public.current_month()) desc,
    case when s.effective_from <= public.current_month() then s.effective_from end desc,
    s.effective_from
  limit 1;
$$;

create function api.set_salary(p_amount bigint, p_pay_day int, p_from_month text default null)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_month text := coalesce(p_from_month, public.current_month());
begin
  perform public.month_start(v_month);
  if p_amount is null or p_amount <= 0 then
    raise exception 'El sueldo debe ser mayor que cero' using errcode = '22023';
  end if;
  if p_pay_day is null or p_pay_day not between 1 and 31 then
    raise exception 'El día de pago debe estar entre 1 y 31' using errcode = '22023';
  end if;
  insert into public.user_salaries (effective_from, amount, pay_day)
  values (v_month, p_amount, p_pay_day)
  on conflict (user_id, effective_from) do update set amount = excluded.amount, pay_day = excluded.pay_day;
end;
$$;

-- Resumen del espacio para el Home. El sueldo y su aviso solo aparecen en el espacio Personal.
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
      v_pay_date := least(
        v_d0 + (v_pay_day - 1),
        ((v_d0 + interval '1 month')::date - 1)
      );
      v_received := exists (
        select 1 from public.transactions t
        join public.accounts a on a.id = t.account_id
        where a.household_id = p_space_id and t.kind = 'income' and t.deleted_at is null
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
-- 9. Permisos de funciones (las nuevas nacen ejecutables por PUBLIC)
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

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
