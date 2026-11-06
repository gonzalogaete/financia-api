# DECISIONS.md — Registro de decisiones

Reglas:
- Las entradas pasadas **no se editan**. Para cambiar una decisión se agrega una entrada nueva que la revisa, y la anterior se marca como `Superada por D-XXX` (único cambio permitido en ella).
- Estados posibles: **Firme** | **En revisión** | **Superada**.

---

### D-001 — La plataforma es una PWA, no una app nativa
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** una sola aplicación web progresiva, instalable en iPhone ("Agregar a inicio"), Android y Windows (Edge/Chrome).
- **Alternativas:** Flutter (con iOS compilado en Codemagic o GitHub Actions); Expo/React Native + EAS Build.
- **Razón:** no hay Mac, y los dispositivos principales son iPhones y PCs con Windows. Flutter sin Mac implica builds en la nube para cada prueba, sin hot reload en el dispositivo. Tanto Flutter como Expo exigen la cuenta Apple Developer (USD 99 al año) para instalar de forma estable en iPhone. La PWA cuesta USD 0, se actualiza al instante y los familiares la usan con una URL. Lo que se pierde (widgets, hápticos en iOS) no es crítico para una app de presupuesto. Las notificaciones push funcionan en iOS 16.4+ con la PWA instalada.
- **Salida futura:** si se publica en tiendas, se envuelve con Capacitor o se migra la UI a Expo, reutilizando backend y lógica.

### D-002 — Stack de frontend
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** Vite + React 18 + TypeScript strict; Tailwind + Radix (shadcn/ui) + Framer Motion; TanStack Query + TanStack Router; react-hook-form + zod; Recharts; vite-plugin-pwa.
- **Alternativas:** Next.js (descartado: no hace falta SSR en una app privada detrás de login, y complica la PWA); React Router (válido; se elige TanStack Router por su tipado de rutas y parámetros).
- **Razón:** SPA liviana, ecosistema maduro, que Gonzalo domina y que sirve tal cual si se migra a Capacitor.

### D-003 — Backend en Supabase
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** Supabase (Postgres + Auth + Realtime + Edge Functions + pg_cron/pg_net + Storage).
- **Alternativas:** Firebase (NoSQL, peor para un modelo contable relacional); backend propio (más mantención sin beneficio a esta escala); PocketBase (sin Realtime filtrado ni RLS al mismo nivel).
- **Razón:** el modelo es relacional y contable. La RLS de Postgres da aislamiento real entre hogares, Realtime resuelve la sincronización y el plan gratis alcanza.

### D-004 — Multitenancy: el hogar es el tenant, aislado por RLS
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** toda tabla de dominio lleva `household_id`. Las políticas RLS usan `is_household_member(household_id)` (función `security definer`, `search_path` vacío). Dentro del hogar, las filas `private` solo las ve su dueño. Cada tabla tiene tests pgTAP de aislamiento que corren en CI.
- **Alternativas:** un schema por hogar (sobredimensionado); filtrar solo en el frontend (inaceptable).
- **Razón:** la app se expandirá a varias familias y la información financiera es sensible. El aislamiento tiene que estar garantizado por la DB y verificado automáticamente.

### D-005 — Autenticación: Google + magic link; Apple diferido
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** Supabase Auth con Google OAuth (cliente en GCP, gratis) y magic link por correo como alternativa universal. Más adelante, passkeys para desbloquear con Face ID.
- **Alternativas:** Sign in with Apple desde el día 1.
- **Razón:** "Sign in with Apple", incluso en web, requiere un Services ID del Apple Developer Program (USD 99 al año). Se agrega sin cambios de modelo si algún día se paga la cuenta.

### D-006 — Representación del dinero
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** `bigint` en unidad mínima + `currency` ISO 4217 (`CLP` exponente 0, `USD` 2, `CLF` = UF exponente 4). Cada transacción guarda además `amount_clp` y `fx_rate` **congelados a su fecha**. El reparto usa el método de restos mayores.
- **Alternativas:** `numeric` con decimales; `float` (prohibido).
- **Razón:** exactitud, sin errores de redondeo acumulados, y un histórico que no cambia cuando se mueven el dólar o la UF.

### D-007 — Fuente de tasas: API CMF
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** API de la CMF como fuente primaria (key gratuita, ya obtenida y verificada), mindicador.cl como respaldo. Un job diario (`pg_cron` → Edge Function `fx-sync`) llena `exchange_rates`. La UF futura conocida (hasta el día 9 del mes siguiente) también se guarda, para proyectar metas.
- **Razón:** los valores son oficiales y exactos, y el servicio es gratis.

### D-008 — Presupuesto base cero por sobres, con período configurable
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** cada período reparte los ingresos en sobres hasta que "Por asignar" quede en $0. El hogar define `cycle_start_day`. Cada ingreso se asigna al período **que financia** (`funds_period_id`): si llega en los últimos `income_lookahead_days` del período, se sugiere el siguiente, y es editable. Cada miembro tiene una regla de pago (`fixed_day | last_business_day | variable`) editable, que sirve para estimar ingresos esperados. La barra de progreso compara el avance con el ritmo del período y la app proyecta el gasto al cierre.
- **Razón:** los sueldos llegan en días distintos (uno variable, el otro el último día hábil) y el presupuesto tiene que poder armarse antes de que llegue todo el dinero.

### D-009 — Tarjetas de crédito: impacto en la fecha de compra
- **Fecha:** 2026-10-07 · **Estado:** Firme (la implementación espera a que existan las tarjetas)
- **Decisión:** el gasto con crédito descuenta del presupuesto en la fecha de compra. Las cuotas se cargan cada una en el período de su facturación. Cada tarjeta guarda `statement_day` (facturación) y `due_day` (pago), y una vista de liquidez separada muestra cuándo sale la plata de la cuenta. Pagar la tarjeta es una **transferencia**, no un gasto.
- **Razón:** así se sabe si se están pasando en el momento en que se gasta, sin contar el gasto dos veces.

### D-010 — Reparto de gastos compartidos
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** `split_mode` a nivel de hogar (`equal | proportional | custom`), con override por sobre y por transacción. El modo proporcional usa los ingresos del período (`period_incomes`). La app calcula el aporte de cada miembro, el remanente personal y el balance ("quién le debe a quién"), que se salda con `settlements`. Compartido o privado es una elección libre y modificable.
- **Razón:** requisito explícito. El reparto igual puede dejar a un miembro aportando más que su ingreso, y la app debe advertirlo.

### D-011 — Ingesta automática vía Gmail + Apps Script
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** cada usuario crea un filtro en Gmail que etiqueta los correos de compra de sus bancos e instala un Google Apps Script (trigger cada 10–15 min) que envía asunto, remitente, fecha y texto plano a la Edge Function `ingest-email`, autenticado con un token personal (guardado como hash). El parser por banco vive en el servidor y crea una transacción `pending`. El correo crudo no se persiste. Respaldo: cartola mensual con recordatorio push.
- **Alternativas:** Cloudflare Email Routing con reenvío (requiere dominio propio, unos USD 10 al año; queda como evolución); Gmail API con OAuth (el scope es restringido: en modo de prueba los tokens vencen cada 7 días y publicarlo exige una auditoría de seguridad).
- **Razón:** es completamente gratis, no requiere dominio y deja los parsers centralizados en el servidor.

### D-012 — Sincronización: online-first con Realtime
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** escrituras online con updates optimistas, más suscripción Realtime por `household_id` que invalida queries de TanStack Query. Todas las tablas llevan `updated_at` y soft delete para habilitar más adelante un outbox offline (IndexedDB) sin migrar el modelo.
- **Razón:** cubre el 95% del uso con poca complejidad. Lo offline queda en el backlog.

### D-013 — Hosting, entornos y CI
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** Cloudflare Pages para la PWA (`develop` → preview/dev, `main` → prod). Dos proyectos Supabase (`financia-dev`, `financia-prod`). GitHub Actions corre lint, typecheck, tests y pgTAP en cada push. Las migraciones se aplican a dev desde CI y a prod solo con confirmación manual. El repo es privado, en la cuenta personal de Gonzalo.
- **Alternativas:** Vercel (equivalente; se elige Cloudflare porque además ofrece Email Routing y Workers si se adopta la alternativa de D-011).
- **Razón:** costo USD 0 y separación clara entre dev y prod, según HOW_WE_WORK.

### D-014 — Privacidad en la etapa familiar
- **Fecha:** 2026-10-07 · **Estado:** Firme hasta que la app se haga pública
- **Decisión:** el administrador (Gonzalo) tiene acceso técnico a todos los datos, y esto se informa a quienes usen la app. No se cifra en el cliente por ahora. Antes de una apertura pública se abre un sprint de cumplimiento de la Ley 21.719.
- **Razón:** cifrar los montos en el cliente rompería los cálculos del servidor (proyecciones, reparto), y el riesgo es aceptable en un círculo familiar.

### D-015 — Estructura del repo y herramientas
- **Fecha:** 2026-10-07 · **Estado:** Firme
- **Decisión:** un solo repo con `app/` (PWA), `supabase/` (migraciones, funciones y tests) e `integrations/` (Apps Script), con npm como gestor de paquetes. Sin herramienta de monorepo por ahora.
- **Razón:** simplicidad. Si aparece código compartido entre la app y las funciones (por ejemplo, `money`), se evalúan npm workspaces.

### D-016 — Diseño visual base
- **Fecha:** 2026-10-07 · **Estado:** Superada por D-017
- **Decisión:** look propio inspirado en la experiencia de Buddy, sin copiar sus assets ni su marca. Fondo `#F4F2FA`, acento `#5B3FD9`, tarjetas blancas de radio 22–28 px, un color por sobre, tipografías Bricolage Grotesque + Manrope, íconos de trazo. Barras con marcador de ritmo y tres estados (ok, warn, over).
- **Referencia:** https://claude.ai/artifact/PtrLeHY6ebYxPrsBNETGRF

### D-017 — Maqueta v1 aprobada como dirección visual
- **Fecha:** 2026-10-08 · **Estado:** Firme
- **Decisión:** se confirma D-016. La maqueta v1 (https://claude.ai/artifact/PtrLeHY6ebYxPrsBNETGRF, con el código fuente en `design/maqueta-v1/`) es la referencia visual y funcional para Finan-006 y el Sprint 1. Gonzalo: "me gusta mucho lo que veo, tiene mucho potencial".
- **Ajuste:** el segundo miembro del hogar se llama **Ayleen** (no "Pareja") en la maqueta y en los datos de ejemplo.

### D-018 — "Libre después de lo obligatorio" y ritmo por perfil de sobre
- **Fecha:** 2026-10-08 · **Estado:** Superada por D-031 (se mantiene solo la dona de distribución)
- **Revisa:** la parte de ritmo y proyección de D-008 (el resto de D-008 sigue vigente).
- **Contexto (Gonzalo):** un ritmo diario lineal no sirve, porque a principio de mes se paga casi todo. Uno se mueve con lo que queda después de pagar lo obligatorio. También pidió un gráfico de la distribución total que se lea más rápido que las barras.
- **Decisión:**
  1. El número principal de la app es **"Libre para el día a día"** = ingresos del período − obligatorios (sobres `fixed`) − ahorro y metas − personales − lo gastado de los sobres variables − los excesos de obligatorios. Los obligatorios **no** participan del ritmo.
  2. Cada sobre variable tiene un **perfil de ritmo** (`pace_profile`):
     - `linear`: parejo durante el período.
     - `front_loaded`: un X% se espera al inicio del período (configurable) y el resto es parejo. Ejemplo: la compra grande del supermercado.
     - `eventual`: sin ritmo. Solo avisa si se excede, y no se extrapola (se proyecta con su monto asignado completo).
     - `learned` (futuro): curva aprendida del propio historial del hogar, después de 3 períodos con datos.
  3. **Esperado(día)** = Σ asignado × perfil(día). La alerta se compara contra eso, no contra días/días_totales.
  4. **Proyección** por sobre = gastado / esperado_fracción × asignado (los `eventual` aportan su asignado). Proyección total = Σ sobres + excesos.
  5. Inicio y escritorio muestran un **gráfico de dona "¿Dónde está el sueldo?"** con el total del período dividido en: obligatorio pagado, obligatorio por pagar, ahorro y metas, personales, gastado del día a día, y **libre**.
- **Alternativas:** ritmo lineal sobre todo el presupuesto (descartado: castiga el inicio de mes); excluir solo los gastos fijos pero mantener lineal el resto (descartado: el supermercado igual se ve mal al inicio).
- **Referencia:** maqueta v1, pantallas Inicio y Escritorio (versión del 2026-10-08).

### D-019 — React 19 en lugar de React 18; versiones base de las herramientas
- **Fecha:** 2026-10-08 · **Estado:** Firme
- **Revisa:** la versión de React indicada en D-002 (el resto de D-002 sigue vigente).
- **Decisión:** React 19 (versión estable actual). Herramientas al crear el proyecto (Finan-002): Vite 8, TypeScript 6, Vitest 5, ESLint 10 (flat config con `defineConfig`), TanStack Router 1 y TanStack Query 5. Node 24 LTS (`.nvmrc`).
- **Razón:** "React 18" en D-002 fue un descuido. Para un proyecto nuevo en octubre de 2026, React 19 es lo estable y todo el stack lo soporta.
- **Nota:** TypeScript 6 deja obsoleto `baseUrl`, así que el alias `@/` se define solo con `paths`.

### D-020 — Deploy de Pages desde GitHub Actions (wrangler) y config de Auth versionada
- **Fecha:** 2026-10-08 · **Estado:** Firme
- **Revisa:** el mecanismo de deploy de D-013 (Cloudflare Pages sigue siendo el hosting).
- **Decisión:**
  1. El proyecto de Pages `financia` (subdominio `financia-bp3.pages.dev`, porque `financia` ya estaba tomado) es de tipo *Direct Upload*. El job `deploy` de `ci.yml` construye y publica con `wrangler pages deploy`, solo si el job `app` pasó: `develop` → `develop.financia-bp3.pages.dev` (Supabase dev) y `main` → `financia-bp3.pages.dev` (Supabase prod).
  2. Las variables públicas del build (`SUPABASE_URL_*`, `SUPABASE_PUBLISHABLE_KEY_*`, `CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_PAGES_PROJECT`) son **variables** de GitHub Actions. El único **secret** es `CLOUDFLARE_API_TOKEN`.
  3. La configuración de Auth de Supabase vive en `supabase/config.toml` y se aplica con `supabase config push`: la base es dev y `[remotes.production]` define los overrides de prod. Los secretos se leen con `env(...)` desde `financia/.env`. **Siempre se revisa `config diff` antes de un push**, porque el push compara toda la sección y puede debilitar valores remotos.
- **Alternativas:** integración Git nativa de Cloudflare (descartada: no se puede usar con un proyecto creado por API, y deja el build fuera del CI); configurar Auth a mano en el dashboard (descartado: no queda versionado y no es reproducible).
- **Razón:** un solo pipeline versionado, en el que nada se publica si los tests fallan, y una configuración de Auth reproducible para ambos entornos.

### D-021 — Producto antes que acceso; sesión de desarrollo temporal
- **Fecha:** 2026-10-08 · **Estado:** Superada por D-026
- **Revisa:** el orden del Sprint 0 en TODO.md (D-005 sigue vigente: el login definitivo será Google + magic link).
- **Contexto (Gonzalo):** "lo que me importa más que el login es que construyas lo que maqueteamos, y que la aplicación esté funcionable, escalable, el backend armado… el login y deploy deberían ser lo último".
- **Decisión:**
  1. El Sprint 1 pasa a ser **"Producto según la maqueta"**: modelo de datos completo del núcleo, motor del presupuesto y las 6 pantallas funcionando contra Supabase dev. El login (Finan-010), la PWA instalable (Finan-005) y pgTAP en CI (Finan-009) pasan al **Sprint 2 "Acceso y cierre"**, junto con las invitaciones.
  2. Mientras tanto, la app usa una **sesión de desarrollo**: usuarios de prueba (`Gonzalo (dev)` y `Ayleen (dev)`) creados por script en `financia-dev`, con contraseña. En `npm run dev` la app inicia sesión sola con `VITE_DEV_LOGIN_EMAIL` / `VITE_DEV_LOGIN_PASSWORD` del `.env`. En el deploy de `develop` se muestra un formulario mínimo "Acceso de desarrollo" (correo y contraseña).
  3. Todo el desarrollo pasa por **la misma RLS que producción**: no hay atajos con la secret key en el frontend.
  4. Producción no recibe deploy de la app hasta que exista el login definitivo (Finan-010).
- **Alternativas:** Supabase local con Docker (descartado: no hay Docker en el PC y suma peso); una capa de datos falsa en memoria (descartado: el pedido es tener el backend real armado, y duplicaría trabajo).
- **Riesgo aceptado:** las credenciales de los usuarios de prueba viven en el `.env` local y solo dan acceso a datos sintéticos de dev.

### D-022 — Motor del presupuesto en TypeScript puro; la DB garantiza integridad
- **Fecha:** 2026-10-08 · **Estado:** Superada por D-028
- **Decisión:** los cálculos de D-018 (libre, ritmo, proyección, dona), el reparto (D-009) y el balance entre miembros viven en un módulo TypeScript **sin dependencias de React ni Supabase** (`app/src/features/budget/engine/`), probado con los números de la maqueta. La base de datos se encarga de la integridad: constraints, RLS, triggers (conversión a CLP, reglas de privacidad) y RPC (crear períodos).
- **Alternativas:** calcular todo en SQL con RPC (más difícil de probar, y la UI optimista igual necesitaría recalcular en el cliente); vistas materializadas (innecesario a esta escala).
- **Razón:** una sola implementación, tests rápidos, y el mismo módulo se puede importar desde una Edge Function (Deno) para las alertas push del Sprint 3.

### D-023 — Integridad multi-tenant con llaves foráneas compuestas
- **Fecha:** 2026-10-08 · **Estado:** Firme
- **Decisión:** cada tabla padre de dominio declara `unique (household_id, id)` y las hijas referencian `(household_id, <padre>_id)`. Los usuarios se referencian como `(household_id, user_id) → household_members`. Así, una transacción nunca puede apuntar a la cuenta, el sobre o el miembro de otro hogar, aunque una política de RLS tuviera un error.
- **Razón:** defensa en profundidad (la RLS protege la lectura; las FK compuestas protegen la coherencia de lo que se escribe).

### D-024 — Privacidad: sobres personales y movimientos privados
- **Fecha:** 2026-10-08 · **Estado:** Superada por D-030 (salvo el punto 4: las cuentas son visibles para todo el espacio)
- **Decisión:**
  1. Cada hogar tiene 4 grupos de sobres: `fixed` (Obligatorios), `variable` (Día a día), `savings` (Ahorro y metas) y `personal` (Personales). Se crean solos al crear el hogar.
  2. Cada miembro tiene **un sobre personal** propio y privado (lo crea un trigger al unirse al hogar). Su monto no se asigna: se calcula como `ingreso del miembro − su aporte a lo compartido` según el modo de reparto (maqueta: "Personales · privados · calculados").
  3. Un movimiento `private` solo puede ir al sobre personal de quien lo crea (o sin sobre). No entra al reparto ni a los sobres compartidos, y solo lo ve su autor (RLS). Un trigger lo valida.
  4. Las cuentas son visibles para todo el hogar; `owner_id` indica de quién son. La columna `visibility` de cuentas queda reservada.
- **Razón:** respeta "compartido o privado lo elige cada usuario" sin que lo privado de uno descuadre los sobres del otro.

### D-025 — Gráficos con CSS y SVG propios; Recharts se pospone
- **Fecha:** 2026-10-08 · **Estado:** Firme
- **Revisa:** la elección de Recharts en D-002 (el resto sigue vigente).
- **Decisión:** la dona (`conic-gradient`) y el gráfico de gasto acumulado del escritorio se dibujan con CSS y elementos propios, como en la maqueta. Recharts se incorpora solo si aparece un gráfico que lo justifique (por ejemplo, estadísticas históricas).
- **Razón:** la maqueta ya resuelve ambos gráficos sin librería; ahorra unos 100 KB de JavaScript en una PWA que se usa desde el celular.

### D-026 — Desarrollo por funcionalidades verticales: tabla → backend → interfaz
- **Fecha:** 2026-10-08 · **Estado:** Firme
- **Revisa:** D-021 (orden del trabajo y sesión de desarrollo).
- **Contexto (Gonzalo):** "Vamos a ligar desarrollos backend con una contraparte en front end para poder probarlo… cosa de poder desarrollar y testear sin tener un mega monstruo que deba testear finalmente, iremos paso a paso". Y: "antes de subir un commit o pasar a otro ticket, vamos a seguir la lógica del desarrollo. Tabla – consumo backend – interfaz de usuario".
- **Decisión:**
  1. Cada ticket es una **funcionalidad vertical**: la tabla (o la parte que le toca), su consumo desde la app (queries, mutaciones, RPC) y la pantalla que la expone. Así cada ticket se prueba en el navegador.
  2. **El login va primero** (Finan-010): el backend de auth ya está listo y es lo que se usará de verdad. Se descarta la **sesión de desarrollo** con usuarios de prueba (punto 2 de D-021); Gonzalo prueba con su propia cuenta de Google contra dev.
  3. Cada ticket termina **en validación**: Gonzalo lo prueba y, recién con su visto bueno, se commitea y se empieza el siguiente (AGENT.md §5).
  4. Lo ya construido se reutiliza: las tablas de Finan-013 (aplicadas en dev) son la capa "tabla" de los tickets de cuentas, sobres, presupuesto, gastos y reparto, y se validan a través de sus pantallas. La migración de metas (escrita y aplicada en dev, sin commit) se incorpora al ticket de Metas (Finan-014).
- **Se mantiene de D-021:** todo pasa por la misma RLS que producción, y producción no recibe deploy de la app sin confirmación de Gonzalo.
- **Razón:** entregas pequeñas que Gonzalo puede probar una a una, en vez de una gran entrega imposible de revisar al final.

### D-027 — Login solo con Google (sin magic link)
- **Fecha:** 2026-10-08 · **Estado:** Superada por D-033
- **Revisa:** D-005 (que incluía magic link por correo).
- **Contexto (Gonzalo):** "el login no usará magic link. Solo google".
- **Decisión:** el único método de acceso es Google OAuth. El proveedor de correo de Supabase se desactiva (`[auth.email] enable_signup = false`) en dev y prod, para que no quede habilitado un método que no se usa. Apple sigue diferido (D-005).
- **Consecuencia:** quien no tenga cuenta de Google no puede entrar. Si un familiar lo necesita, se revisa esta decisión.
- **Razón:** menos superficie de ataque, sin correos transaccionales que configurar y un solo flujo que probar en el iPhone.

### D-028 — El frontend solo habla con la API; CRUD y cálculos en el backend
- **Fecha:** 2026-10-09 · **Estado:** Firme
- **Revisa:** D-022 (el motor del presupuesto ya no vive en el frontend).
- **Contexto (Gonzalo, sección ROLES):** "Financia-API será el encargado de logins, accesos, tokens, y encapsular request HTTPS en conjunto del CRUD y funcionalidades, cálculos, etc. El frontend debe ser lo más limpio posible".
- **Decisión:**
  1. Las tablas quedan en `public` con RLS. El frontend **no** las consulta directamente.
  2. La API pública son funciones de Postgres en el esquema `api`, expuestas por HTTPS vía PostgREST (`/rest/v1/rpc/…`), con `security invoker` para que la RLS siga aplicando. Ahí van el CRUD y los cálculos (libre, ritmo, proyección, dona, reparto, balance).
  3. Las Edge Functions quedan para lo externo: CMF, ingesta de correos y push.
  4. El frontend usa `supabase.auth` (Google) y `supabase.schema('api').rpc(...)`. Los tipos se generan desde dev.
- **Razón:** frontend delgado; una sola implementación de las reglas y los cálculos, protegida por la RLS; costo USD 0 (PostgREST viene incluido).

### D-029 — Dos repos y un equipo de agentes
- **Fecha:** 2026-10-09 · **Estado:** Superada por D-034
- **Decisión:** `gonzalogaete/financia-app` (PWA, maqueta, deploy a Cloudflare; es el repo original renombrado) y `gonzalogaete/financia-api` (Supabase y la documentación de producto en `docs/`). Equipo: Claude como PM (especifica, crea issues, revisa PRs y hace merge), agentes `dev-front` y `dev-back`, y Gonzalo como QA. El trabajo vive en GitHub Issues de cada repo, sin tablero. Ramas `feat/<issue>-<slug>` y PR a `develop`; nada se mergea sin la aprobación de QA.
- **Razón:** contexto acotado por rol y fin del desorden de tickets en archivos.
### D-030 — Espacio Personal y espacio Hogar
- **Fecha:** 2026-10-09 · **Estado:** Firme
- **Revisa:** D-024 (lo privado deja de vivir dentro del hogar) y el onboarding de D-005/D-026.
- **Contexto (Gonzalo):** "en el hogar puedes dar el 50%, o sea queda otro 50% que no tiene seguimiento… el objetivo es finanza personal, debemos tener otra pestaña que sea el cambio entre el hogar y la finanza propia, en el caso de pertenecer a un hogar; si no, debe ser solamente la pestaña de finanza personal".
- **Decisión:**
  1. **Espacio** = tenant. Hay dos tipos: `personal` (uno por usuario, creado al registrarse, con un solo miembro) y `shared` (el Hogar, opcional, uno por persona por ahora). Técnicamente es `households.kind`; las tablas de dominio (cuentas, sobres, períodos, gastos y metas) sirven igual para los dos.
  2. La app muestra un selector **Personal | Hogar** solo si el usuario pertenece a un hogar; si no, solo existe Personal. Al entrar, se abre Personal. Crear un hogar es opcional (desde Ajustes).
  3. **Conexión entre espacios:** el sueldo se registra en el espacio Personal de cada uno. En ese espacio hay un sobre obligatorio **"Aporte al hogar"**, cuyo monto calcula el reparto del hogar (igual, proporcional o personalizado). El Hogar se financia con los aportes; lo que sobra es el libre personal.
  4. **Privacidad:** del espacio Personal, el hogar solo ve el **ingreso declarado** de cada miembro, que se necesita para el reparto proporcional. Nada más.
  5. **Pagos:** un gasto del hogar pagado con la tarjeta de un miembro se anota **una sola vez**, en el Hogar, como "pagó X". Cuenta para el balance entre miembros y descuenta del "Aporte al hogar" de quien pagó.
  6. **Cuentas:** viven en el espacio de su dueño. Las individuales (por ejemplo, una CuentaRUT) van en Personal; las conjuntas o la caja del hogar, en el Hogar.
  7. Se retiran el "sobre personal privado dentro del hogar" y los movimientos privados en el hogar (D-024, puntos 1 a 3): el Hogar solo tiene lo compartido.
- **Razón:** seguimiento completo de las finanzas personales sin duplicar el modelo, y con el mismo aislamiento por RLS (el espacio personal tiene un solo miembro).

### D-031 — Sin pronóstico de gastos: sobres con tope y barra de gastado; Resumen como primera pestaña
- **Fecha:** 2026-10-10 · **Estado:** Firme
- **Revisa:** D-018 (ritmo por perfil, esperado del día y proyección).
- **Contexto (Gonzalo):** "habíamos eliminado el proceso de pronosticar gastos, por lo que los sobres no deben tener presupuestado % ni al inicio ni en días… solo serán sobres con un tope máximo de gasto y deben tener una barra que indique cuánto hemos gastado de este sobre y el total debe moverse en base a estos gastos".
- **Decisión:**
  1. Un sobre = nombre, grupo, ícono, color y **tope del período** (la asignación). No hay ritmo, perfil, porcentaje ni días, ni marcador de "esperado", ni proyección al cierre.
  2. Cada sobre muestra una **barra de gastado contra tope** (ok, cerca del tope, excedido). El total del espacio se mueve con los gastos.
  3. La **primera pestaña es Resumen**: totales con gráficos (dona de distribución y barras por sobre) y un **acceso rápido para agregar un gasto a un sobre**.
  4. La maqueta v1 está desactualizada en estos puntos; se actualiza la pantalla Resumen antes de construirla.
- **Impacto:** se retiran del backend y del frontend `pace_profile`, `pace_share` y `pace_days`.

### D-032 — Modelo canónico de Metodología; reconstrucción por capas
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Revisa:** D-022/D-028 (los cálculos siguen en `api`), D-030 (puntos 4 y 5), D-031 (se mantiene: sin pronóstico).
- **Contexto (Gonzalo):** "estamos trabajando cada módulo como aislado". Comparó el esquema con el diseño de `proyectos/Metodologia` (25 tablas, 262 comprobaciones).
- **Decisión:**
  1. Se adopta ese modelo como canónico, adaptado a Supabase. Solo `transactions` guarda hechos; saldos, avance y exigencia se calculan. Lo que se define una vez se versiona (montos fijos, reparto, sueldo).
  2. **Espacios:** Personal y Hogar como el mismo tenant (`households.kind`, D-030), en lugar de `household_id` nulo. Roles del Hogar: **owner y editor** (sin viewer).
  3. **Gastos del hogar:** se pagan desde la **cuenta conjunta del hogar**, financiada con aportes. Un aporte son dos transacciones unidas: salida personal y entrada al hogar. Se retiran "pagó X", el balance entre miembros y `settlements`.
  4. **Privacidad:** cada miembro ve **cuánto aporta cada uno**, nunca el sueldo ni qué porcentaje del sueldo representa.
  5. **Período:** mes calendario (`YYYY-MM`). Se retiran `cycle_start_day`, `income_lookahead_days` y las reglas de pago.
  6. **Solo Chile y solo CLP:** sin país ni moneda por usuario. USD y UF solo como conversión, con tasas de la CMF.
  7. **Reconstrucción desde cero** (no había datos reales): una migración base por capa. Orden: 1) identidad, espacios e invitaciones; 2) cuentas y sobres; 3) transacciones; 4) hogar, reparto y aportes; 5) automatización, recurrentes y metas. Se conservan los usuarios de Auth y su Hogar.
- **Razón:** un modelo integrado en vez de módulos que no se hablan; las pruebas de Metodología sirven de especificación.

### D-033 — Acceso con Google y con correo y clave
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Revisa:** D-027 (solo Google).
- **Decisión:** Google y correo con clave, con confirmación de correo obligatoria y clave de 8+ caracteres con letras y números. Quien entró con Google puede crear una clave desde Ajustes. Supabase vincula ambos métodos sobre la misma persona cuando el correo está verificado.
- **Pendiente:** con el envío por defecto de Supabase (plan Free), los correos solo llegan a miembros de la organización (unos 2 por hora) y las plantillas no se pueden cambiar. Para Ayleen y la familia hace falta SMTP propio (por ejemplo, Gmail con clave de aplicación, sin costo).

### D-034 — Sin agentes: el PM desarrolla en su sesión
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Revisa:** D-029 (equipo de agentes).
- **Contexto (Gonzalo):** "veo que los agentes gastan muchos tokens, así que vamos a cambiar la metodología".
- **Decisión:** Claude es PM y desarrolla el backend y el frontend de cada capa en una sola sesión, sin subagentes. Gonzalo es QA. Se mantienen los dos repos, una rama por capa y PR a `develop`, que se mergea con la aprobación de QA.
- **Razón:** cada agente partía de cero y releía todo el contexto; el PM ya lo tiene.

### D-035 — Capa 2: cuentas, sobres de gasto, primer ingreso y Home integrador
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Revisa:** D-032 (puntos 6 y 7: orden de capas y monedas), D-007 (tasas CMF).
- **Contexto (Gonzalo):** "es importante que los módulos no sean independientes entre sí, no crees tablas nuevas, la primera pantalla o home resume todos los módulos".
- **Decisión:**
  1. **Cuentas:** débito, crédito (saldo negativo = deuda) o solo seguimiento (fuera del presupuesto); sin efectivo. Banco opcional, de la lista de la CMF (función fija, sin tabla). Solo CLP.
  2. **Sobres solo de gasto:** controlan lo que se destina a cada cosa; el histórico muestra si te pasaste. No hay sobres de ingreso: el ingreso es un tipo de movimiento (`transactions.kind`).
  3. **Monto mensual por versiones** (`envelope_plans`) en **CLP o UF**; la UF se convierte con el valor del día 1 del mes. Un mes puede tener un asignado distinto (`envelope_months`) sin tocar el plan. USD no es prioridad.
  4. **Primer ingreso:** sueldo líquido y día de pago (`user_salaries`, privado), cuentas con su saldo de hoy (queda como transacción `opening`) y sobres sugeridos. El día de pago solo sirve para esperar el ingreso y avisar si no llegó; el período sigue siendo el mes calendario.
  5. **Sin tablas fuera del modelo canónico.** La única extra es `exchange_rates` (ya decidida en D-007), que llena la Edge Function `fx-sync` desde la CMF (respaldo mindicador.cl), llamada a diario por el workflow keepalive.
  6. **Home integrador:** cada capa agrega su resumen al Home (`api.home`) y enlaza a su detalle. Botón de perfil en la cabecera; "Metas" pasa a llamarse **Ahorros**.
  7. **Orden de capas:** 3) movimientos e histórico ("te sobraron X"); 4) metas y Ahorros (proyección en meses; una meta puede ligarse a una cuenta); luego reparto del hogar y automatización.

### D-036 — Capa 3: movimientos, histórico de sobres y cierre del mes
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Revisa:** D-035 (punto 7).
- **Decisión:**
  1. **Movimientos** en `transactions`: gasto (negativo, con sobre opcional), ingreso (positivo, sin sobre) y transferencia (dos filas unidas por `transfer_id`, en cuentas del mismo espacio). Pagar la tarjeta es una transferencia, así que el gasto cuenta en su sobre en la fecha de compra. "Dónde" es opcional (`payees`, con autocompletar).
  2. **Fechas:** se puede registrar con fecha de meses anteriores, nunca futura. Los cálculos se derivan, así que el cierre de un mes cambia si se completa después.
  3. **"Te sobraron X"** = ingresos menos gastos reales del mes (sin transferencias ni saldo inicial).
  4. **Sin arrastre:** cada sobre se reinicia cada mes con su monto fijo; lo que sobra o falta queda en el histórico.
  5. **Gastos sin sobre:** se permiten; el Home avisa y lleva a "Clasificar" (un toque por gasto).
  6. **Home:** suma el cierre del mes anterior, el aviso de gastos sin sobre, los últimos movimientos y "Llegó" en el aviso del sueldo (ingreso ya rellenado).
  7. Las transferencias entre Personal y Hogar quedan para la capa 4 (aportes).
  8. **Dinero sin cuenta** (QA de Gonzalo): cada espacio tiene un bolsillo "Sin cuenta" (`accounts.is_unassigned`) para el dinero que no se quiere asignar a una cuenta. Se crea al primer uso, solo cambia su saldo y no se renombra, archiva ni elimina. Así todo movimiento sigue viviendo en una cuenta.
  9. **Registro con contexto:** el "+" (y el botón de escritorio) llega con el sobre o la cuenta desde donde se entró (detalle del sobre o filtros de Movimientos, que viven en la URL).

### D-037 — Capa 4: Ahorros con metas, apartados y pozo del Hogar
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Revisa:** D-035 (punto 7). Tablas canónicas `goals` y `goal_contributions`, adaptadas.
- **Contexto (Gonzalo):** ahorra en Fintual con aportes mensuales que salen de su ingreso; para el viaje de marzo con Ayleen cada uno junta dinero en sus cuentas, mezclado con todo, o lo juntan en un monto común sabiendo cuánto puso cada uno; a veces no hay objetivo, "ahorramos lo más que podemos".
- **Decisión:**
  1. Una meta vive en un espacio. Nombre obligatorio; **objetivo opcional** en CLP o UF (convertido con la UF de hoy); fecha opcional; "cuánto destino al mes" en CLP.
  2. **Lo que llevas** = saldo de la **cuenta ligada** (opcional; p. ej. Fintual, que se alimenta con transferencias) + lo **apartado**.
  3. **Apartar** marca dinero que sigue en tus cuentas (opcionalmente en cuál: la cuenta muestra cuánto de su saldo está apartado); **usar** lo descuenta, sin pasar de lo apartado.
  4. **Pozo del Hogar:** en una meta del Hogar cada miembro aparta lo suyo; se ve el total y cuánto lleva cada uno (no la cuenta de origen del otro). Juntar el dinero no exige una cuenta.
  5. **Proyección:** con objetivo, "con $X al mes llegas en N meses (mes)", "para llegar a tiempo necesitas $Y al mes" y, con 3 meses de historia, el ritmo real. Sin objetivo: el ritmo y, con fecha, cuánto tendrán entonces.

### D-038 — Capa 5: aportes al Hogar (cierra el MVP)
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Revisa:** D-032 (reglas 3 a 7). Tablas canónicas `household_shares`, `household_contributions` y `contribution_outflows`; `envelopes.kind = 'contribution_out'`.
- **Decisión:**
  1. **Lo que el Hogar necesita al mes** = lo asignado a sus sobres "gasto fijo del hogar" (`is_mandatory`, en CLP o UF).
  2. **Reparto por versión:** cada miembro acepta la propuesta o fija su %. La propuesta reparte lo no fijado en proporción a los sueldos del mes; si falta alguno, en partes iguales. Los % fijos no pueden pasar de 100%. Solo se ven porcentajes y montos, nunca sueldos (límite conocido: con dos miembros se puede estimar).
  3. **Aporte** = gasto en una cuenta personal (sobre "Aporte al hogar", cuyo asignado es lo que te toca) + ingreso en una cuenta del Hogar (o su dinero sin cuenta), unidos. El Hogar ve quién y cuánto, no la cuenta de origen. No se editan por separado: se anulan desde el aporte, y solo quien aportó.
  4. **Pantallas:** "Aportes al hogar" (en el menú solo si hay Hogar) y una tarjeta en el Home: en Personal, lo que te falta; en el Hogar, lo que falta entre todos.
- **Pendiente (después del MVP):** aporte automático mensual (`contribution_plans`) y aviso al cambiar un sueldo.

### D-039 — Sobres de pago único y "Pagar"
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Contexto (Gonzalo, QA):** suscripciones, arriendo y cuentas se pagan una vez al mes; registrarlos debe ser un toque.
- **Decisión:**
  1. `envelopes.pays_once` (columna, no tabla nueva). Los sugeridos la traen en Suscripciones, Vivienda y Servicios.
  2. Mientras lo gastado no cubra lo asignado del mes, el sobre ofrece **Pagar** (Presupuesto y detalle del sobre, solo el mes actual): un gasto de hoy por lo que falta, en la cuenta con que se pagó la última vez (o la primera abierta, o sin cuenta). Monto y cuenta editables. Cubierto, muestra "Pagado".
  3. El Home (tarjeta Presupuesto) avisa cuántos pagos quedan y por cuánto.

### D-040 — Sobres fijos visibles, eliminar sobres con gastos y saldo antes de aportar
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Contexto (Gonzalo, QA):** Aportes decía que el Hogar necesita $380.000 sin que se viera de dónde salía; un sobre creado por error no se encontraba cómo borrar; al aportar no se sabía cómo quedaba la cuenta.
- **Decisión:**
  1. Presupuesto muestra el total de cada grupo y, en el Hogar, la tarjeta "Gastos fijos del hogar" (lleva a Aportes). Aportes explica que es la suma de los sobres fijos y lleva a ellos.
  2. "Eliminar sobre" en el detalle del sobre. Sin gastos, confirma. Con gastos, se elige: pasarlos a otro sobre, dejarlos sin sobre (se clasifican después) o eliminarlos con el sobre. El sobre "Aporte al hogar" no se elimina.
  3. En Personal, el sobre "Aporte al hogar" dice "Te falta aportar $X" o "Aportado este mes" y lleva a Aportes.
  4. Aportar y Pagar muestran, antes de confirmar, el saldo de hoy → el saldo después de cada cuenta, y avisan si una de débito queda en negativo.

### D-041 — Metas con cuenta: Depositar y Retirar son transferencias
- **Fecha:** 2026-10-13 · **Estado:** Firme
- **Revisa:** D-037 (punto 3).
- **Contexto (Gonzalo, QA):** en una meta ligada a Fintual, "Apartar" pedía dónde queda el dinero pero no de dónde sale, y no registraba la salida.
- **Decisión:**
  1. Meta **con cuenta ligada:** los botones son **Depositar** y **Retirar**. Cada uno es una transferencia (`create_transfer`) entre la cuenta ligada y otra del mismo espacio (o sin cuenta), con nota "Ahorro: {meta}" o "Retiro: {meta}". Queda en Movimientos, la meta avanza con el saldo y antes de confirmar se ve cómo quedan las dos cuentas.
  2. Meta **sin cuenta:** se mantienen Apartar y Usar (marcar dinero que sigue en tu cuenta), con textos que lo aclaran y la sugerencia de ligar una cuenta para mover el dinero de verdad.
  3. Sin cambios en la base: los apartados antiguos de metas con cuenta siguen sumando y se pueden borrar desde la meta.

### D-042 — Sobres ordenables y reparto de una cuenta entre metas
- **Fecha:** 2026-10-19 · **Estado:** Firme
- **Revisa:** D-037 (punto 2) y D-041.
- **Decisión:**
  1. **Ordenar sobres (Finan-036):** sin modo ni botón. Se mantiene apretado un sobre (dedo o mouse, 300 ms) y se arrastra, también a otro grupo. Un toque sigue abriendo el sobre. Se guarda con `api.reorder_envelopes` (`sort_order` y `group_id`). Los grupos se mueven igual, manteniendo apretado su nombre (`api.reorder_envelope_groups`).
  2. **Una cuenta, varias metas (Finan-037):** lo que lleva una meta ligada ya no es el saldo completo de la cuenta. Cada meta tiene un monto **asignado** en la cuenta, que son apartados con `account_id` igual a la cuenta. Una meta por cuenta **recibe el resto** (`goals.takes_remainder`); si ninguna lo recibe, sobra un monto **sin asignar**. Lo asignado no pasa del saldo.
  3. Depositar o retirar en una cuenta compartida asigna o desasigna a esa meta en la misma operación (`api.goal_transfer`).
  4. Las metas que ya tenían cuenta pasan a "recibir el resto". Así una cuenta con una sola meta se ve igual, y se corrige la doble suma cuando había apartados en la misma cuenta.
- **Tickets futuros** (cartolas, rendimiento, correos del banco): en `proyectos/Metodologia/tickets`, Finan-039 a 041. Las cuotas (Finan-038) quedaron en D-043.

### D-043 — Compras en cuotas con tarjeta de crédito
- **Fecha:** 2026-10-20 · **Estado:** Firme
- **Completa:** D-009 (cuotas en el período de su facturación).
- **Decisión:**
  1. **Sin tabla nueva.** La compra es un solo movimiento por el total, y sabe en cuántas cuotas se paga (`transactions.installments`, de 2 a 48) y en qué mes se factura la primera (`transactions.installments_from`). Solo un gasto en tarjeta de crédito va en cuotas.
  2. **Deuda y presupuesto:** la tarjeta debe el total desde el día de la compra. El presupuesto, el Home, el flujo y el histórico cuentan cada cuota en el mes en que se factura. Todo sale de un solo cálculo, la vista `public.monthly_spending`. Las cuotas se derivan; nunca se guardan filas futuras.
  3. **Cuota:** es el total dividido en partes iguales, y la última absorbe el redondeo. Con interés se ingresa el valor de la cuota y el total pasa a ser cuotas × cuota.
  4. **Primera cuota:** cada tarjeta guarda su día de facturación (`accounts.statement_day`). Lo comprado hasta ese día se factura ese mes, y lo comprado después, el siguiente; sin día de facturación, el mes siguiente. Siempre se puede cambiar, entre el mes de la compra y 12 meses después.
  5. **Dónde se ve:**
     - En Movimientos, la compra aparece una vez, por el total, el día en que se hizo. Cada mes con cuota muestra "Cuotas de este mes", y "Salió" cuenta solo la cuota.
     - En Cuentas, cada tarjeta muestra su deuda total y las compras en curso.
     - En el Home aparece "Cuotas este mes · el próximo".
- **Fuera de alcance:** prepagar cuotas, la fecha de pago y la vista de liquidez, devoluciones, y separar el interés como gasto aparte. Tampoco se registran compras en cuotas que ya venían de antes (no hay ninguna).

### D-044 — Tarjetas de crédito aparte de tu dinero, con cupo; tema elegido por la persona
- **Fecha:** 2026-10-20 · **Estado:** Firme
- **Revisa:** D-009 (el saldo ya no resta la deuda) y el modo oscuro de la tanda visual.
- **Decisión:**
  1. **Saldo = tu dinero:** "Saldo en cuentas" (Home), "Saldo para el presupuesto" (Cuentas), el saldo del flujo y el saldo día a día suman débito y dinero sin cuenta. La deuda de las tarjetas va aparte.
  2. **Cupo:** cada tarjeta puede guardar su cupo total (`accounts.credit_limit`). Lo disponible es el cupo menos la deuda. Cuentas muestra por tarjeta "Debes $X", una barra de cupo usado y "Disponible $Y de $Z". El Home muestra la deuda en tarjetas y el cupo disponible.
  3. **Pagar la tarjeta** sigue siendo una transferencia (D-009): sale de tu dinero y baja la deuda, y aparece en las dos cuentas. No cuenta como gasto otra vez, porque las compras y las cuotas ya contaron en el presupuesto. El botón "Pagar" propone lo del mes (las cuotas que se facturan más las compras de una vez) o toda la deuda.
  4. **Tema:** la app parte en claro. La persona elige Claro, Oscuro o "Teléfono" (sigue al sistema) en el menú del perfil. Antes seguía al sistema por defecto, y un iPhone en oscuro dejaba la app en oscuro sin que nadie lo eligiera.

### D-045 — Sobre de tarjeta en Presupuesto y "Créditos" en el Home
- **Fecha:** 2026-10-20 · **Estado:** Firme
- **Revisa:** D-044 (punto 2: el detalle de la tarjeta deja Cuentas).
- **Decisión:**
  1. **Sobre de tarjeta:** cada tarjeta de crédito tiene un sobre propio en Presupuesto, en el grupo "Tarjetas", con el cupo como tope y el cupo usado (la deuda) como lo gastado. Cada compra usa cupo y cada pago lo libera.
     - Se arma solo desde la tarjeta: no hay filas nuevas, así que no se descuadra al renombrarla o archivarla.
     - No suma a los totales del mes ni se elige al registrar un gasto, porque las compras ya cuentan en su sobre de siempre. Si sumara, el presupuesto contaría dos veces.
     - Una tarjeta sin cupo muestra "Agrega el cupo".
  2. **Página de la tarjeta** (`/tarjetas/:id`): cupo disponible, Pagar, Registrar compra, las cuotas de los próximos 6 meses, las compras en cuotas y los movimientos del mes.
  3. **Home, tarjeta "Créditos":** lo que debes, el cupo disponible, el cupo usado de cada tarjeta y un gráfico de barras de las cuotas que se facturan los próximos 6 meses. Es una sola serie, sin leyenda, y solo rotula el mes actual y el mayor.
  4. **Cuentas:** la tarjeta queda solo en la lista, con "Debes $X". Su cupo, sus cuotas y Pagar están en el sobre de tarjeta.

### D-046 — Excel generado en el dispositivo
- **Fecha:** 2026-11-06 · **Estado:** Firme
- **Decisión:**
  1. **El Excel se arma en el dispositivo** con los datos que la app ya lee. No hay endpoint de exportación ni archivos en el servidor, y el costo sigue en USD 0.
  2. **write-excel-file** (MIT, una sola dependencia) escribe el archivo con estilos: encabezado con el color de la app, bordes, filas alternadas, totales destacados y montos en verde o rojo. SheetJS se probó primero, pero su versión gratuita no escribe estilos y la de npm (0.18.5) está abandonada y con vulnerabilidades. La librería se carga con `import()` solo al exportar.
  3. **Leer cartolas** (Finan-039) es otra pieza: Excel o CSV con un lector aparte (por definir; los bancos todavía entregan .xls antiguo) y PDF con pdf.js.
  4. **El PDF de la cartola** (BancoEstado lo entrega con clave) se abre en el dispositivo con pdf.js. La clave se pide en el momento y no se guarda ni se envía. Mandarla al servidor, aunque sea hasheada, no serviría: con un hash no se descifra el PDF, y el servidor tendría que recibir la cartola completa.

