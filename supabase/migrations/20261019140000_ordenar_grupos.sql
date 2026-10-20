-- Finan-036 (QA): ordenar también los grupos de sobres (mantener apretado el título y arrastrar).
-- Sin tablas nuevas: usa envelope_groups.sort_order. Una llamada fija el orden completo del espacio.

create function api.reorder_envelope_groups(p_space_id uuid, p_group_ids uuid[])
returns void
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_count int;
begin
  if p_group_ids is null or cardinality(p_group_ids) = 0 then
    return;
  end if;
  if cardinality(p_group_ids) <> (select count(distinct x) from unnest(p_group_ids) as x) then
    raise exception 'Hay grupos repetidos' using errcode = '22023';
  end if;

  select count(*)::int into v_count
  from public.envelope_groups g
  where g.id = any (p_group_ids) and g.household_id = p_space_id and g.deleted_at is null;
  if v_count <> cardinality(p_group_ids) then
    raise exception 'Algún grupo no es de este espacio' using errcode = '42501';
  end if;

  update public.envelope_groups g
  set sort_order = (o.ord - 1)::int
  from unnest(p_group_ids) with ordinality as o(id, ord)
  where g.id = o.id and g.sort_order <> o.ord - 1;
end;
$$;

revoke execute on all functions in schema api from public, anon;
grant execute on all functions in schema api to authenticated;
