# Finan-038 — Compras en cuotas con tarjeta de crédito

| Campo | Valor |
|---|---|
| **Estado** | en validación (Gonzalo) |
| **Tipo** | feat |
| **Complejidad** | 4 de 7 |
| **Creado** | 2026-10-19 |
| **Iniciado** | 2026-10-20 |
| **Cerrado** | — |
| **Depende de** | — |

## Descripción

Hoy un gasto con crédito se registra completo en un mes. En Chile muchas compras son en cuotas (por ejemplo, $600.000 en 6 cuotas). La persona quiere registrar el total y que la app maneje las cuotas.

## Decisiones de Gonzalo (2026-10-20)

1. Sin tabla nueva: las cuotas van en columnas de `transactions`.
2. Cada cuota cuenta en el mes en que se factura. La deuda total se ve en el detalle de la tarjeta.
3. Cada tarjeta guarda su día de facturación, y con él se propone el mes de la primera cuota.
4. No tienen compras en cuotas en curso, así que no hace falta registrar las que venían de antes.

Detalle en D-043.

## 1. Tabla

- `transactions.installments` (de 2 a 48) y `transactions.installments_from` (`AAAA-MM`). Solo un gasto en tarjeta de crédito puede llevarlas, y lo valida el trigger.
- `accounts.statement_day` (de 1 a 31), solo en crédito.
- La vista `public.monthly_spending` concentra lo que pesa en el presupuesto cada mes: los gastos normales en su fecha y las compras en cuotas, una cuota por mes.

## 2. Consumo desde el backend

- `api.create_transaction` y `api.update_transaction` aceptan `p_installments` y `p_installments_from`. Sin el mes, se propone con el día de facturación.
- `api.installments(p_space_id, p_month)` entrega, por compra vigente en el mes, la cuota del mes, lo facturado, lo que falta y la cuota del mes siguiente.
- `api.accounts`, `api.create_account` y `api.update_account` manejan el día de facturación. Una tarjeta con cuotas vivas no puede dejar de ser de crédito.
- `api.budget`, `api.home` (que agrega `installments_month` e `installments_next`), `api.cash_flow` y `api.envelope_history` leen de `monthly_spending`.

## 3. Interfaz de usuario

- **Registro:** con una tarjeta de crédito aparece "¿En cuotas?". Pide el número de cuotas, el valor de la cuota (propuesto y editable; si se cambia, la app muestra el interés) y el mes de la primera cuota.
- **Cuenta:** el diálogo pide el "Día de facturación" de la tarjeta.
- **Movimientos:**
  - la compra aparece una vez, con la etiqueta "6 cuotas";
  - cada mes con cuota muestra "Cuotas de este mes";
  - "Salió" cuenta solo la cuota.
- **Sobre:** "Cuotas del mes" en el detalle del sobre.
- **Cuentas:** "Cuotas en {tarjeta}" con la deuda total, lo que se factura este mes y el próximo, y cada compra ("Va en la 3 de 12 · termina en julio 2027", lo que falta y el total).
- **Home:** "Cuotas este mes · el próximo" en la tarjeta del presupuesto.

## Criterios de aceptación

- [x] $600.000 en 6 cuotas deja la deuda de la tarjeta en $600.000 el día de la compra.
- [x] Cada uno de los 6 meses suma $100.000 al sobre; el séptimo no suma nada.
- [x] Una cuota con interés (6 × $110.000) cuenta $110.000 por mes y la deuda es de $660.000.
- [x] Anular la compra elimina la deuda y las cuotas de los meses que faltan.
- [x] Tests pasan.

## Resultado

- Migración `20261020120000_compras_en_cuotas`, aplicada en dev.
- Prueba de aislamiento: 62 de 62, con 2 casos nuevos (deuda y cuotas por mes; interés y anular).
- App: 253 tests, 4 de ellos nuevos (redondeo, fin de mes y cambio de año, y el formulario con interés).
- QA visual a 360 px de Cuentas, Movimientos y el Home, con una tarjeta de QA con 2 compras. Los montos cuadran con el presupuesto.
- Pendiente para el QA de Gonzalo: el formulario "¿En cuotas?" en el celular.
