# Finan-037 — Repartir el saldo de una cuenta de ahorro entre varias metas

| Campo | Valor |
|---|---|
| **Estado** | en validación (Gonzalo) |
| **Tipo** | feat / fix |
| **Complejidad** | 3 de 7 |
| **Creado** | 2026-10-19 |
| **Iniciado** | 2026-10-19 |
| **Cerrado** | — |
| **Depende de** | — |

## Descripción

Una cuenta de ahorro (por ejemplo, $1.000.000 en Fintual) puede financiar varias metas: pie del depto, viaje, fondo de emergencia. Hoy, si dos metas usan la misma cuenta, **cada una cuenta el saldo completo** (el millón aparece dos veces). La persona quiere ordenar ese millón en la app y no en su cabeza.

## Propuesta

- **Varias metas por cuenta.** El saldo de la cuenta se reparte entre sus metas:
  - Cada meta tiene un **monto asignado** de esa cuenta.
  - Una meta puede ser la que **"recibe el resto"**: lo que entra a la cuenta y nadie asignó. Así una cuenta con una sola meta sigue funcionando igual que hoy.
  - Lo que no está asignado se muestra como **"Sin asignar"**.
- **Pantalla "Repartir"** en la cuenta: muestra el saldo y la lista de metas con su monto. Abajo dice "Sin asignar: $X". No deja asignar más que el saldo.
- **Depositar** (D-041) en una cuenta con varias metas pregunta a qué meta va. También se puede dejar sin asignar.
- **Retirar** descuenta de la meta elegida.
- En Cuentas, la cuenta muestra "Asignado a metas $X · Sin asignar $Y".

## 1. Tabla

Sin tablas nuevas:
- El reparto reutiliza `goal_contributions`: hoy guarda los "apartados" y ya tiene `account_id`. Una asignación es un apartado en esa cuenta.
- Columna nueva `goals.takes_remainder boolean`: indica la meta que recibe el resto. Va máximo una por cuenta.
- Lo que lleva una meta ligada:
  - si recibe el resto: saldo de la cuenta − lo asignado a las demás metas;
  - si no: la suma de sus asignaciones.

## 2. Consumo desde el backend

- `api.account_allocation(p_account_id)`: saldo, asignado por meta y sin asignar.
- `api.allocate(p_account_id, p_goal_id, p_amount)`: mueve asignación entre metas. Se registra como apartado, con historial.
- Se ajustan `api.goals`, `goal_saved` y `api.accounts`.

## 3. Interfaz de usuario

- "Repartir" en la cuenta y en la meta.
- El selector de meta en Depositar y Retirar.
- La línea "Sin asignar" en Cuentas.

## Criterios de aceptación

- [ ] Con $1.000.000 y tres metas, la suma de lo que llevan las metas nunca supera el saldo.
- [ ] Una cuenta con una sola meta se ve igual que hoy.
- [ ] No se puede asignar más que el saldo, ni dejar negativa una meta.
- [ ] Prueba de aislamiento y tests pasan.

## Preguntas para Gonzalo

1. Cuando entra plata a la cuenta y nadie la asigna, ¿prefieres que quede **"Sin asignar"** o que vaya sola a la meta que "recibe el resto"? Propuesta: a la meta del resto si hay una; si no, queda sin asignar.
2. ¿El reparto en **%** también te sirve (60% depto, 40% viaje), o solo montos?

## Resultado

- Decisión de Gonzalo: OK a la propuesta. Lo que entra va a la meta del resto si hay una; si no, queda sin asignar. Por ahora solo montos (sin %).
- Qué se hizo: `goals.takes_remainder`, `goal_saved` reparte en vez de duplicar, `api.goal_allocations`, `api.allocate_account` y `api.goal_transfer`. En la app: Repartir en Cuentas y en la meta, depósito asignado y aviso al ligar una cuenta ya usada.
