-- Finan-037: repartir el saldo de una cuenta de ahorro entre varias metas.
-- Antes, cada meta ligada a una cuenta sumaba el saldo completo de esa cuenta: con dos metas en la
-- misma cuenta, el dinero se contaba dos veces. Ahora el saldo se reparte:
--   * cada meta tiene un monto asignado de la cuenta (apartados en esa cuenta: goal_contributions
--     con account_id = la cuenta ligada; no hay tablas nuevas);
--   * una meta por cuenta puede "recibir el resto" (goals.takes_remainder): lo que nadie asignó.
--     Así una cuenta con una sola meta funciona igual que antes;
--   * lo que no es de nadie es "sin asignar".

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Columna y datos existentes
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.goals add column takes_remainder boolean not null default false;
comment on column public.goals.takes_remainder is
  'La meta recibe lo que nadie asignó de su cuenta ligada (máximo una por cuenta).';

-- Las metas ya ligadas: la más antigua de cada cuenta recibe el resto (lo que ya veían).
update public.goals g set takes_remainder = true
where g.id in (
  select distinct on (x.account_id) x.id
  from public.goals x
  where x.account_id is not null and x.deleted_at is null
  order by x.account_id, x.created_at, x.id
);

create unique index goals_one_remainder_per_account
  on public.goals (account_id) where takes_remainder and deleted_at is null;

grant update (takes_remainder) on public.goals to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Al ligar una meta a una cuenta sin meta "del resto", esta pasa a recibir el resto
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function public.goals_before_write()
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

  if new.account_id is null or new.deleted_at is not null then
    new.takes_remainder := false;
  elsif tg_op = 'INSERT' or new.account_id is distinct from old.account_id then
    new.takes_remainder := not exists (
      select 1 from public.goals g
      where g.account_id = new.account_id and g.takes_remainder and g.deleted_at is null and g.id <> new.id
    );
  end if;
  return new;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Lo que lleva una meta
-- ─────────────────────────────────────────────────────────────────────────────

-- Sin cuenta: la suma de sus apartados. Con cuenta: lo asignado en esa cuenta (o, si recibe el
-- resto, el saldo menos lo asignado a las demás metas de la cuenta), más sus apartados en otras.
create or replace function public.goal_saved(p_goal_id uuid, p_at date)
returns bigint
language sql
stable
set search_path = ''
as $$
  with g as (
    select x.account_id, x.takes_remainder from public.goals x where x.id = p_goal_id
  ),
  own as (
    select
      coalesce(sum(c.amount) filter (where c.account_id is not distinct from (select account_id from g)), 0) as allocated,
      coalesce(sum(c.amount) filter (where c.account_id is distinct from (select account_id from g)), 0) as elsewhere
    from public.goal_contributions c
    where c.goal_id = p_goal_id and c.deleted_at is null and c.date <= p_at
  ),
  account as (
    select coalesce(sum(t.amount), 0) as balance
    from public.transactions t
    where t.account_id = (select account_id from g) and t.deleted_at is null and t.date <= p_at
  ),
  others as (
    select coalesce(sum(c.amount), 0) as allocated
    from public.goal_contributions c
    join public.goals o on o.id = c.goal_id and o.deleted_at is null and not o.takes_remainder
    where o.account_id = (select account_id from g) and o.id <> p_goal_id
      and c.account_id = o.account_id and c.deleted_at is null and c.date <= p_at
  )
  select (
    case
      when (select account_id from g) is null then (select allocated + elsewhere from own)
      when (select takes_remainder from g)
        then greatest((select balance from account) - (select allocated from others), 0) + (select elsewhere from own)
      else (select allocated + elsewhere from own)
    end
  )::bigint;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. API
-- ─────────────────────────────────────────────────────────────────────────────

-- Reparto de las cuentas del espacio: cada meta ligada con lo asignado en su cuenta.
create function api.goal_allocations(p_space_id uuid)
returns table (account_id uuid, goal_id uuid, goal_name text, takes_remainder boolean, allocated bigint)
language sql
stable
security invoker
set search_path = ''
as $$
  select
    g.account_id, g.id, g.name, g.takes_remainder,
    coalesce((
      select sum(c.amount) from public.goal_contributions c
      where c.goal_id = g.id and c.account_id = g.account_id and c.deleted_at is null
    ), 0)::bigint
  from public.goals g
  join public.accounts a on a.id = g.account_id and a.deleted_at is null
  where g.household_id = p_space_id and g.deleted_at is null
  order by g.account_id, g.takes_remainder desc, g.created_at, g.id;
$$;

-- Saldo de hoy de una cuenta.
create function public.account_balance(p_account_id uuid)
returns bigint
language sql
stable
set search_path = ''
as $$
  select coalesce(sum(t.amount), 0)::bigint
  from public.transactions t where t.account_id = p_account_id and t.deleted_at is null;
$$;

-- Fija el reparto de una cuenta de una vez: p_allocations = {"<goal_id>": monto, …} para las metas
-- que no reciben el resto, y p_remainder_goal_id la que recibe el resto (o null: queda sin asignar).
-- Lo asignado no puede pasar del saldo.
create function api.allocate_account(p_account_id uuid, p_allocations jsonb, p_remainder_goal_id uuid default null)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_balance bigint;
  v_total bigint := 0;
  r record;
  v_target bigint;
  v_current bigint;
begin
  if not exists (select 1 from public.accounts a where a.id = p_account_id and a.deleted_at is null) then
    raise exception 'La cuenta no existe' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('api.allocate_account:' || p_account_id::text, 0));
  if p_remainder_goal_id is not null and not exists (
    select 1 from public.goals g where g.id = p_remainder_goal_id and g.account_id = p_account_id and g.deleted_at is null
  ) then
    raise exception 'Esa meta no está ligada a esta cuenta' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_object_keys(coalesce(p_allocations, '{}'::jsonb)) as k
    where not exists (
      select 1 from public.goals g where g.id::text = k and g.account_id = p_account_id and g.deleted_at is null
    )
  ) then
    raise exception 'Alguna meta no está ligada a esta cuenta' using errcode = '22023';
  end if;

  -- Primero se suelta la meta del resto actual (índice único), después se marca la nueva.
  update public.goals g set takes_remainder = false
  where g.account_id = p_account_id and g.takes_remainder and g.id is distinct from p_remainder_goal_id;
  if p_remainder_goal_id is not null then
    update public.goals g set takes_remainder = true where g.id = p_remainder_goal_id and not g.takes_remainder;
  end if;

  for r in
    select g.id from public.goals g
    where g.account_id = p_account_id and g.deleted_at is null and g.id is distinct from p_remainder_goal_id
  loop
    v_target := coalesce((p_allocations ->> r.id::text)::bigint, null);
    select coalesce(sum(c.amount), 0) into v_current
    from public.goal_contributions c
    where c.goal_id = r.id and c.account_id = p_account_id and c.deleted_at is null;
    if v_target is null then
      v_target := v_current;
    elsif v_target < 0 then
      raise exception 'Un monto asignado no puede ser negativo' using errcode = '22023';
    end if;
    if v_target <> v_current then
      insert into public.goal_contributions (goal_id, account_id, amount, date, notes)
      values (r.id, p_account_id, v_target - v_current, public.today_cl(), 'Reparto de la cuenta');
    end if;
    v_total := v_total + v_target;
  end loop;

  v_balance := public.account_balance(p_account_id);
  if v_total > greatest(v_balance, 0) then
    raise exception 'Asignaste más de lo que hay en la cuenta (%)', v_balance using errcode = '22023';
  end if;
end;
$$;

-- Depositar en la cuenta de una meta o retirar de ella (D-041), con la transferencia y, si la meta
-- no recibe el resto, su asignación en la misma operación.
create function api.goal_transfer(
  p_goal_id uuid,
  p_amount bigint,
  p_other_account_id uuid default null,
  p_date date default null,
  p_withdraw boolean default false
)
returns uuid
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_goal public.goals;
  v_space uuid;
  v_allocated bigint;
  v_id uuid;
begin
  select g.* into v_goal from public.goals g where g.id = p_goal_id and g.deleted_at is null;
  if v_goal.id is null then
    raise exception 'La meta no existe' using errcode = '42501';
  end if;
  if v_goal.account_id is null then
    raise exception 'La meta no tiene una cuenta ligada' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'El monto debe ser mayor que cero' using errcode = '22023';
  end if;
  select a.household_id into v_space from public.accounts a where a.id = v_goal.account_id;

  if p_withdraw and not v_goal.takes_remainder then
    select coalesce(sum(c.amount), 0) into v_allocated
    from public.goal_contributions c
    where c.goal_id = p_goal_id and c.account_id = v_goal.account_id and c.deleted_at is null;
    if p_amount > v_allocated then
      raise exception 'Solo puedes retirar hasta lo asignado a esta meta (%)', v_allocated using errcode = '22023';
    end if;
  end if;

  v_id := api.create_transfer(
    p_amount,
    case when p_withdraw then v_goal.account_id else p_other_account_id end,
    case when p_withdraw then p_other_account_id else v_goal.account_id end,
    v_space,
    p_date,
    case when p_withdraw then 'Retiro: ' else 'Ahorro: ' end || v_goal.name
  );

  if not v_goal.takes_remainder then
    insert into public.goal_contributions (goal_id, account_id, amount, date, notes)
    values (
      p_goal_id, v_goal.account_id, case when p_withdraw then -p_amount else p_amount end,
      coalesce(p_date, public.today_cl()), case when p_withdraw then 'Retiro' else 'Depósito' end
    );
  end if;
  return v_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. Permisos de funciones
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on function public.account_balance(uuid) from public, anon;
grant execute on function public.account_balance(uuid) to authenticated;
revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
