# Finan-044 — Descargar el mes en Excel

| Campo | Valor |
|---|---|
| **Estado** | en validación (Gonzalo) |
| **Tipo** | feat |
| **Complejidad** | 2 de 7 |
| **Creado** | 2026-11-06 |
| **Iniciado** | 2026-11-06 |
| **Cerrado** | — |
| **Depende de** | Finan-038 (cuotas) |

## Descripción

Gonzalo quiere sacar sus gastos mensuales a un Excel. Es el primer paso del informe de cartola (Finan-039), que va a reutilizar el mismo generador.

## Qué se hizo

- Es solo app: no hay migración. Se usan `api.transactions`, `api.installments`, `api.budget` y `api.envelope_groups` del mes y del mes anterior.
- **Movimientos:** botón "Descargar Excel del mes", para el mes y el espacio activos. Genera `Financia_<espacio>_<AAAA-MM>.xlsx` en el dispositivo.
- **Hojas:**
  1. **Resumen:** entró, salió y quedó, comparado con el mes anterior, y los 5 sobres con más gasto.
  2. **Por sobre:** grupo, sobre, presupuestado, gastado, disponible, % del gasto y el mes anterior. Agrega una fila "Sin sobre" y una de total.
  3. **Movimientos:** fecha, tipo, comercio, sobre, cuenta, monto, cuotas y nota. En un hogar, también quién lo registró.
  4. **Cuotas:** las compras en cuotas que se facturan en el mes y lo que queda por pagar.
- "Salió" se calcula igual que en Movimientos: una compra en cuotas cuenta solo con la cuota del mes.
- Las fechas y los montos quedan como números de Excel con formato, para que se puedan sumar y filtrar.
- La librería (write-excel-file) se carga solo al presionar el botón (D-046).
- **Estilos (2026-11-06, pedido de Gonzalo):** título con el color de la app, encabezados morados, bordes, filas alternadas, total destacado, montos en verde (entra) o rojo (sale o se pasó), encabezado fijo al desplazarse y sin la cuadrícula gris.

## Criterios de aceptación

- [ ] El Excel abre en Excel y en Google Sheets, con las 4 hojas.
- [ ] "Salió" del Resumen es igual a "Salió" de Movimientos en el mismo mes.
- [ ] En el Hogar aparece la columna "Registró".
- [x] Tests pasan (6 nuevos).
