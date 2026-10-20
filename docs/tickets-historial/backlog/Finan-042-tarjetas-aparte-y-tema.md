# Finan-042 — Tarjetas de crédito aparte, con cupo, y tema elegible

| Campo | Valor |
|---|---|
| **Estado** | en validación (Gonzalo) |
| **Tipo** | fix / feat |
| **Complejidad** | 3 de 7 |
| **Creado** | 2026-10-20 |
| **Iniciado** | 2026-10-20 |
| **Cerrado** | — |
| **Depende de** | Finan-038 |

## Descripción

Al probar las cuotas, Gonzalo vio dos problemas:
- Al crear la tarjeta nunca le pidieron el cupo.
- Como la deuda se restaba del saldo, "aparecía en negativo".

Además, el modo oscuro quedaba activo aunque él nunca lo eligió.

## Decisiones de Gonzalo (2026-10-20)

- Separar las tarjetas de crédito para ver cuánto queda, cuánta deuda hay y el cupo disponible.
- La cuota que se paga sale de su dinero, así que la salida debe figurar en las dos cuentas.
- El tema lo elige la persona.

Detalle en D-044.

## Qué se hizo

- **Base** (migración `20261020130000_tarjetas_aparte`):
  - `accounts.credit_limit`, solo en crédito;
  - `api.accounts`, `api.create_account` y `api.update_account` manejan el cupo;
  - el saldo de `api.home`, `api.cash_flow` y `api.daily_balance` ya no resta las tarjetas;
  - `api.home` agrega `credit_limit` y `credit_available`.
- **App:**
  - "Cupo total" al crear o editar la tarjeta;
  - en Cuentas, la sección "Tarjetas de crédito": deuda, cupo disponible y, por tarjeta, "Debes", la barra de cupo usado y **Pagar**. Pagar es una transferencia desde tu dinero y propone lo del mes o toda la deuda;
  - el Home muestra "deuda en tarjetas · cupo disponible".
- **Tema:** parte en claro, y se elige Claro, Oscuro o Teléfono en el menú del perfil y en Ajustes.

## Criterios de aceptación

- [x] Una compra con tarjeta no baja el saldo; pagar la tarjeta sí lo baja, y libera cupo.
- [x] Con cupo de $1.000.000 y deuda de $300.000, se ve "Disponible $700.000 de $1.000.000".
- [x] El pago aparece como transferencia en la cuenta de origen y en la tarjeta.
- [x] Sin elegir nada, la app está en claro aunque el teléfono esté en oscuro.
- [x] Tests pasan.

## Resultado

- La prueba de aislamiento pasa 63 de 63, con 1 caso nuevo: el saldo no baja con la compra, el pago lo baja y el cupo se libera.
- La app pasa 254 tests, con 1 nuevo de tarjetas; se adaptó el del tema.
- Revisé Cuentas y el Home a 360 px.
