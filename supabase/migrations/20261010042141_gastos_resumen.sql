-- Issue #17 — Gastos y Resumen sin pronóstico (D-031).
-- 1. Se retira el ritmo: columnas categories.pace_profile/pace_params eliminadas y la API de sobres
--    y del presupuesto sin esos campos.
-- 2. Movimientos: CRUD con validaciones en la DB (trigger) y borrado lógico.
-- 3. Resumen: uso por sobre (tope, gastado, estado) y totales del período.

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Retirar el ritmo
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.set_allocation(uuid, uuid, bigint);
drop function api.budget_lines(uuid);
drop function api.seed_default_envelopes(uuid);
drop function api.set_envelope_archived(uuid, boolean);
drop function api.update_envelope(uuid, text, text, text, text, text, numeric, int);
drop function api.create_envelope(uuid, text, text, text, text, text, numeric, int);
drop function api.envelopes(uuid, boolean);

-- Validación de sobres, igual que en el issue #12 pero sin ritmo.
create or replace function public.categories_before_write()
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

  select g.kind into v_kind
  from public.category_groups g
  where g.household_id = new.household_id and g.id = new.group_id;
  if v_kind is null or v_kind not in ('fixed', 'variable', 'savings') then
    raise exception 'Grupo inválido (fixed, variable o savings)' using errcode = '22023';
  end if;

  new.name := regexp_replace(btrim(new.name), '\s+', ' ', 'g');
  if new.name is null or char_length(new.name) not between 1 and 40 then
    raise exception 'El nombre del sobre debe tener entre 1 y 40 caracteres' using errcode = '22023';
  end if;

  -- Los nombres de Icon del frontend (app/src/components/ui/Icon.tsx).
  if new.icon is null or new.icon not in (
    'cart', 'home', 'bolt', 'utensils', 'car', 'heart', 'star', 'play', 'lock', 'target',
    'wallet', 'list', 'plus', 'check', 'trend', 'bell', 'mail', 'upload', 'bank', 'settings'
  ) then
    raise exception 'Ícono inválido' using errcode = '22023';
  end if;

  if new.color is null or new.color not in ('orange', 'pink', 'yellow', 'blue', 'green', 'violet', 'gray') then
    raise exception 'Color inválido' using errcode = '22023';
  end if;

  if new.archived_at is null and exists (
    select 1 from public.categories c
    where c.household_id = new.household_id
      and c.id <> new.id
      and c.archived_at is null
      and public.fold_name(c.name) = public.fold_name(new.name)
  ) then
    raise exception 'Ya existe un sobre con ese nombre en este espacio' using errcode = '22023';
  end if;

  return new;
end;
$$;

-- D-031: sin ritmo. Se eliminan (no se dejan sin uso) para que ningún código nuevo dependa de ellas.
alter table public.categories drop column pace_profile;
alter table public.categories drop column pace_params;

create function api.envelopes(p_space_id uuid, p_include_archived boolean default false)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  sort smallint, archived_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  select c.id, c.household_id, g.kind, g.name, c.name, c.icon, c.color, c.sort, c.archived_at
  from public.categories c
  join public.category_groups g on g.household_id = c.household_id and g.id = c.group_id
  where c.household_id = p_space_id
    and (coalesce(p_include_archived, false) or c.archived_at is null)
  order by g.sort, (c.archived_at is not null), c.sort, c.created_at, c.id;
$$;

create function api.create_envelope(
  p_space_id uuid,
  p_group_kind text,
  p_name text,
  p_icon text default 'wallet',
  p_color text default 'violet'
)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  sort smallint, archived_at timestamptz
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_group uuid;
  v_sort smallint;
  v_id uuid;
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;

  select g.id into v_group
  from public.category_groups g
  where g.household_id = p_space_id and g.kind = p_group_kind and g.kind in ('fixed', 'variable', 'savings');
  if v_group is null then
    raise exception 'Grupo inválido (fixed, variable o savings)' using errcode = '22023';
  end if;

  select coalesce(max(c.sort), 0) + 1 into v_sort
  from public.categories c
  where c.household_id = p_space_id and c.group_id = v_group;

  insert into public.categories (household_id, group_id, name, icon, color, sort)
  values (p_space_id, v_group, p_name, coalesce(p_icon, 'wallet'), coalesce(p_color, 'violet'), v_sort)
  returning categories.id into v_id;

  return query
  select x.* from api.envelopes(p_space_id, true) x where x.id = v_id;
end;
$$;

create function api.update_envelope(
  p_id uuid,
  p_group_kind text,
  p_name text,
  p_icon text,
  p_color text
)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  sort smallint, archived_at timestamptz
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
      sort = v_sort
  where c.id = p_id;

  return query
  select x.* from api.envelopes(v_space, true) x where x.id = p_id;
end;
$$;

create function api.set_envelope_archived(p_id uuid, p_archived boolean)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  sort smallint, archived_at timestamptz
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
    raise exception 'Indica si el sobre se archiva o no' using errcode = '22023';
  end if;

  update public.categories c
  set archived_at = case when p_archived then coalesce(c.archived_at, now()) else null end
  where c.id = p_id
  returning c.household_id into v_space;

  if v_space is null then
    raise exception 'Sobre no encontrado' using errcode = 'P0002';
  end if;

  return query
  select x.* from api.envelopes(v_space, true) x where x.id = p_id;
end;
$$;

create function api.seed_default_envelopes(p_space_id uuid)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  sort smallint, archived_at timestamptz
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_ids uuid[];
begin
  if p_space_id is null or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('api.seed_default_envelopes:' || p_space_id::text, 0));
  if exists (select 1 from public.categories c where c.household_id = p_space_id) then
    raise exception 'El espacio ya tiene sobres' using errcode = 'P0001';
  end if;

  with defaults (group_kind, name, icon, color, sort) as (
    values
      ('fixed',    'Dividendo o arriendo', 'home',     'blue',   1::smallint),
      ('fixed',    'Cuentas básicas',      'bolt',     'gray',   2::smallint),
      ('fixed',    'Suscripciones',        'star',     'violet', 3::smallint),
      ('variable', 'Supermercado',         'cart',     'orange', 1::smallint),
      ('variable', 'Comida fuera',         'utensils', 'pink',   2::smallint),
      ('variable', 'Transporte',           'car',      'blue',   3::smallint),
      ('variable', 'Ocio',                 'play',     'yellow', 4::smallint),
      ('variable', 'Salud',                'heart',    'green',  5::smallint),
      ('savings',  'Fondo de emergencia',  'target',   'green',  1::smallint)
  ),
  inserted as (
    insert into public.categories (household_id, group_id, name, icon, color, sort)
    select p_space_id, g.id, d.name, d.icon, d.color, d.sort
    from defaults d
    join public.category_groups g on g.household_id = p_space_id and g.kind = d.group_kind
    returning categories.id
  )
  select array_agg(inserted.id) into v_ids from inserted;

  return query
  select x.* from api.envelopes(p_space_id) x where x.id = any (v_ids);
end;
$$;

create function api.budget_lines(p_period_id uuid)
returns table (
  envelope_id uuid, group_kind text, name text, icon text, color text, sort smallint, allocated bigint
)
language sql
stable
security invoker
set search_path = ''
as $$
  select c.id, g.kind, c.name, c.icon, c.color, c.sort, coalesce(a.amount, 0)::bigint
  from public.budget_periods p
  join public.categories c on c.household_id = p.household_id and c.archived_at is null
  join public.category_groups g on g.household_id = c.household_id and g.id = c.group_id
  left join public.budget_allocations a on a.period_id = p.id and a.category_id = c.id
  where p.id = p_period_id
  order by g.sort, c.sort, c.created_at, c.id;
$$;

create function api.set_allocation(p_period_id uuid, p_envelope_id uuid, p_amount bigint)
returns table (
  envelope_id uuid, group_kind text, name text, icon text, color text, sort smallint, allocated bigint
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
-- 2. Movimientos
-- ─────────────────────────────────────────────────────────────────────────────

-- Reemplaza el trigger de Finan-013: autoría, validaciones (22023), quién pagó según el espacio y
-- conversión a CLP. Lo privado ya no existe (D-030; constraint transactions_shared_only).
create or replace function public.transactions_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_rate numeric(14, 4);
  v_space_kind text;
  v_is_insert boolean := tg_op = 'INSERT';
begin
  if v_is_insert then
    if v_uid is not null then
      new.created_by := v_uid;
    end if;
  else
    new.id := old.id;
    new.household_id := old.household_id;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    -- Borrado lógico: no se revalida el contenido.
    if new.deleted_at is not null then
      return new;
    end if;
  end if;

  if new.kind is null or new.kind not in ('expense', 'income', 'transfer') then
    raise exception 'Tipo de movimiento inválido (expense, income o transfer)' using errcode = '22023';
  end if;
  if new.amount is null or new.amount <= 0 then
    raise exception 'El monto debe ser mayor que 0' using errcode = '22023';
  end if;
  if new.currency is null or new.currency not in ('CLP', 'USD') then
    raise exception 'Moneda inválida (CLP o USD)' using errcode = '22023';
  end if;
  if new.occurred_on is null then
    raise exception 'Falta la fecha del movimiento' using errcode = '22023';
  end if;
  new.merchant := nullif(btrim(new.merchant), '');
  new.description := nullif(btrim(new.description), '');
  if char_length(new.merchant) > 80 then
    raise exception 'El comercio debe tener hasta 80 caracteres' using errcode = '22023';
  end if;
  if char_length(new.description) > 140 then
    raise exception 'La descripción debe tener hasta 140 caracteres' using errcode = '22023';
  end if;

  -- Quién pagó: en Personal, siempre su dueño; en el Hogar, un miembro activo (por defecto, quien registra).
  select h.kind into v_space_kind from public.households h where h.id = new.household_id;
  if v_space_kind = 'personal' then
    select m.user_id into new.paid_by
    from public.household_members m
    where m.household_id = new.household_id and m.left_at is null
    limit 1;
  else
    if v_is_insert then
      new.paid_by := coalesce(new.paid_by, new.created_by);
    end if;
    if (v_is_insert or new.paid_by is distinct from old.paid_by) and (
      new.paid_by is null or not exists (
        select 1 from public.household_members m
        where m.household_id = new.household_id and m.user_id = new.paid_by and m.left_at is null
      )
    ) then
      raise exception 'Quien pagó debe ser un miembro activo del hogar' using errcode = '22023';
    end if;
  end if;

  -- Reglas por tipo.
  if new.kind = 'expense' then
    if new.category_id is null then
      raise exception 'Un gasto requiere un sobre' using errcode = '22023';
    end if;
    if new.transfer_account_id is not null then
      raise exception 'Un gasto no lleva cuenta de destino' using errcode = '22023';
    end if;
    if (v_is_insert or new.category_id is distinct from old.category_id) and not exists (
      select 1 from public.categories c
      where c.id = new.category_id and c.household_id = new.household_id and c.archived_at is null
    ) then
      raise exception 'El sobre no está disponible en este espacio (es de otro espacio o está archivado)'
        using errcode = '22023';
    end if;
  elsif new.kind = 'income' then
    if new.category_id is not null then
      raise exception 'Un ingreso no lleva sobre' using errcode = '22023';
    end if;
    if new.transfer_account_id is not null then
      raise exception 'Un ingreso no lleva cuenta de destino' using errcode = '22023';
    end if;
  else
    if new.category_id is not null then
      raise exception 'Una transferencia no lleva sobre' using errcode = '22023';
    end if;
    if new.account_id is null or new.transfer_account_id is null then
      raise exception 'Una transferencia requiere cuenta de origen y de destino' using errcode = '22023';
    end if;
    if new.account_id = new.transfer_account_id then
      raise exception 'La cuenta de origen y la de destino deben ser distintas' using errcode = '22023';
    end if;
  end if;

  if new.account_id is not null and (v_is_insert or new.account_id is distinct from old.account_id) and not exists (
    select 1 from public.accounts a where a.id = new.account_id and a.household_id = new.household_id
  ) then
    raise exception 'La cuenta no pertenece a este espacio' using errcode = '22023';
  end if;
  if new.transfer_account_id is not null
     and (v_is_insert or new.transfer_account_id is distinct from old.transfer_account_id) and not exists (
    select 1 from public.accounts a where a.id = new.transfer_account_id and a.household_id = new.household_id
  ) then
    raise exception 'La cuenta de destino no pertenece a este espacio' using errcode = '22023';
  end if;

  -- Equivalente en CLP congelado (D-006). USD: tasa del día del movimiento o la última anterior.
  if new.currency = 'CLP' then
    new.fx_rate := null;
    new.amount_clp := new.amount;
  elsif v_is_insert
     or new.amount is distinct from old.amount
     or new.currency is distinct from old.currency
     or new.occurred_on is distinct from old.occurred_on
     or new.fx_rate is distinct from old.fx_rate then
    v_rate := new.fx_rate;
    if v_rate is null then
      select r.value_clp into v_rate
      from public.exchange_rates r
      where r.currency = new.currency and r.date <= new.occurred_on
      order by r.date desc
      limit 1;
    end if;
    if v_rate is null then
      raise exception 'No hay tasa % para el %', new.currency, new.occurred_on using errcode = '22023';
    end if;
    new.fx_rate := v_rate;
    new.amount_clp := greatest(1, round(new.amount * v_rate / 100)::bigint);
  end if;

  return new;
end;
$$;

grant update (kind) on public.transactions to authenticated;

-- Filas de movimientos con nombres resueltos (lo usan las funciones de la API; la RLS aplica).
create or replace function public.transaction_view(p_space_id uuid, p_from date, p_to date, p_id uuid default null)
returns table (
  id uuid, kind text, occurred_on date, amount bigint, currency text, amount_clp bigint,
  envelope_id uuid, envelope_name text, envelope_color text, account_id uuid, account_name text,
  transfer_account_id uuid, transfer_account_name text, paid_by uuid, paid_by_name text,
  merchant text, description text, created_by_name text, created_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    t.id, t.kind, t.occurred_on, t.amount, t.currency, t.amount_clp,
    t.category_id, c.name, c.color,
    t.account_id, a1.name,
    t.transfer_account_id, a2.name,
    t.paid_by, pp.display_name,
    t.merchant, t.description,
    pc.display_name,
    t.created_at
  from public.transactions t
  left join public.categories c on c.household_id = t.household_id and c.id = t.category_id
  left join public.accounts a1 on a1.household_id = t.household_id and a1.id = t.account_id
  left join public.accounts a2 on a2.household_id = t.household_id and a2.id = t.transfer_account_id
  left join public.profiles pp on pp.id = t.paid_by
  left join public.profiles pc on pc.id = t.created_by
  where t.household_id = p_space_id
    and t.deleted_at is null
    and (p_id is null or t.id = p_id)
    and (p_id is not null or t.occurred_on between p_from and p_to)
  order by t.occurred_on desc, t.created_at desc, t.id desc;
$$;
revoke execute on function public.transaction_view(uuid, date, date, uuid) from public, anon;
grant execute on function public.transaction_view(uuid, date, date, uuid) to authenticated;

create function api.transactions(p_period_id uuid)
returns table (
  id uuid, kind text, occurred_on date, amount bigint, currency text, amount_clp bigint,
  envelope_id uuid, envelope_name text, envelope_color text, account_id uuid, account_name text,
  transfer_account_id uuid, transfer_account_name text, paid_by uuid, paid_by_name text,
  merchant text, description text, created_by_name text, created_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  select v.*
  from public.budget_periods p
  cross join lateral public.transaction_view(p.household_id, p.starts_on, p.ends_on) v
  where p.id = p_period_id
  order by v.occurred_on desc, v.created_at desc, v.id desc;
$$;

create function api.create_transaction(
  p_space_id uuid,
  p_kind text,
  p_amount bigint,
  p_envelope_id uuid default null,
  p_account_id uuid default null,
  p_transfer_account_id uuid default null,
  p_paid_by uuid default null,
  p_occurred_on date default (now() at time zone 'America/Santiago')::date,
  p_merchant text default null,
  p_description text default null,
  p_currency text default 'CLP'
)
returns table (
  id uuid, kind text, occurred_on date, amount bigint, currency text, amount_clp bigint,
  envelope_id uuid, envelope_name text, envelope_color text, account_id uuid, account_name text,
  transfer_account_id uuid, transfer_account_name text, paid_by uuid, paid_by_name text,
  merchant text, description text, created_by_name text, created_at timestamptz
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

  insert into public.transactions (
    household_id, kind, amount, category_id, account_id, transfer_account_id, paid_by,
    occurred_on, merchant, description, currency
  )
  values (
    p_space_id, p_kind, p_amount, p_envelope_id, p_account_id, p_transfer_account_id, p_paid_by,
    coalesce(p_occurred_on, (now() at time zone 'America/Santiago')::date), p_merchant, p_description,
    coalesce(p_currency, 'CLP')
  )
  returning transactions.id into v_id;

  return query
  select v.* from public.transaction_view(p_space_id, null, null, v_id) v;
end;
$$;

-- Reemplazo completo de los campos. p_paid_by null conserva quien pagó (en Personal siempre es el dueño).
create function api.update_transaction(
  p_id uuid,
  p_kind text,
  p_amount bigint,
  p_envelope_id uuid default null,
  p_account_id uuid default null,
  p_transfer_account_id uuid default null,
  p_paid_by uuid default null,
  p_occurred_on date default (now() at time zone 'America/Santiago')::date,
  p_merchant text default null,
  p_description text default null,
  p_currency text default 'CLP'
)
returns table (
  id uuid, kind text, occurred_on date, amount bigint, currency text, amount_clp bigint,
  envelope_id uuid, envelope_name text, envelope_color text, account_id uuid, account_name text,
  transfer_account_id uuid, transfer_account_name text, paid_by uuid, paid_by_name text,
  merchant text, description text, created_by_name text, created_at timestamptz
)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_space uuid;
begin
  update public.transactions t
  set kind = p_kind,
      amount = p_amount,
      category_id = p_envelope_id,
      account_id = p_account_id,
      transfer_account_id = p_transfer_account_id,
      paid_by = coalesce(p_paid_by, t.paid_by),
      occurred_on = coalesce(p_occurred_on, (now() at time zone 'America/Santiago')::date),
      merchant = p_merchant,
      description = p_description,
      currency = coalesce(p_currency, 'CLP'),
      fx_rate = null
  where t.id = p_id and t.deleted_at is null
  returning t.household_id into v_space;

  if v_space is null then
    raise exception 'Movimiento no encontrado' using errcode = 'P0002';
  end if;

  return query
  select v.* from public.transaction_view(v_space, null, null, p_id) v;
end;
$$;

create function api.delete_transaction(p_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
begin
  update public.transactions t
  set deleted_at = now()
  where t.id = p_id and t.deleted_at is null;
  if not found then
    raise exception 'Movimiento no encontrado' using errcode = 'P0002';
  end if;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Resumen
-- ─────────────────────────────────────────────────────────────────────────────

-- Uso por sobre en el período: tope (asignación), gastado (gastos confirmados del período, en CLP),
-- restante (tope − gastado; negativo si se pasó) y estado. Incluye los sobres activos y los archivados
-- que tengan gastos en el período, para que los totales cuadren.
create function api.envelope_usage(p_period_id uuid)
returns table (
  envelope_id uuid, group_kind text, name text, icon text, color text, sort smallint,
  cap bigint, spent bigint, remaining bigint, state text
)
language sql
stable
security invoker
set search_path = ''
as $$
  with p as (
    select bp.id, bp.household_id, bp.starts_on, bp.ends_on
    from public.budget_periods bp
    where bp.id = p_period_id
  ),
  sp as (
    select t.category_id, sum(t.amount_clp)::bigint as spent
    from public.transactions t
    join p on t.household_id = p.household_id
    where t.kind = 'expense'
      and t.status = 'confirmed'
      and t.deleted_at is null
      and t.occurred_on between p.starts_on and p.ends_on
    group by t.category_id
  ),
  u as (
    select
      c.id, g.kind as group_kind, g.sort as group_sort, c.name, c.icon, c.color, c.sort,
      c.created_at, c.archived_at,
      coalesce(a.amount, 0)::bigint as cap,
      coalesce(sp.spent, 0)::bigint as spent
    from p
    join public.categories c on c.household_id = p.household_id
    join public.category_groups g on g.household_id = c.household_id and g.id = c.group_id
    left join public.budget_allocations a on a.period_id = p.id and a.category_id = c.id
    left join sp on sp.category_id = c.id
    where c.archived_at is null or coalesce(sp.spent, 0) > 0
  )
  select
    u.id, u.group_kind, u.name, u.icon, u.color, u.sort, u.cap, u.spent,
    u.cap - u.spent,
    case
      when u.spent > u.cap then 'over'
      when u.cap > 0 and u.spent * 100 >= u.cap * 85 then 'near'
      else 'ok'
    end
  from u
  order by u.group_sort, (u.archived_at is not null), u.sort, u.created_at, u.id;
$$;
comment on function api.envelope_usage(uuid) is
  'Tope, gastado y estado por sobre (D-031): near desde el 85 % del tope, over sobre el 100 % (o gasto sin tope).';

create function api.period_overview(p_period_id uuid)
returns table (
  cap_total bigint, spent_total bigint, available bigint, over_count int,
  spent_fixed bigint, spent_variable bigint, spent_savings bigint
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    coalesce(sum(u.cap), 0)::bigint,
    coalesce(sum(u.spent), 0)::bigint,
    greatest(0, coalesce(sum(u.cap), 0) - coalesce(sum(u.spent), 0))::bigint,
    (count(*) filter (where u.state = 'over'))::int,
    coalesce(sum(u.spent) filter (where u.group_kind = 'fixed'), 0)::bigint,
    coalesce(sum(u.spent) filter (where u.group_kind = 'variable'), 0)::bigint,
    coalesce(sum(u.spent) filter (where u.group_kind = 'savings'), 0)::bigint
  from api.envelope_usage(p_period_id) u
  having exists (select 1 from public.budget_periods bp where bp.id = p_period_id);
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Permisos: execute solo para authenticated
-- ─────────────────────────────────────────────────────────────────────────────

do $$
declare
  v_fn text;
begin
  foreach v_fn in array array[
    'api.envelopes(uuid, boolean)',
    'api.create_envelope(uuid, text, text, text, text)',
    'api.update_envelope(uuid, text, text, text, text)',
    'api.set_envelope_archived(uuid, boolean)',
    'api.seed_default_envelopes(uuid)',
    'api.budget_lines(uuid)',
    'api.set_allocation(uuid, uuid, bigint)',
    'api.transactions(uuid)',
    'api.create_transaction(uuid, text, bigint, uuid, uuid, uuid, uuid, date, text, text, text)',
    'api.update_transaction(uuid, text, bigint, uuid, uuid, uuid, uuid, date, text, text, text)',
    'api.delete_transaction(uuid)',
    'api.envelope_usage(uuid)',
    'api.period_overview(uuid)'
  ] loop
    execute format('revoke execute on function %s from public, anon', v_fn);
    execute format('grant execute on function %s to authenticated', v_fn);
  end loop;
end;
$$;
