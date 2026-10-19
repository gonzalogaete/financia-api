# Finan-035 — Textos largos no descuadran gráficos ni tarjetas en el celular

| Campo | Valor |
|---|---|
| **Estado** | en validación (Gonzalo) |
| **Tipo** | fix |
| **Complejidad** | 1 de 7 (la más simple) |
| **Creado** | 2026-10-19 |
| **Iniciado** | 2026-10-19 |
| **Cerrado** | — |
| **Depende de** | — |

## Descripción

En el Home, cuando el nombre de un sobre es largo, la leyenda de la dona "¿En qué se fue este mes?" empuja los montos y descuadra la tarjeta. Se corrige la dona y se revisa toda la app a 360 px de ancho buscando el mismo problema.

## Propuesta

- **Causa:** en la leyenda de `DistributionDonut`, el nombre crece sin límite (`flex-1` sin `min-w-0`) y los montos no se encogen.
- **Dona:** bajo 400 px, la leyenda pasa debajo de la dona. El nombre ocupa hasta 2 líneas y después se corta con "…"; el monto y el % siempre quedan alineados a la derecha.
- **Revisión a 360 px:** filas de sobres, títulos de movimientos, tarjetas de metas, aportes, barras de 6 meses, montos grandes (más de $10.000.000) y los diálogos.
- **Regla común:** todo texto variable con `min-w-0` y corte de línea; todo monto con `shrink-0` y `tabular-nums`.

## 1. Tabla

No requiere.

## 2. Consumo desde el backend

No requiere.

## 3. Interfaz de usuario

`DistributionDonut`, `FlowBars`, `TransactionList`, `BudgetPage`, `GoalCard`, `ContributionsPage` y `Dialog`.

## Criterios de aceptación

- [ ] Un sobre de 40 caracteres no descuadra la dona ni ninguna lista a 360 px.
- [ ] Montos de hasta $999.999.999 caben en todas las tarjetas.
- [ ] Ningún scroll horizontal en ninguna pantalla a 360 px.
- [ ] Tests pasan.

## Notas técnicas

- Solo front. Va directo a prod tras el QA.

## Resultado

- Qué se hizo: leyenda de la dona bajo el gráfico cuando no cabe; nombres en 2 líneas; montos que no se encogen; selectores, grupos, títulos y diálogos sin desborde a 360 px (verificado con capturas reales en un iframe de 360 px).
