-- Capa 1 — En las funciones invoker, el permiso se verifica antes que el tipo de espacio: a quien
-- no es miembro la RLS le oculta el hogar, y debe recibir 42501 (sin permiso), no 22023.

create or replace function api.update_household(p_space_id uuid, p_name text)
returns table (id uuid, name text, kind text, role text, member_count int, created_at timestamptz)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_name text := btrim(p_name);
begin
  if not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede renombrar el hogar' using errcode = '42501';
  end if;
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;
  if v_name is null or char_length(v_name) not between 1 and 80 then
    raise exception 'El nombre del hogar debe tener entre 1 y 80 caracteres' using errcode = '22023';
  end if;

  update public.households h set name = v_name where h.id = p_space_id;
  return query select s.* from api.my_spaces() s where s.id = p_space_id;
end;
$$;

create or replace function api.create_invite(p_space_id uuid)
returns table (invite_id uuid, token text, expires_at timestamptz)
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_token text;
  v_id uuid;
  v_expires timestamptz;
begin
  if not public.is_household_owner(p_space_id) then
    raise exception 'Solo el owner puede invitar' using errcode = '42501';
  end if;
  if not exists (
    select 1 from public.households h where h.id = p_space_id and h.kind = 'shared' and h.deleted_at is null
  ) then
    raise exception 'Esta acción solo aplica a un hogar' using errcode = '22023';
  end if;

  -- 64 caracteres hex de gen_random_uuid (generador criptográfico).
  v_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');

  insert into public.household_invites (household_id, token_hash)
  values (p_space_id, encode(sha256(convert_to(v_token, 'UTF8')), 'hex'))
  returning household_invites.id, household_invites.expires_at into v_id, v_expires;

  return query select v_id, v_token, v_expires;
end;
$$;
