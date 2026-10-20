# Finan-036 — Ordenar sobres y grupos a voluntad

| Campo | Valor |
|---|---|
| **Estado** | en validación (Gonzalo) |
| **Tipo** | feat |
| **Complejidad** | 2 de 7 |
| **Creado** | 2026-10-19 |
| **Iniciado** | 2026-10-19 |
| **Cerrado** | — |
| **Depende de** | — |

## Descripción

Hoy los sobres quedan en el orden en que se crearon. La persona quiere darles su propio orden (por ejemplo, lo que más usa arriba).

## Propuesta

- **Modo "Ordenar"** en Presupuesto: cada sobre muestra una manilla para arrastrarlo y flechas ↑ ↓. Las flechas sirven en el iPhone sin arrastrar y con lector de pantalla.
- Un sobre también se puede **mover a otro grupo** desde el mismo modo.
- **Los grupos también se ordenan**, con el mismo mecanismo.
- El orden se usa en todas partes: Presupuesto, los chips al registrar un gasto y los filtros de Movimientos.
- El orden es del espacio: en el Hogar lo comparten los dos.

## 1. Tabla

Ya existe: `envelopes.sort_order` y `envelope_groups.sort_order`. No hay tablas nuevas.

## 2. Consumo desde el backend

- `api.reorder_envelopes(p_group_id, p_envelope_ids uuid[])`: fija el orden de un grupo de una vez y también recibe sobres que llegan desde otro grupo.
- `api.reorder_envelope_groups(p_space_id, p_group_ids uuid[])`.
- Las dos validan que todos los ids sean del espacio.

## 3. Interfaz de usuario

Botón "Ordenar" en Presupuesto. En ese modo las filas no navegan, y al terminar se toca "Listo".

## Criterios de aceptación

- [ ] El orden elegido se mantiene al recargar y se ve igual en el registro de gastos.
- [ ] Mover un sobre a otro grupo conserva sus gastos y su plan.
- [ ] Nadie de otro espacio puede reordenar (prueba de aislamiento).
- [ ] Tests pasan.

## Preguntas para Gonzalo

1. ¿Te sirve arrastrar más las flechas, o prefieres solo uno de los dos?

## Resultado

- Decisión de Gonzalo: sin modo ni botón; mantener apretado (dedo o mouse, 300 ms) y arrastrar, también a otro grupo. Tocar sigue abriendo el sobre.
- Qué se hizo: `api.reorder_envelopes`, `useReorderEnvelopes` (optimista) y `EnvelopeBoard` (dnd-kit). Ajuste del QA: los grupos también se mueven manteniendo apretado su nombre (`api.reorder_envelope_groups`).
