-- Fix sobre capa 5 (QA de Gonzalo): eliminar sobres con gastos y ver el sobre de aportes.
-- Al eliminar un sobre con movimientos se elige qué pasa con ellos: pasan a otro sobre, quedan sin
-- sobre (para clasificar) o se eliminan con él. El presupuesto marca el sobre "Aporte al hogar" y
-- cuenta los movimientos de cada sobre (para preguntar antes de eliminar).

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Presupuesto: sobre de aportes y cantidad de movimientos
-- ─────────────────────────────────────────────────────────────────────────────

drop function api.budget(uuid, text);
create function api.budget(p_space_id uuid, p_month text default null)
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
    select
      coalesce(p_month, public.current_month()) as month,
      public.month_start(coalesce(p_month, public.current_month())) as d0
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
        select -sum(t.amount) from public.transactions t
        where t.envelope_id = e.id and t.kind = 'expense' and t.deleted_at is null
          and t.date >= m.d0 and t.date < (m.d0 + interval '1 month')::date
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

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Eliminar un sobre decidiendo qué pasa con sus movimientos
-- ─────────────────────────────────────────────────────────────────────────────

-- p_movements: null (el sobre no tiene movimientos), 'move' (a p_move_to), 'unassign' (quedan sin
-- sobre) o 'delete' (se eliminan con el sobre; cambian los saldos de sus cuentas).
drop function api.delete_envelope(uuid);
create function api.delete_envelope(
  p_envelope_id uuid,
  p_movements text default null,
  p_move_to uuid default null
)
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_env public.envelopes;
  v_count int;
begin
  select e.* into v_env from public.envelopes e where e.id = p_envelope_id and e.deleted_at is null;
  if v_env.id is null then
    raise exception 'El sobre no existe' using errcode = '42501';
  end if;
  if v_env.kind = 'contribution_out' then
    raise exception 'El sobre de aportes al hogar no se elimina' using errcode = '22023';
  end if;
  if p_movements is not null and p_movements not in ('move', 'unassign', 'delete') then
    raise exception 'Opción inválida' using errcode = '22023';
  end if;

  select count(*)::int into v_count from public.transactions t
  where t.envelope_id = p_envelope_id and t.deleted_at is null;
  if v_count > 0 and p_movements is null then
    raise exception 'El sobre tiene % movimiento(s): elige qué hacer con ellos', v_count using errcode = 'P0001';
  end if;

  if v_count > 0 and p_movements = 'move' then
    if p_move_to is null or p_move_to = p_envelope_id or not exists (
      select 1 from public.envelopes e
      where e.id = p_move_to and e.household_id = v_env.household_id and e.deleted_at is null
        and e.kind = 'regular'
    ) then
      raise exception 'Elige otro sobre de este espacio' using errcode = '22023';
    end if;
    update public.transactions t set envelope_id = p_move_to
    where t.envelope_id = p_envelope_id and t.deleted_at is null;
  elsif v_count > 0 and p_movements = 'unassign' then
    update public.transactions t set envelope_id = null
    where t.envelope_id = p_envelope_id and t.deleted_at is null;
  elsif v_count > 0 and p_movements = 'delete' then
    update public.transactions t set deleted_at = now()
    where t.envelope_id = p_envelope_id and t.deleted_at is null;
  end if;

  update public.envelopes e set deleted_at = now() where e.id = p_envelope_id;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Permisos de funciones
-- ─────────────────────────────────────────────────────────────────────────────

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
