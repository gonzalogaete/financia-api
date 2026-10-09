-- Issue #5 — Cuentas: catálogo de instituciones financieras de Chile y CRUD por espacio (D-030).
-- Reglas: el catálogo es global y de solo lectura; las cuentas viven en un espacio (personal o
-- shared) y la DB valida titular, institución y campos de crédito, con mensajes en español (22023).

-- ─────────────────────────────────────────────────────────────────────────────
-- Catálogo de instituciones
-- ─────────────────────────────────────────────────────────────────────────────

create table public.institutions (
  id     text primary key check (id ~ '^[a-z0-9][a-z0-9-]{1,39}$'),
  name   text not null check (char_length(btrim(name)) between 1 and 60),
  kind   text not null check (kind in ('bank', 'cooperative', 'prepaid', 'other')),
  sort   smallint not null default 0,
  active boolean not null default true
);
comment on table public.institutions is
  'Instituciones financieras de Chile (bancos, cooperativas fiscalizadas y emisores de prepago). Fuente: CMF; ver PR del issue #5.';

-- Fuentes (consultadas el 2026-10-09):
--  · Bancos: API CMF (api-sbifv3), balances 2026-08, "instituciones" (17 bancos; Security se fusionó en BICE el 2025-11-01).
--  · Cooperativas: CMF, "Índice de fiscalizados de Cooperativas de Ahorro y Crédito", vigentes.
--  · Prepago: CMF, "Emisores de Tarjetas de Pago con Provisión de Fondos no Bancarias", vigentes.
--    MACH no está en ese registro: es un producto de Bci (banco), incluido por uso masivo.
insert into public.institutions (id, name, kind, sort) values
  -- Bancos (código CMF entre paréntesis)
  ('bancoestado',             'BancoEstado',             'bank', 1),   -- 012 Banco del Estado de Chile
  ('banco-de-chile',          'Banco de Chile',          'bank', 2),   -- 001
  ('santander',               'Santander',               'bank', 3),   -- 037 Banco Santander-Chile
  ('bci',                     'Bci',                     'bank', 4),   -- 016 Banco de Crédito e Inversiones
  ('scotiabank',              'Scotiabank',              'bank', 5),   -- 014 Scotiabank Chile
  ('itau',                    'Itaú',                    'bank', 6),   -- 039 Itaú Chile
  ('bice',                    'Banco BICE',              'bank', 7),   -- 028 (sucesor de Banco Security)
  ('banco-falabella',         'Banco Falabella',         'bank', 8),   -- 051
  ('banco-ripley',            'Banco Ripley',            'bank', 9),   -- 053
  ('banco-consorcio',         'Banco Consorcio',         'bank', 10),  -- 055
  ('banco-internacional',     'Banco Internacional',     'bank', 11),  -- 009
  ('tanner',                  'Tanner Banco Digital',    'bank', 12),  -- 062
  ('btg-pactual',             'BTG Pactual',             'bank', 13),  -- 059 Banco BTG Pactual Chile
  ('hsbc',                    'HSBC',                    'bank', 14),  -- 031 HSBC Bank Chile
  ('jp-morgan',               'JP Morgan',               'bank', 15),  -- 041 JP Morgan Chase Bank
  ('china-construction-bank', 'China Construction Bank', 'bank', 16),  -- 060
  ('bank-of-china',           'Bank of China',           'bank', 17),  -- 061 Bank of China, Agencia en Chile
  -- Cooperativas de ahorro y crédito fiscalizadas por la CMF
  ('coopeuch',   'Coopeuch',                            'cooperative', 1),
  ('ahorrocoop', 'Ahorrocoop',                          'cooperative', 2),  -- Ahorrocoop Diego Portales Ltda.
  ('oriencoop',  'Oriencoop',                           'cooperative', 3),  -- Oriente Ltda.
  ('capual',     'Capual',                              'cooperative', 4),  -- Unión Aérea Ltda.
  ('detacoop',   'Detacoop',                            'cooperative', 5),  -- El Detallista Ltda.
  ('coocretal',  'Coocretal',                           'cooperative', 6),  -- Talagante Ltda.
  ('coonfia',    'Coonfia',                             'cooperative', 7),  -- Nacional para la Familia Ltda. (ex Lautaro Rosas)
  -- Prepago y billeteras
  ('mach',         'MACH',                  'prepaid', 1),   -- producto de Bci (banco)
  ('tenpo',        'Tenpo',                 'prepaid', 2),   -- Tenpo Payments S.A.
  ('mercado-pago', 'Mercado Pago',          'prepaid', 3),   -- Mercado Pago Emisora S.A.
  ('copec-pay',    'Copec Pay',             'prepaid', 4),   -- Compañía Emisora de Medios de Pago Digitales S.A.
  ('tapp',         'Tapp',                  'prepaid', 5),   -- Los Andes Tarjetas de Prepago S.A. (Caja Los Andes)
  ('prex',         'Prex',                  'prepaid', 6),   -- Prex Chile S.A.
  ('global66',     'Global66',              'prepaid', 7),   -- Global Card S.A.
  ('fintual',      'Fintual',               'prepaid', 8),   -- Fintual Prepago S.A.
  ('los-heroes',   'Prepago Los Héroes',    'prepaid', 9),   -- Sociedad Emisora de Tarjetas Los Héroes S.A.
  ('tricot',       'Tricot',                'prepaid', 10),  -- Tricard S.A.
  ('la-polar',     'La Polar',              'prepaid', 11),  -- Inversiones LP S.A.
  ('metro',        'Metro',                 'prepaid', 12),  -- Metro Emisora de Medios de Pago S.A.
  ('fintoc',       'Fintoc',                'prepaid', 13),  -- Fintoc Pagos S.A.
  ('haulmer',      'Haulmer',               'prepaid', 14),  -- Haulmer Prepago S.A.
  ('pomelo',       'Pomelo',                'prepaid', 15),  -- Pomelo Tech Chile S.A.
  ('sumup',        'SumUp',                 'prepaid', 16);  -- SumUp Chile Blue S.A.

alter table public.institutions enable row level security;
revoke all on public.institutions from anon, authenticated;
grant select on public.institutions to authenticated;
create policy institutions_select on public.institutions
  for select to authenticated using (true);

-- ─────────────────────────────────────────────────────────────────────────────
-- Cuentas: institución del catálogo o nombre libre; reglas de crédito
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.accounts
  add column institution_id text references public.institutions (id);
create index accounts_institution_idx on public.accounts (institution_id) where institution_id is not null;
comment on column public.accounts.institution_id is 'Institución del catálogo. Si es NULL, bank guarda el nombre libre ("Otra").';
comment on column public.accounts.bank is 'Nombre libre de la institución cuando no está en el catálogo.';

alter table public.accounts alter column bank drop not null;
alter table public.accounts
  add constraint accounts_institution_or_bank check (institution_id is not null or bank is not null),
  add constraint accounts_credit_fields_only_credit check (
    type = 'credit' or (credit_limit is null and statement_day is null and due_day is null)
  ),
  add constraint accounts_credit_days_required check (
    type <> 'credit' or (statement_day is not null and due_day is not null)
  );

-- Validación y normalización (mensajes en español, 22023). Titular según el espacio (D-030):
-- en un espacio personal siempre es su único miembro; en un hogar, un miembro o NULL (conjunta).
create or replace function public.accounts_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_kind text;
begin
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.household_id := old.household_id;
    new.created_at := old.created_at;
  end if;

  new.name := btrim(new.name);
  if new.name is null or char_length(new.name) not between 1 and 60 then
    raise exception 'El nombre de la cuenta debe tener entre 1 y 60 caracteres' using errcode = '22023';
  end if;

  if new.type is null or new.type not in ('debit', 'credit', 'cash', 'savings') then
    raise exception 'Tipo de cuenta inválido (debit, credit, cash o savings)' using errcode = '22023';
  end if;

  if new.currency is null or new.currency not in ('CLP', 'USD') then
    raise exception 'Moneda inválida (CLP o USD)' using errcode = '22023';
  end if;

  -- Institución: del catálogo (activa) o nombre libre.
  if new.institution_id is not null then
    if not exists (
      select 1 from public.institutions i
      where i.id = new.institution_id
        and (i.active or (tg_op = 'UPDATE' and new.institution_id = old.institution_id))
    ) then
      raise exception 'Institución desconocida' using errcode = '22023';
    end if;
    new.bank := null;
  else
    new.bank := nullif(btrim(new.bank), '');
    if new.bank is null then
      raise exception 'Elige una institución o escribe su nombre' using errcode = '22023';
    end if;
    if char_length(new.bank) > 40 then
      raise exception 'El nombre de la institución debe tener hasta 40 caracteres' using errcode = '22023';
    end if;
  end if;

  -- Campos de crédito.
  if new.type = 'credit' then
    if new.statement_day is null or new.due_day is null then
      raise exception 'Una tarjeta de crédito requiere día de facturación y día de pago' using errcode = '22023';
    end if;
    if new.statement_day not between 1 and 31 or new.due_day not between 1 and 31 then
      raise exception 'Los días de facturación y de pago van del 1 al 31' using errcode = '22023';
    end if;
    if new.credit_limit is not null and new.credit_limit < 0 then
      raise exception 'El cupo no puede ser negativo' using errcode = '22023';
    end if;
  elsif new.credit_limit is not null or new.statement_day is not null or new.due_day is not null then
    raise exception 'Cupo, facturación y pago solo aplican a tarjetas de crédito' using errcode = '22023';
  end if;

  if new.initial_balance is null then
    raise exception 'El saldo inicial es obligatorio' using errcode = '22023';
  end if;

  -- Titular.
  select h.kind into v_kind from public.households h where h.id = new.household_id;
  if v_kind = 'personal' then
    select m.user_id into new.owner_id
    from public.household_members m
    where m.household_id = new.household_id
    limit 1;
  elsif new.owner_id is not null and not exists (
    select 1 from public.household_members m
    where m.household_id = new.household_id and m.user_id = new.owner_id
  ) then
    raise exception 'El titular debe ser miembro del espacio' using errcode = '22023';
  end if;

  return new;
end;
$$;

create trigger accounts_before_write
  before insert or update on public.accounts
  for each row execute function public.accounts_before_write();

-- Columnas nuevas o editables por la API.
grant insert (institution_id) on public.accounts to authenticated;
grant update (institution_id, currency) on public.accounts to authenticated;
revoke execute on function public.accounts_before_write() from public, anon, authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- API (contrato del issue #5)
-- ─────────────────────────────────────────────────────────────────────────────

create function api.institutions()
returns table (id text, name text, kind text)
language sql
stable
security invoker
set search_path = ''
as $$
  select i.id, i.name, i.kind
  from public.institutions i
  where i.active
  order by array_position(array['bank', 'cooperative', 'prepaid', 'other'], i.kind), i.sort, i.name;
$$;
comment on function api.institutions() is 'Catálogo de instituciones activas: bancos, cooperativas, prepago y otras, en ese orden.';

create function api.accounts(p_space_id uuid, p_include_archived boolean default false)
returns table (
  id uuid, space_id uuid, institution_id text, institution_name text, type text, name text,
  currency text, owner_id uuid, owner_name text, initial_balance bigint, credit_limit bigint,
  statement_day smallint, due_day smallint, archived_at timestamptz, sort smallint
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
    coalesce(i.name, a.bank),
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
    a.sort
  from public.accounts a
  left join public.institutions i on i.id = a.institution_id
  left join public.profiles p on p.id = a.owner_id
  where a.household_id = p_space_id
    and (coalesce(p_include_archived, false) or a.archived_at is null)
  order by a.archived_at nulls first, a.sort, a.created_at, a.id;
$$;
comment on function api.accounts(uuid, boolean) is 'Cuentas de un espacio (la RLS limita a sus miembros). Archivadas al final si se incluyen.';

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
  statement_day smallint, due_day smallint, archived_at timestamptz, sort smallint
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
  statement_day smallint, due_day smallint, archived_at timestamptz, sort smallint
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
  statement_day smallint, due_day smallint, archived_at timestamptz, sort smallint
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
-- Permisos: execute solo para authenticated
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on function api.institutions() from public, anon;
revoke execute on function api.accounts(uuid, boolean) from public, anon;
revoke execute on function api.create_account(uuid, text, text, text, text, text, uuid, bigint, bigint, smallint, smallint) from public, anon;
revoke execute on function api.update_account(uuid, text, text, text, text, text, uuid, bigint, bigint, smallint, smallint) from public, anon;
revoke execute on function api.set_account_archived(uuid, boolean) from public, anon;
grant execute on function api.institutions() to authenticated;
grant execute on function api.accounts(uuid, boolean) to authenticated;
grant execute on function api.create_account(uuid, text, text, text, text, text, uuid, bigint, bigint, smallint, smallint) to authenticated;
grant execute on function api.update_account(uuid, text, text, text, text, text, uuid, bigint, bigint, smallint, smallint) to authenticated;
grant execute on function api.set_account_archived(uuid, boolean) to authenticated;
