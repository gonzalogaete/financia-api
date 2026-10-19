-- Finan-036: ordenar sobres a voluntad (mantener apretado y arrastrar). Sin tablas nuevas: usa
-- envelopes.sort_order y group_id. Una llamada fija el orden completo de un grupo; un sobre que
-- llega desde otro grupo se mueve a este.

create function api.reorder_envelopes(p_group_id uuid, p_envelope_ids uuid[])
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_space uuid;
  v_count int;
begin
  select g.household_id into v_space
  from public.envelope_groups g where g.id = p_group_id and g.deleted_at is null;
  if v_space is null then
    raise exception 'El grupo no existe' using errcode = '42501';
  end if;
  if p_envelope_ids is null or cardinality(p_envelope_ids) = 0 then
    return;
  end if;
  if cardinality(p_envelope_ids) <> (select count(distinct x) from unnest(p_envelope_ids) as x) then
    raise exception 'Hay sobres repetidos' using errcode = '22023';
  end if;

  select count(*)::int into v_count
  from public.envelopes e
  where e.id = any (p_envelope_ids) and e.household_id = v_space and e.deleted_at is null;
  if v_count <> cardinality(p_envelope_ids) then
    raise exception 'Algún sobre no es de este espacio' using errcode = '42501';
  end if;

  update public.envelopes e
  set group_id = p_group_id, sort_order = (o.ord - 1)::int
  from unnest(p_envelope_ids) with ordinality as o(id, ord)
  where e.id = o.id and (e.group_id is distinct from p_group_id or e.sort_order <> o.ord - 1);
end;
$$;

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
