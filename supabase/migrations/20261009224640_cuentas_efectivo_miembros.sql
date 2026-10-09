-- Issue #5 (ajustes del PM) — Efectivo sin institución y miembros de un espacio para elegir titular.
-- 1. Cuentas de tipo cash: institución y nombre libre son opcionales; sin ninguno se muestran como
--    "Efectivo". El resto de los tipos sigue exigiendo uno de los dos.
-- 2. api.space_members(p_space_id): miembros del espacio (0 filas si quien llama no es miembro, por RLS).
-- El saldo inicial puede ser negativo (tarjetas y sobregiros): no tiene restricción de signo.

-- ─────────────────────────────────────────────────────────────────────────────
-- Efectivo sin institución
-- ─────────────────────────────────────────────────────────────────────────────

alter table public.accounts drop constraint accounts_institution_or_bank;
alter table public.accounts
  add constraint accounts_institution_or_bank
  check (type = 'cash' or institution_id is not null or bank is not null);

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

  -- Institución: del catálogo (activa) o nombre libre; en efectivo, ambos son opcionales.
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
    if new.bank is null and new.type <> 'cash' then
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

  -- Saldo inicial: obligatorio; puede ser negativo (tarjetas, sobregiros).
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

-- Misma firma; institution_name cae en 'Efectivo' para cuentas cash sin institución.
create or replace function api.accounts(p_space_id uuid, p_include_archived boolean default false)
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
    coalesce(i.name, a.bank, case when a.type = 'cash' then 'Efectivo' end),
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

-- ─────────────────────────────────────────────────────────────────────────────
-- api.space_members(p_space_id): para el selector de titular
-- ─────────────────────────────────────────────────────────────────────────────

create function api.space_members(p_space_id uuid)
returns table (user_id uuid, display_name text, avatar_url text, role text)
language sql
stable
security invoker
set search_path = ''
as $$
  select m.user_id, p.display_name, p.avatar_url, m.role
  from public.household_members m
  left join public.profiles p on p.id = m.user_id
  where m.household_id = p_space_id
  order by (m.role = 'owner') desc, m.joined_at, m.user_id;
$$;
comment on function api.space_members(uuid) is
  'Miembros de un espacio (owner primero). Si quien llama no es miembro, 0 filas (RLS), igual que api.accounts.';

revoke execute on function api.space_members(uuid) from public, anon;
grant execute on function api.space_members(uuid) to authenticated;
