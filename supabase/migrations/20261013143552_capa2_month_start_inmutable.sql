-- Capa 2 — month_start con make_date (inmutable); to_date depende de la configuración de sesión.
create or replace function public.month_start(p_month text)
returns date
language plpgsql
immutable
set search_path = ''
as $$
begin
  if p_month is null or p_month !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' then
    raise exception 'Mes inválido (formato AAAA-MM)' using errcode = '22023';
  end if;
  return make_date(substr(p_month, 1, 4)::int, substr(p_month, 6, 2)::int, 1);
end;
$$;
