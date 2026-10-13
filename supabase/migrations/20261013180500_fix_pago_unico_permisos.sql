-- Los sobres tienen permisos por columna: la marca de pago único se puede escribir al crear y editar.
grant insert (pays_once) on public.envelopes to authenticated;
grant update (pays_once) on public.envelopes to authenticated;
