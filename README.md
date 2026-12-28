# Financia · API

Backend de Financia, una app de finanzas del hogar: presupuesto por sobres, movimientos, metas de ahorro en CLP o UF, tarjetas de crédito con cuotas y aportes a un hogar compartido.

Este repo tiene la **base de datos, la API, la autenticación y los cálculos de negocio**, además de la documentación de producto. El frontend está en [financia-app](https://github.com/gonzalogaete/financia-app).

> Proyecto personal en uso real: mi familia lo usa en producción desde octubre de 2026.

## Arquitectura

```
financia-app (React)
      │  supabase-js: auth + rpc('...')
      ▼
Supabase ─ PostgREST ─► esquema api      66 funciones: CRUD y cálculos (security invoker)
                          │
                          ▼
                     esquema public     18 tablas, todas con RLS
         ─ Edge Function fx-sync ─────► UF y dólar desde la API de la CMF
         ─ Auth ──────────────────────► Google OAuth y correo con clave (SMTP propio)
```

- **La API es Postgres.** El frontend no consulta tablas: llama funciones del esquema `api` expuestas por PostgREST (por ejemplo `api.home`, `api.budget`, `api.cash_flow`, `api.installments`). Corren con los permisos de quien llama, así que la RLS aplica siempre.
- **Los cálculos viven en el backend.** Lo disponible del mes, el ritmo de gasto, las cuotas por mes de facturación, el reparto del hogar y las conversiones a UF se entregan listos para mostrar.
- **Las Edge Functions (Deno) son solo para lo externo.** Hoy es `fx-sync`, que guarda la UF y el dólar del mes. Usa la API de la CMF y, como respaldo, mindicador.cl; es idempotente.

## Modelo de datos

- **Solo `transactions` guarda hechos** (gastos, ingresos y transferencias). Lo demás es configuración versionada (planes de sobres por mes, sueldos) o se deriva (vista `monthly_spending`).
- **Espacios aislados:** cada hogar o espacio personal es un `household`. Las FK compuestas `(household_id, …)` impiden relacionar datos de espacios distintos.
- **Privacidad dentro del hogar:** lo privado (por ejemplo el sueldo) solo lo ve su dueño. Los demás miembros ven el aporte de cada uno, pero nunca el sueldo ni qué porcentaje representa.
- **El aporte al hogar** son dos transacciones unidas: un gasto en el espacio personal y un ingreso en la cuenta conjunta.
- **Dinero en `bigint`** en unidad mínima (CLP 0 decimales, UF 4); tasas en `numeric(14,4)`; nunca `float`.

Tablas principales: `households`, `household_members`, `household_invites`, `accounts`, `envelopes`, `envelope_groups`, `envelope_plans`, `transactions`, `goals`, `goal_contributions`, `household_contributions`, `exchange_rates`.

## Seguridad

- RLS en todas las tablas. La autorización sale de `auth.uid()` y de los helpers `is_household_member` / `is_household_owner`, nunca de un `household_id` que mande el cliente.
- Funciones `security definer` siempre con `search_path = ''`.
- Prueba de aislamiento entre hogares y usuarios (`supabase/scripts/rls-smoke.mjs`), que corre en dev antes de cada migración a prod.
- Secretos solo en `.env` local o en los secrets de Supabase y de GitHub; nunca en git.

## Operación

| Workflow | Cuándo | Qué hace |
|---|---|---|
| [keepalive](.github/workflows/keepalive.yml) | Diario | Mantiene activos los proyectos de Supabase (plan Free) y actualiza la UF y el dólar con `fx-sync` |
| [respaldo-prod](.github/workflows/respaldo.yml) | Domingos | Vuelca roles, esquema y datos de prod, los cifra con AES-256 (gpg) y los guarda 90 días como artifact. Restauración en [docs/RESPALDOS.md](docs/RESPALDOS.md) |

Hay dos proyectos de Supabase, dev y prod, sin datos compartidos. Las migraciones se aplican primero en dev, pasan la prueba de RLS y recién después llegan a prod, con un respaldo previo si son destructivas. Todo corre en planes gratuitos.

## Estructura

```
supabase/
├── migrations/        # Esquema por capas: identidad → cuentas y sobres → movimientos → ahorros → aportes → cuotas y tarjetas
├── functions/fx-sync/ # Edge Function de tasas (Deno)
├── scripts/           # rls-smoke.mjs: prueba de aislamiento
├── templates/         # Correos de Auth en español
└── config.toml        # Auth, SMTP y redirects
docs/
├── PRODUCTO.md        # Visión, modelo de datos, flujos y reglas de seguridad
├── DECISIONS.md       # Registro de decisiones (ADR) D-001…D-046
├── LESSONS.md         # Errores encontrados y la regla que dejaron
├── RESPALDOS.md       # Cómo restaurar un respaldo
├── HOW_WE_WORK.md     # Forma de trabajo
├── maqueta/           # Maqueta visual
└── tickets-historial/ # Tickets Finan-NNN
```

## Correr en local

Requiere Node 24 y el Supabase CLI (incluido como dependencia).

```bash
cp .env.example .env       # completar con las credenciales de tu proyecto
npm ci
npx supabase link --project-ref <tu-proyecto>
npm run db:push            # aplica las migraciones
npm run test:rls           # prueba de aislamiento
```

| Comando | Para qué |
|---|---|
| `npm run db:push` | Aplica las migraciones pendientes al proyecto enlazado |
| `npm run db:lint` | Lint del esquema (`supabase db lint`) |
| `npm run db:types` | Genera los tipos de TypeScript de `public` y `api` |
| `npm run test:rls` | Verifica que ningún usuario vea datos de otro hogar |

## Forma de trabajo

Tickets verticales (tabla → backend → interfaz), una rama por ticket desde `develop` y un PR que pasa por QA manual antes del merge. Cada decisión relevante queda en [DECISIONS.md](docs/DECISIONS.md) y cada error, con la regla que dejó, en [LESSONS.md](docs/LESSONS.md).

## Autor

Gonzalo Gaete, ingeniero civil en informática.
