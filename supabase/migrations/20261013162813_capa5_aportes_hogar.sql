-- Capa 5 — Aportes al Hogar (D-038). Cierra el MVP.
-- Modelo canónico (D-032, reglas 3 a 7), adaptado:
--   · Lo que el Hogar exige al mes = lo asignado a sus sobres "gasto fijo del hogar" (is_mandatory).
--   · Reparto (household_shares, por versión): cada miembro fija su % o acepta la propuesta. La
--     propuesta reparte lo que no está fijado en proporción a los sueldos (partes iguales si falta
--     alguno). Nadie ve sueldos ajenos: solo porcentajes y montos.
--   · Un aporte son dos transacciones unidas: gasto en una cuenta personal (sobre "Aporte al hogar",
--     cuyo asignado es lo que te toca) e ingreso en una cuenta del Hogar. El Hogar ve quién aportó y
--     cuánto, no la cuenta de origen (contribution_outflows es privada). No se editan por separado.

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Sobre "Aporte al hogar" (envelopes.kind) y tablas
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.envelopes
  add column kind text not null default 'regular' check (kind in ('regular', 'contribution_out')),
  add column linked_household_id uuid references public.households (id) on delete cascade,
  add constraint envelopes_contribution_link check ((kind = 'contribution_out') = (linked_household_id is not null));
create unique index envelopes_contribution_out_key
  on public.envelopes (household_id, linked_household_id) where kind = 'contribution_out' and deleted_at is null;
comment on column public.envelopes.kind is
  'contribution_out: sobre personal "Aporte al hogar"; su asignado es lo que te toca aportar a linked_household_id.';

create table public.household_shares (
  household_id   uuid not null references public.households (id) on delete cascade,
  user_id        uuid not null default auth.uid() references auth.users (id) on delete cascade,
  effective_from char(7) not null check (effective_from ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  share_bp       int check (share_bp is null or share_bp between 0 and 10000),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  primary key (household_id, user_id, effective_from)
);
comment on table public.household_shares is
  'Reparto por versión. share_bp en puntos base (10000 = 100%); NULL = acepta la propuesta.';
create index household_shares_user_idx on public.household_shares (user_id);
create trigger household_shares_set_updated_at before update on public.household_shares
  for each row execute function public.set_updated_at();

create table public.household_contributions (
  id                uuid primary key default gen_random_uuid(),
  household_id      uuid not null references public.households (id) on delete cascade,
  user_id           uuid not null default auth.uid() references auth.users (id) on delete cascade,
  amount            bigint not null check (amount > 0),
  date              date not null,
  in_transaction_id uuid not null references public.transactions (id) on delete cascade,
  created_at        timestamptz not null default now(),
  deleted_at        timestamptz
);
comment on table public.household_contributions is
  'Aportes al Hogar: quién, cuánto y cuándo (lo ve todo el Hogar). La salida personal va en contribution_outflows.';
create index household_contributions_household_idx
  on public.household_contributions (household_id, date) where deleted_at is null;
create index household_contributions_user_idx on public.household_contributions (user_id);
create index household_contributions_in_idx on public.household_contributions (in_transaction_id);

-- Enlace privado a la salida personal: solo lo ve quien aportó.
create table public.contribution_outflows (
  contribution_id uuid primary key references public.household_contributions (id) on delete cascade,
  transaction_id  uuid not null references public.transactions (id) on delete cascade,
  user_id         uuid not null default auth.uid() references auth.users (id) on delete cascade
);
create index contribution_outflows_tx_idx on public.contribution_outflows (transaction_id);
create index contribution_outflows_user_idx on public.contribution_outflows (user_id);

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Reglas en la DB
-- ─────────────────────────────────────────────────────────────────────────────

-- El sobre "Aporte al hogar" lo crea la API (kind no se puede insertar desde la app) y no se borra
-- ni cambia de tipo.
create or replace function public.envelopes_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.household_id := old.household_id;
    new.created_at := old.created_at;
    new.kind := old.kind;
    new.linked_household_id := old.linked_household_id;
    if old.kind = 'contribution_out' and new.deleted_at is not null and old.deleted_at is null then
      raise exception 'El sobre de aportes al hogar no se elimina' using errcode = '22023';
    end if;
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

-- Las transacciones de un aporte solo cambian desde la API de aportes (que activa la marca).
create function public.transactions_guard_contribution()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(current_setting('financia.contribution_write', true), '') = 'on' then
    return new;
  end if;
  if exists (
    select 1 from public.household_contributions c
    where c.in_transaction_id = old.id and c.deleted_at is null
  ) or exists (
    select 1 from public.contribution_outflows o
    join public.household_contributions c on c.id = o.contribution_id and c.deleted_at is null
    where o.transaction_id = old.id
  ) then
    raise exception 'Este movimiento es un aporte al Hogar: se anula desde el Hogar' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger transactions_guard_contribution before update on public.transactions
  for each row execute function public.transactions_guard_contribution();

-- Un aporte apunta a un ingreso del mismo monto en una cuenta del Hogar.
create function public.household_contributions_before_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    new.household_id := old.household_id;
    new.user_id := old.user_id;
    new.amount := old.amount;
    new.in_transaction_id := old.in_transaction_id;
    new.created_at := old.created_at;
    return new;
  end if;
  if not exists (
    select 1 from public.transactions t
    join public.accounts a on a.id = t.account_id
    join public.households h on h.id = a.household_id
    where t.id = new.in_transaction_id and t.kind = 'income' and t.amount = new.amount
      and a.household_id = new.household_id and h.kind = 'shared' and t.deleted_at is null
  ) then
    raise exception 'Aporte inválido: falta su ingreso en el Hogar' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger household_contributions_before_write before insert or update on public.household_contributions
  for each row execute function public.household_contributions_before_write();

-- La salida es un gasto propio, del mismo monto, en el sobre de aportes a ese Hogar.
create function public.contribution_outflows_before_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1
    from public.household_contributions c
    join public.transactions t on t.id = new.transaction_id
    join public.envelopes e on e.id = t.envelope_id
    where c.id = new.contribution_id and c.user_id = new.user_id
      and t.kind = 'expense' and t.amount = -c.amount and t.created_by = new.user_id
      and e.kind = 'contribution_out' and e.linked_household_id = c.household_id
  ) then
    raise exception 'Aporte inválido: la salida no calza con el aporte' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger contribution_outflows_before_insert before insert on public.contribution_outflows
  for each row execute function public.contribution_outflows_before_insert();

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Permisos y RLS
-- ─────────────────────────────────────────────────────────────────────────────

revoke all on public.household_shares, public.household_contributions, public.contribution_outflows
  from anon, authenticated;

grant select on public.household_shares to authenticated;
grant insert (household_id, effective_from, share_bp) on public.household_shares to authenticated;
grant update (share_bp) on public.household_shares to authenticated;
grant select on public.household_contributions to authenticated;
grant insert (household_id, amount, date, in_transaction_id) on public.household_contributions to authenticated;
grant update (deleted_at) on public.household_contributions to authenticated;
grant select on public.contribution_outflows to authenticated;
grant insert (contribution_id, transaction_id) on public.contribution_outflows to authenticated;

alter table public.household_shares enable row level security;
alter table public.household_contributions enable row level security;
alter table public.contribution_outflows enable row level security;

create policy household_shares_select on public.household_shares
  for select to authenticated using (public.is_household_member(household_id));
create policy household_shares_insert on public.household_shares
  for insert to authenticated
  with check (user_id = (select auth.uid()) and public.is_household_member(household_id));
create policy household_shares_update on public.household_shares
  for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and public.is_household_member(household_id));

create policy household_contributions_select on public.household_contributions
  for select to authenticated using (public.is_household_member(household_id));
create policy household_contributions_insert on public.household_contributions
  for insert to authenticated
  with check (user_id = (select auth.uid()) and public.is_household_member(household_id));
create policy household_contributions_update on public.household_contributions
  for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

create policy contribution_outflows_select on public.contribution_outflows
  for select to authenticated using (user_id = (select auth.uid()));
create policy contribution_outflows_insert on public.contribution_outflows
  for insert to authenticated with check (user_id = (select auth.uid()));

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Cálculo del reparto (definer: lee sueldos, pero solo devuelve porcentajes y montos)
-- ─────────────────────────────────────────────────────────────────────────────

-- Lo que el Hogar exige en el mes: lo asignado a sus sobres de gasto fijo. Solo para sus miembros.
create function public.household_requirement(p_household_id uuid, p_month text)
returns bigint
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_household_member(p_household_id) then
    raise exception 'No perteneces a este hogar' using errcode = '42501';
  end if;
  return (
    select coalesce(sum(b.budgeted), 0)::bigint
    from api.budget(p_household_id, p_month) b
    where b.is_mandatory
  );
end;
$$;

-- Reparto del mes por miembro activo: % (puntos base), si es fijo y cuánto le toca (CLP).
-- La propuesta reparte lo no fijado en proporción al sueldo vigente ese mes; si a alguien le falta
-- el sueldo, en partes iguales. Lo que sobra del redondeo (puntos y pesos) va a quien tiene más %.
create function public.household_split(p_household_id uuid, p_month text)
returns table (user_id uuid, share_bp int, is_custom boolean, required bigint)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_household_member(p_household_id) then
    raise exception 'No perteneces a este hogar' using errcode = '42501';
  end if;
  perform public.month_start(p_month);

  return query
  with total as (
    select public.household_requirement(p_household_id, p_month) as v
  ),
  m as (
    select
      hm.user_id as uid,
      hm.joined_at,
      (select s.share_bp from public.household_shares s
       where s.household_id = p_household_id and s.user_id = hm.user_id and s.effective_from <= p_month
       order by s.effective_from desc limit 1) as custom_bp,
      (select us.amount from public.user_salaries us
       where us.user_id = hm.user_id and us.effective_from <= p_month
       order by us.effective_from desc limit 1) as salary
    from public.household_members hm
    where hm.household_id = p_household_id and hm.left_at is null
  ),
  agg as (
    select
      greatest(10000 - coalesce(sum(m.custom_bp), 0), 0)::int as free_bp,
      count(*) filter (where m.custom_bp is null)::int as n,
      coalesce(sum(m.salary) filter (where m.custom_bp is null), 0) as sal_sum,
      coalesce(bool_or(m.salary is null) filter (where m.custom_bp is null), false) as missing
    from m
  ),
  base as (
    select
      m.*,
      coalesce(m.custom_bp, case
        when a.n = 0 then 0
        when a.missing or a.sal_sum = 0 then floor(a.free_bp::numeric / a.n)::int
        else floor(a.free_bp * m.salary / a.sal_sum)::int
      end) as bp0,
      a.free_bp
    from m cross join agg a
  ),
  ranked as (
    select b.*, row_number() over (order by (b.custom_bp is null) desc, b.bp0 desc, b.joined_at, b.uid) as rn_s
    from base b
  ),
  shares as (
    select
      r.uid, r.joined_at, r.custom_bp,
      r.bp0 + case
        when r.custom_bp is null and r.rn_s = 1
          then r.free_bp - (select coalesce(sum(x.bp0), 0) from base x where x.custom_bp is null)::int
        else 0
      end as bp
    from ranked r
  ),
  req as (
    select
      sh.*,
      floor(t.v * sh.bp / 10000.0)::bigint as r0,
      row_number() over (order by sh.bp desc, sh.joined_at, sh.uid) as rn,
      t.v as total_v
    from shares sh cross join total t
  )
  select
    q.uid,
    q.bp::int,
    q.custom_bp is not null,
    q.r0 + case
      when q.rn = 1 then
        floor(q.total_v * (select sum(z.bp) from req z) / 10000.0)::bigint - (select sum(z.r0) from req z)::bigint
      else 0
    end
  from req q
  order by q.joined_at, q.uid;
end;
$$;

-- Lo que le toca a quien llama en el Hogar ese mes (para su sobre "Aporte al hogar").
create function public.my_required_contribution(p_household_id uuid, p_month text)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select s.required from public.household_split(p_household_id, p_month) s
  where s.user_id = (select auth.uid());
$$;

-- Sobre personal "Aporte al hogar" (y su grupo "Hogar") de quien llama para ese Hogar.
create function public.ensure_contribution_envelope(p_personal_id uuid, p_household_id uuid)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_group uuid;
  v_id uuid;
begin
  if not public.is_household_member(p_personal_id) or not public.is_household_member(p_household_id) then
    raise exception 'No perteneces a este espacio' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('public.ensure_contribution_envelope:' || p_personal_id::text, 0));
  select e.id into v_id from public.envelopes e
  where e.household_id = p_personal_id and e.kind = 'contribution_out'
    and e.linked_household_id = p_household_id and e.deleted_at is null;
  if v_id is not null then
    return v_id;
  end if;
  select g.id into v_group from public.envelope_groups g
  where g.household_id = p_personal_id and g.deleted_at is null and lower(g.name) = 'hogar';
  if v_group is null then
    insert into public.envelope_groups (household_id, name, sort_order)
    values (p_personal_id, 'Hogar', -1)
    returning id into v_group;
  end if;
  insert into public.envelopes (household_id, group_id, name, kind, linked_household_id, sort_order)
  values (p_personal_id, v_group, 'Aporte al hogar', 'contribution_out', p_household_id, 0)
  returning id into v_id;
  return v_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. Presupuesto: el asignado de "Aporte al hogar" es lo que te toca ese mes
-- ─────────────────────────────────────────────────────────────────────────────

-- Presupuesto del mes (capa 5: "Aporte al hogar" planifica lo que te toca). Por sobre, el plan vigente, lo asignado (en CLP), lo gastado y lo disponible.
create or replace function api.budget(p_space_id uuid, p_month text default null)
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
      case
        when e.kind = 'contribution_out' then public.my_required_contribution(e.linked_household_id, m.month)
        else public.to_clp(p.amount, p.currency, m.month)
      end as planned,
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

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. API de aportes
-- ─────────────────────────────────────────────────────────────────────────────

-- Espacio Personal de quien llama.
create function public.my_personal_space()
returns uuid
language sql
stable
set search_path = ''
as $$
  select h.id from public.household_members m
  join public.households h on h.id = m.household_id
  where m.user_id = (select auth.uid()) and m.left_at is null and h.kind = 'personal' and h.deleted_at is null
  limit 1;
$$;

-- El mes del Hogar: lo que exige, el % y lo que le toca a cada uno, y cuánto lleva aportado.
create function api.household_month(p_space_id uuid, p_month text default null)
returns table (
  user_id uuid, display_name text, share_bp int, is_custom boolean, required bigint,
  contributed bigint, is_me boolean, total_required bigint, shares_ok boolean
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
begin
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Los aportes son del Hogar' using errcode = '22023';
  end if;
  return query
  with s as (select * from public.household_split(p_space_id, v_month))
  select
    s.user_id, p.display_name, s.share_bp, s.is_custom, s.required,
    coalesce((
      select sum(c.amount) from public.household_contributions c
      where c.household_id = p_space_id and c.user_id = s.user_id and c.deleted_at is null
        and c.date >= v_d0 and c.date < (v_d0 + interval '1 month')::date
    ), 0)::bigint,
    s.user_id = (select auth.uid()),
    public.household_requirement(p_space_id, v_month),
    (select sum(x.share_bp) from s x) = 10000
  from s
  left join public.profiles p on p.id = s.user_id;
end;
$$;

-- Fijar mi % desde un mes (NULL = aceptar la propuesta). Los % fijos no pueden pasar de 100%.
create function api.set_my_share(p_space_id uuid, p_share_bp int, p_from_month text default null)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_month text := coalesce(p_from_month, public.current_month());
  v_others int;
begin
  perform public.month_start(v_month);
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) or not public.is_household_member(p_space_id) then
    raise exception 'No perteneces a este hogar' using errcode = '42501';
  end if;
  if p_share_bp is not null and p_share_bp not between 0 and 10000 then
    raise exception 'El porcentaje va entre 0 y 100' using errcode = '22023';
  end if;
  if p_share_bp is not null then
    select coalesce(sum(x.share_bp), 0) into v_others
    from public.household_split(p_space_id, v_month) x
    where x.is_custom and x.user_id <> (select auth.uid());
    if v_others + p_share_bp > 10000 then
      raise exception 'Con los porcentajes fijos de los demás, el tuyo puede ser hasta %', round((10000 - v_others) / 100.0, 2)
        using errcode = '22023';
    end if;
  end if;
  insert into public.household_shares (household_id, effective_from, share_bp)
  values (p_space_id, v_month, p_share_bp)
  on conflict (household_id, user_id, effective_from) do update set share_bp = excluded.share_bp;
end;
$$;

-- Aportar: gasto en una cuenta personal (sin cuenta = el dinero sin cuenta del Personal) e
-- ingreso en una cuenta del Hogar (sin cuenta = el del Hogar), unidos por el aporte.
create function api.record_contribution(
  p_household_id uuid,
  p_amount bigint,
  p_from_account_id uuid default null,
  p_to_account_id uuid default null,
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
  v_personal uuid := public.my_personal_space();
  v_from uuid;
  v_to uuid;
  v_envelope uuid;
  v_date date := coalesce(p_date, public.today_cl());
  v_out uuid;
  v_in uuid;
  v_id uuid;
begin
  if not exists (
    select 1 from public.households h where h.id = p_household_id and h.kind = 'shared' and h.deleted_at is null
  ) or not public.is_household_member(p_household_id) then
    raise exception 'No perteneces a este hogar' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero' using errcode = '22023';
  end if;
  v_from := coalesce(p_from_account_id, public.unassigned_account(v_personal));
  v_to := coalesce(p_to_account_id, public.unassigned_account(p_household_id));
  if public.account_space(v_from) <> v_personal then
    raise exception 'El aporte sale de una cuenta personal' using errcode = '22023';
  end if;
  if public.account_space(v_to) <> p_household_id then
    raise exception 'El aporte llega a una cuenta del Hogar' using errcode = '22023';
  end if;
  if exists (select 1 from public.accounts a where a.id in (v_from, v_to) and a.closed_at is not null) then
    raise exception 'La cuenta está archivada' using errcode = '22023';
  end if;
  v_envelope := public.ensure_contribution_envelope(v_personal, p_household_id);

  perform set_config('financia.contribution_write', 'on', true);
  insert into public.transactions (account_id, envelope_id, kind, amount, date, notes)
  values (v_from, v_envelope, 'expense', -p_amount, v_date, coalesce(nullif(btrim(p_notes), ''), 'Aporte al hogar'))
  returning id into v_out;
  insert into public.transactions (account_id, kind, amount, date, notes)
  values (v_to, 'income', p_amount, v_date, coalesce(nullif(btrim(p_notes), ''), 'Aporte al hogar'))
  returning id into v_in;
  insert into public.household_contributions (household_id, amount, date, in_transaction_id)
  values (p_household_id, p_amount, v_date, v_in)
  returning id into v_id;
  insert into public.contribution_outflows (contribution_id, transaction_id) values (v_id, v_out);
  perform set_config('financia.contribution_write', 'off', true);
  return v_id;
end;
$$;

-- Anular mi aporte: se borran sus dos transacciones.
create function api.reverse_contribution(p_id uuid)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_in uuid;
  v_out uuid;
begin
  select c.in_transaction_id into v_in from public.household_contributions c
  where c.id = p_id and c.deleted_at is null and c.user_id = (select auth.uid());
  if v_in is null then
    raise exception 'Solo puedes anular tus propios aportes' using errcode = '42501';
  end if;
  select o.transaction_id into v_out from public.contribution_outflows o where o.contribution_id = p_id;
  perform set_config('financia.contribution_write', 'on', true);
  update public.household_contributions c set deleted_at = now() where c.id = p_id;
  update public.transactions t set deleted_at = now() where t.id in (v_in, v_out) and t.deleted_at is null;
  perform set_config('financia.contribution_write', 'off', true);
end;
$$;

-- Aportes del Hogar (todos ven quién y cuánto; la cuenta de origen solo en los propios).
create function api.contributions(p_household_id uuid, p_month text default null)
returns table (
  id uuid, date date, amount bigint, user_id uuid, user_name text, from_account_name text,
  to_account_name text, is_mine boolean
)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    c.id, c.date, c.amount, c.user_id, p.display_name,
    (select a.name from public.contribution_outflows o
     join public.transactions t on t.id = o.transaction_id
     join public.accounts a on a.id = t.account_id
     where o.contribution_id = c.id),
    ta.name,
    c.user_id = (select auth.uid())
  from public.household_contributions c
  left join public.profiles p on p.id = c.user_id
  left join public.transactions ti on ti.id = c.in_transaction_id
  left join public.accounts ta on ta.id = ti.account_id
  where c.household_id = p_household_id and c.deleted_at is null
    and (p_month is null or (
      c.date >= public.month_start(p_month) and c.date < (public.month_start(p_month) + interval '1 month')::date
    ))
  order by c.date desc, c.created_at desc;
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
grant execute on function public.household_requirement(uuid, text) to authenticated;
grant execute on function public.household_split(uuid, text) to authenticated;
grant execute on function public.my_required_contribution(uuid, text) to authenticated;
grant execute on function public.ensure_contribution_envelope(uuid, uuid) to authenticated;
grant execute on function public.my_personal_space() to authenticated;

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
