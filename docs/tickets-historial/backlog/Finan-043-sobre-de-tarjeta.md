# Finan-043 — Sobre de tarjeta en Presupuesto y "Créditos" en el Home

| Campo | Valor |
|---|---|
| **Estado** | en validación (Gonzalo) |
| **Tipo** | feat |
| **Complejidad** | 3 de 7 |
| **Creado** | 2026-10-20 |
| **Iniciado** | 2026-10-20 |
| **Cerrado** | — |
| **Depende de** | Finan-038, Finan-042 |

## Descripción

A Gonzalo no le pareció correcto seguir la tarjeta dentro de Cuentas. Pidió un sobre automático por tarjeta, con su nombre y el cupo como tope, que se actualice a medida que se pagan las cuotas. También pidió un gráfico de créditos en el Home.

## Decisión (2026-10-20)

El sobre de tarjeta es solo para mirar el cupo. No suma al presupuesto del mes, porque las compras ya cuentan en su sobre. Si la tarjeta no tiene cupo, muestra "Agrega el cupo". Detalle en D-045.

## Qué se hizo

- Es solo app: no hay migración, todo se deriva de `api.accounts` y `api.installments`.
- **Presupuesto:** grupo "Tarjetas", con un sobre por tarjeta. Muestra la barra de cupo usado, "Usado / Quedan", y "Agrega el cupo" cuando falta.
- **Página `/tarjetas/:id`:**
  - cupo disponible, Pagar, Registrar compra y Editar tarjeta;
  - el gráfico "Cuotas de los próximos meses";
  - las compras en cuotas y los movimientos del mes.
- **Home, tarjeta "Créditos":** Debes, Cupo disponible, el cupo usado por tarjeta y el gráfico de cuotas de 6 meses (`MonthBars`).
- **Cuentas:** la tarjeta muestra "Debes $X" en la lista. Se quitaron de ahí la sección de tarjetas y la de cuotas.

## Criterios de aceptación

- [x] Una tarjeta con cupo de $4.000.000 y deuda de $2.138.000 muestra "Quedan $1.862.000" en Presupuesto.
- [x] Los totales del mes de Presupuesto no cambian con el sobre de tarjeta.
- [x] Pagar desde la página de la tarjeta crea la transferencia desde tu dinero.
- [x] El Home muestra las cuotas de los próximos 6 meses.
- [x] Tests pasan.

## Resultado

- La app pasa 255 tests, con 1 nuevo de la proyección de cuotas; se adaptó el de tarjetas.
- Revisé Presupuesto, la tarjeta y el Home a 360 px.
