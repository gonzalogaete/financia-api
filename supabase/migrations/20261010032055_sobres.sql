-- Issue #12 — Sobres: CRUD por espacio, ritmo (D-018) y sobres sugeridos.
-- Reglas: cada sobre pertenece a uno de los 3 grupos de su espacio (fixed, variable, savings).
-- Ritmo solo en variable (linear, front_loaded con share/days, eventual; learned aún no).
-- Nombre único por espacio entre los no archivados, sin distinguir mayúsculas ni tildes.

-- ─────────────────────────────────────────────────────────────────────────────
-- Nombre normalizado (minúsculas, sin tildes, espacios colapsados) y unicidad
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function public.fold_name(p_text text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select regexp_replace(
    translate(lower(btrim(p_text)), 'áàäâãéèëêíìïîóòöôõúùüûñç', 'aaaaaeeeeiiiiooooouuuunc'),
    '\s+', ' ', 'g'
  );
$$;
comment on function public.fold_name(text) is 'Normaliza un nombre para compararlo sin mayúsculas, tildes ni espacios repetidos.';

create unique index categories_active_name_key
  on public.categories (household_id, public.fold_name(name))
  where archived_at is null;

-- ─────────────────────────────────────────────────────────────────────────────
-- Validación y normalización de sobres (mensajes en español, 22023)
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function public.categories_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_kind text;
  v_share numeric;
  v_days int;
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

  -- Ritmo (D-018): solo en el día a día. Obligatorios y ahorro se fuerzan a eventual.
  if v_kind <> 'variable' then
    new.pace_profile := 'eventual';
    new.pace_params := null;
  else
    if new.pace_profile = 'learned' then
      raise exception 'El ritmo aprendido aún no está disponible' using errcode = '22023';
    end if;
    if new.pace_profile is null or new.pace_profile not in ('linear', 'front_loaded', 'eventual') then
      raise exception 'Ritmo inválido (linear, front_loaded o eventual)' using errcode = '22023';
    end if;
    if new.pace_profile = 'front_loaded' then
      v_share := coalesce((new.pace_params ->> 'share')::numeric, 0.4);
      v_days := coalesce((new.pace_params ->> 'days')::int, 3);
      if v_share <= 0 or v_share >= 1 then
        raise exception 'La proporción inicial debe ser mayor que 0 y menor que 1' using errcode = '22023';
      end if;
      if v_days not between 1 and 27 then
        raise exception 'Los días iniciales van de 1 a 27' using errcode = '22023';
      end if;
      new.pace_params := jsonb_build_object('share', v_share, 'days', v_days);
    else
      new.pace_params := null;
    end if;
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

create trigger categories_before_write
  before insert or update on public.categories
  for each row execute function public.categories_before_write();

revoke execute on function public.categories_before_write() from public, anon, authenticated;
revoke execute on function public.fold_name(text) from public, anon;
grant execute on function public.fold_name(text) to authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────────────
-- API (contrato del issue #12)
-- ─────────────────────────────────────────────────────────────────────────────

create function api.envelopes(p_space_id uuid, p_include_archived boolean default false)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  pace_profile text, pace_share numeric, pace_days int, sort smallint, archived_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    c.id,
    c.household_id,
    g.kind,
    g.name,
    c.name,
    c.icon,
    c.color,
    c.pace_profile,
    case when c.pace_profile = 'front_loaded' then (c.pace_params ->> 'share')::numeric end,
    case when c.pace_profile = 'front_loaded' then (c.pace_params ->> 'days')::int end,
    c.sort,
    c.archived_at
  from public.categories c
  join public.category_groups g on g.household_id = c.household_id and g.id = c.group_id
  where c.household_id = p_space_id
    and (coalesce(p_include_archived, false) or c.archived_at is null)
  order by g.sort, (c.archived_at is not null), c.sort, c.created_at, c.id;
$$;
comment on function api.envelopes(uuid, boolean) is 'Sobres de un espacio, por grupo y sort (la RLS limita a sus miembros).';

create function api.create_envelope(
  p_space_id uuid,
  p_group_kind text,
  p_name text,
  p_icon text default 'wallet',
  p_color text default 'violet',
  p_pace_profile text default 'linear',
  p_pace_share numeric default null,
  p_pace_days int default null
)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  pace_profile text, pace_share numeric, pace_days int, sort smallint, archived_at timestamptz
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

  insert into public.categories (household_id, group_id, name, icon, color, pace_profile, pace_params, sort)
  values (
    p_space_id, v_group, p_name, coalesce(p_icon, 'wallet'), coalesce(p_color, 'violet'),
    coalesce(p_pace_profile, 'linear'),
    case when p_pace_share is not null or p_pace_days is not null
      then jsonb_strip_nulls(jsonb_build_object('share', p_pace_share, 'days', p_pace_days)) end,
    v_sort
  )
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
  p_color text,
  p_pace_profile text,
  p_pace_share numeric,
  p_pace_days int
)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  pace_profile text, pace_share numeric, pace_days int, sort smallint, archived_at timestamptz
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
  -- La RLS limita a sobres de espacios propios.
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
      pace_profile = coalesce(p_pace_profile, 'linear'),
      pace_params = case when p_pace_share is not null or p_pace_days is not null
        then jsonb_strip_nulls(jsonb_build_object('share', p_pace_share, 'days', p_pace_days)) end,
      sort = v_sort
  where c.id = p_id;

  return query
  select x.* from api.envelopes(v_space, true) x where x.id = p_id;
end;
$$;

create function api.set_envelope_archived(p_id uuid, p_archived boolean)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  pace_profile text, pace_share numeric, pace_days int, sort smallint, archived_at timestamptz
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

-- Sobres sugeridos de la maqueta, solo si el espacio no tiene ninguno (ni archivados).
create function api.seed_default_envelopes(p_space_id uuid)
returns table (
  id uuid, space_id uuid, group_kind text, group_name text, name text, icon text, color text,
  pace_profile text, pace_share numeric, pace_days int, sort smallint, archived_at timestamptz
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

  with defaults (group_kind, name, icon, color, pace_profile, pace_params, sort) as (
    values
      ('fixed',    'Dividendo o arriendo', 'home',     'blue',   'eventual',     null::jsonb,                        1::smallint),
      ('fixed',    'Cuentas básicas',      'bolt',     'gray',   'eventual',     null::jsonb,                        2::smallint),
      ('fixed',    'Suscripciones',        'star',     'violet', 'eventual',     null::jsonb,                        3::smallint),
      ('variable', 'Supermercado',         'cart',     'orange', 'front_loaded', '{"share": 0.4, "days": 3}'::jsonb, 1::smallint),
      ('variable', 'Comida fuera',         'utensils', 'pink',   'linear',       null::jsonb,                        2::smallint),
      ('variable', 'Transporte',           'car',      'blue',   'linear',       null::jsonb,                        3::smallint),
      ('variable', 'Ocio',                 'play',     'yellow', 'linear',       null::jsonb,                        4::smallint),
      ('variable', 'Salud',                'heart',    'green',  'eventual',     null::jsonb,                        5::smallint),
      ('savings',  'Fondo de emergencia',  'target',   'green',  'eventual',     null::jsonb,                        1::smallint)
  ),
  inserted as (
    insert into public.categories (household_id, group_id, name, icon, color, pace_profile, pace_params, sort)
    select p_space_id, g.id, d.name, d.icon, d.color, d.pace_profile, d.pace_params, d.sort
    from defaults d
    join public.category_groups g on g.household_id = p_space_id and g.kind = d.group_kind
    returning categories.id
  )
  select array_agg(inserted.id) into v_ids from inserted;

  return query
  select x.* from api.envelopes(p_space_id) x where x.id = any (v_ids);
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Permisos: execute solo para authenticated
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on function api.envelopes(uuid, boolean) from public, anon;
revoke execute on function api.create_envelope(uuid, text, text, text, text, text, numeric, int) from public, anon;
revoke execute on function api.update_envelope(uuid, text, text, text, text, text, numeric, int) from public, anon;
revoke execute on function api.set_envelope_archived(uuid, boolean) from public, anon;
revoke execute on function api.seed_default_envelopes(uuid) from public, anon;
grant execute on function api.envelopes(uuid, boolean) to authenticated;
grant execute on function api.create_envelope(uuid, text, text, text, text, text, numeric, int) to authenticated;
grant execute on function api.update_envelope(uuid, text, text, text, text, text, numeric, int) to authenticated;
grant execute on function api.set_envelope_archived(uuid, boolean) to authenticated;
grant execute on function api.seed_default_envelopes(uuid) to authenticated;
