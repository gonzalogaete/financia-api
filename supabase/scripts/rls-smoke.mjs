// Prueba de humo del aislamiento entre hogares contra un proyecto Supabase real (solo dev).
// Crea 2 usuarios temporales, prueba la API como cada uno y limpia todo al final.
//
// Uso (PowerShell, sin dejar las keys en el historial; ojo: la secret key requiere --reveal):
//   $k = npx supabase projects api-keys --project-ref <ref> --reveal -o json | ConvertFrom-Json
//   $env:SUPABASE_URL='https://<ref>.supabase.co'
//   $env:SUPABASE_PUBLISHABLE_KEY=($k | ? type -eq 'publishable')[0].api_key
//   $env:SUPABASE_SECRET_KEY=($k | ? type -eq 'secret')[0].api_key
//   node supabase/scripts/rls-smoke.mjs
// Se complementa con pgTAP en Finan-009; se mantiene como verificación end-to-end vía la API.
// Cubre: hogares y miembros (Finan-008), el núcleo del presupuesto (Finan-013) y la API pública
// del esquema api (issue #1: me, my_households, create_household, login solo Google) y los
// espacios Personal y Hogar (issue #3, D-030), las cuentas por espacio (issue #5) y la gestión
// del hogar (issue #9), los sobres (issue #12), el presupuesto del mes (issue #14) y los gastos
// y el Resumen (issue #17, D-031).
// Desde el #9: máx. 20 casos borde por ticket.

const { SUPABASE_URL: url, SUPABASE_PUBLISHABLE_KEY: pub, SUPABASE_SECRET_KEY: secret } = process.env
if (!url || !pub || !secret) {
  console.error('Faltan SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY o SUPABASE_SECRET_KEY')
  process.exit(2)
}
if (url.includes('lityigwgckenirueblao')) {
  console.error('Este script no se corre contra producción.')
  process.exit(2)
}

let failures = 0
const check = (name, ok, detail = '') => {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${ok || !detail ? '' : `  → ${detail}`}`)
  if (!ok) failures++
}

// profile: esquema de PostgREST al que va la petición (por ejemplo 'api'); por defecto, public.
async function api(path, { method = 'GET', key = pub, token, body, prefer, profile } = {}) {
  const headers = { apikey: key, 'Content-Type': 'application/json' }
  if (token) headers.Authorization = `Bearer ${token}`
  if (prefer) headers.Prefer = prefer
  if (profile) headers[method === 'GET' ? 'Accept-Profile' : 'Content-Profile'] = profile
  const res = await fetch(`${url}${path}`, { method, headers, body: body && JSON.stringify(body) })
  const text = await res.text()
  let data
  try {
    data = text ? JSON.parse(text) : null
  } catch {
    data = text
  }
  return { status: res.status, data }
}

const rand = () => crypto.randomUUID().replaceAll('-', '')
const users = []
const households = []

async function createUser(label) {
  const email = `rls-smoke-${label}-${rand().slice(0, 8)}@example.com`
  const password = rand()
  const created = await api('/auth/v1/admin/users', {
    method: 'POST',
    key: secret,
    body: { email, password, email_confirm: true, user_metadata: { full_name: `Smoke ${label}` } },
  })
  if (created.status >= 300) throw new Error(`No se pudo crear usuario ${label}: ${created.status}`)
  users.push(created.data.id)
  const token = await signIn(label, email, password)
  // Su espacio Personal (lo crea el registro) también se limpia al final.
  const me = await rpc('me', { token })
  if (me.data?.[0]?.personal_space_id) households.push(me.data[0].personal_space_id)
  return { id: created.data.id, email, token }
}

// Con el proveedor de correo desactivado (D-027) el login con contraseña se rechaza; en ese caso
// la sesión se obtiene con un enlace generado por el Admin API (sin enviar correos).
async function signIn(label, email, password) {
  const session = await api('/auth/v1/token?grant_type=password', {
    method: 'POST',
    body: { email, password },
  })
  if (session.status < 300) return session.data.access_token
  if (session.data?.error_code !== 'email_provider_disabled') {
    throw new Error(`No se pudo iniciar sesión ${label}: ${session.status}`)
  }
  const link = await api('/auth/v1/admin/generate_link', {
    method: 'POST',
    key: secret,
    body: { type: 'magiclink', email },
  })
  const tokenHash = link.data?.hashed_token ?? link.data?.properties?.hashed_token
  if (link.status >= 300 || !tokenHash) {
    throw new Error(`No se pudo generar el enlace de ${label}: ${link.status}`)
  }
  const verified = await api('/auth/v1/verify', {
    method: 'POST',
    body: { type: 'magiclink', token_hash: tokenHash },
  })
  if (verified.status >= 300 || !verified.data?.access_token) {
    throw new Error(`No se pudo verificar el enlace de ${label}: ${verified.status} ${verified.data?.error_code ?? ''}`)
  }
  return verified.data.access_token
}

const rpc = (fn, opts = {}) => api(`/rest/v1/rpc/${fn}`, { method: 'POST', profile: 'api', body: {}, ...opts })

try {
  const a = await createUser('a')
  const b = await createUser('b')

  const profA = await api(`/rest/v1/profiles?select=id,display_name&id=eq.${a.id}`, { token: a.token })
  check('trigger crea el perfil al registrarse', profA.data?.[0]?.display_name === 'Smoke a')

  // ── API pública (issue #1) ──────────────────────────────────────────────────
  const meA = await rpc('me', { token: a.token })
  check(
    'api.me() devuelve al usuario A (perfil y correo del JWT)',
    meA.status === 200 &&
      meA.data?.length === 1 &&
      meA.data[0].id === a.id &&
      meA.data[0].email === a.email &&
      meA.data[0].display_name === 'Smoke a',
    JSON.stringify(meA.data),
  )

  // ── Espacios Personal y Hogar (issue #3, D-030) ─────────────────────────────
  const meB = await rpc('me', { token: b.token })
  const pA = meA.data?.[0]?.personal_space_id
  const pB = meB.data?.[0]?.personal_space_id

  const spacesA0 = await rpc('my_spaces', { token: a.token })
  check(
    'usuario nuevo: exactamente 1 espacio, el Personal (owner, 1 miembro), y api.me() lo apunta',
    spacesA0.status === 200 &&
      spacesA0.data?.length === 1 &&
      spacesA0.data[0].id === pA &&
      spacesA0.data[0].kind === 'personal' &&
      spacesA0.data[0].name === 'Personal' &&
      spacesA0.data[0].role === 'owner' &&
      spacesA0.data[0].member_count === 1,
    JSON.stringify(spacesA0.data),
  )
  check('A y B tienen espacios personales distintos', Boolean(pA && pB) && pA !== pB)

  const myA0 = await rpc('my_households', { token: a.token })
  check('sin hogar, api.my_households() está vacío (no incluye el Personal)', myA0.status === 200 && myA0.data?.length === 0)

  const groupsPA = await api(`/rest/v1/category_groups?select=kind&household_id=eq.${pA}`, { token: a.token })
  check(
    'el espacio personal nace con 3 grupos (sin grupo personal)',
    groupsPA.data?.length === 3 && groupsPA.data.every((g) => g.kind !== 'personal'),
    JSON.stringify(groupsPA.data),
  )

  const joinPA = await api('/rest/v1/household_members', {
    method: 'POST',
    token: b.token,
    body: { household_id: pA, user_id: b.id, role: 'member' },
  })
  check('B no puede unirse al espacio personal de A', joinPA.status >= 400)
  const joinPAsecret = await api('/rest/v1/household_members', {
    method: 'POST',
    key: secret,
    body: { household_id: pA, user_id: b.id, role: 'member' },
  })
  check(
    'ni con la secret key se agrega un segundo miembro a un espacio personal (23514)',
    joinPAsecret.status >= 400 && joinPAsecret.data?.code === '23514',
    `${joinPAsecret.status} ${JSON.stringify(joinPAsecret.data)}`,
  )

  const accPB = await api('/rest/v1/accounts', {
    method: 'POST',
    token: b.token,
    body: { household_id: pB, owner_id: b.id, bank: 'BancoEstado', type: 'debit', name: 'CuentaRUT' },
    prefer: 'return=representation',
  })
  check('B crea una cuenta en su espacio personal', accPB.status === 201, JSON.stringify(accPB.data))
  for (const table of ['households', 'accounts', 'category_groups', 'categories']) {
    const col = table === 'households' ? 'id' : 'household_id'
    const r = await api(`/rest/v1/${table}?select=${col}&${col}=eq.${pB}`, { token: a.token })
    check(`A no lee ${table} del espacio personal de B`, Array.isArray(r.data) && r.data.length === 0)
  }

  const emptyName = await rpc('create_household', { token: a.token, body: { p_name: '   ' } })
  check(
    'api.create_household con nombre vacío falla (22023)',
    emptyName.status >= 400 && emptyName.data?.code === '22023',
    JSON.stringify(emptyName.data),
  )

  const ha = await rpc('create_household', { token: a.token, body: { p_name: 'Hogar A' } })
  const hb = await rpc('create_household', { token: b.token, body: { p_name: 'Hogar B' } })
  const hA = ha.data?.[0]?.id
  const hB = hb.data?.[0]?.id
  households.push(hA, hB)
  check(
    'api.create_household crea el hogar con A como owner',
    ha.status === 200 &&
      ha.data?.length === 1 &&
      ha.data[0].name === 'Hogar A' &&
      ha.data[0].role === 'owner' &&
      ha.data[0].member_count === 1 &&
      typeof ha.data[0].created_at === 'string',
    JSON.stringify(ha.data),
  )
  check('api.create_household funciona para B', hb.status === 200 && hb.data?.[0]?.role === 'owner')

  const secondA = await rpc('create_household', { token: a.token, body: { p_name: 'Otro hogar' } })
  check(
    'un segundo api.create_household falla (P0001, "Ya perteneces a un hogar")',
    secondA.status >= 400 && secondA.data?.code === 'P0001' && secondA.data?.message === 'Ya perteneces a un hogar',
    JSON.stringify(secondA.data),
  )

  const myA = await rpc('my_households', { token: a.token })
  check(
    'api.my_households() de A muestra solo su hogar',
    myA.status === 200 && myA.data?.length === 1 && myA.data[0].id === hA && myA.data[0].role === 'owner',
    JSON.stringify(myA.data),
  )
  const myB = await rpc('my_households', { token: b.token })
  check(
    'api.my_households() de B no muestra el hogar de A',
    myB.status === 200 && myB.data?.length === 1 && myB.data[0].id === hB,
    JSON.stringify(myB.data),
  )

  const spacesA = await rpc('my_spaces', { token: a.token })
  check(
    'con hogar, api.my_spaces() de A devuelve 2 espacios: Personal primero y luego el hogar',
    spacesA.data?.length === 2 &&
      spacesA.data[0].id === pA &&
      spacesA.data[0].kind === 'personal' &&
      spacesA.data[1].id === hA &&
      spacesA.data[1].kind === 'shared',
    JSON.stringify(spacesA.data),
  )

  for (const [fn, body] of [['me', {}], ['my_spaces', {}], ['my_households', {}], ['create_household', { p_name: 'anon' }]]) {
    const r = await rpc(fn, { body })
    check(`anónimo no ejecuta api.${fn}()`, r.status >= 400 && r.data?.code === '42501', `${r.status} ${JSON.stringify(r.data)}`)
  }

  const listA = await api('/rest/v1/households?select=id,name', { token: a.token })
  check(
    'A ve solo sus espacios (Personal y su hogar)',
    listA.data?.length === 2 && listA.data.every((h) => h.id === hA || h.id === pA),
    JSON.stringify(listA.data),
  )

  const readB = await api(`/rest/v1/households?select=id&id=eq.${hB}`, { token: a.token })
  check('A no puede leer el hogar de B', Array.isArray(readB.data) && readB.data.length === 0)

  const patchB = await api(`/rest/v1/households?id=eq.${hB}`, {
    method: 'PATCH',
    token: a.token,
    body: { name: 'hackeado' },
    prefer: 'return=representation',
  })
  check('A no puede modificar el hogar de B', Array.isArray(patchB.data) && patchB.data.length === 0)

  const insertDirect = await api('/rest/v1/households', {
    method: 'POST',
    token: a.token,
    body: { name: 'directo' },
  })
  check('insert directo en households está prohibido', insertDirect.status >= 400)

  const membersA = await api('/rest/v1/household_members?select=household_id,user_id,role', {
    token: a.token,
  })
  check(
    'A ve solo los miembros de sus espacios (él mismo, como owner, en Personal y hogar)',
    membersA.data?.length === 2 &&
      membersA.data.every((m) => m.role === 'owner' && m.user_id === a.id && (m.household_id === hA || m.household_id === pA)),
    JSON.stringify(membersA.data),
  )

  const joinB = await api('/rest/v1/household_members', {
    method: 'POST',
    token: a.token,
    body: { household_id: hB, user_id: a.id, role: 'owner' },
  })
  check('A no puede meterse como miembro del hogar de B', joinB.status >= 400)

  const profilesA = await api('/rest/v1/profiles?select=id', { token: a.token })
  check(
    'A no ve el perfil de B (no comparten hogar)',
    profilesA.data?.length === 1 && profilesA.data[0].id === a.id,
  )

  const anonList = await api('/rest/v1/households?select=id')
  check(
    'anónimo no lee hogares',
    anonList.status >= 400 || (Array.isArray(anonList.data) && anonList.data.length === 0),
  )

  const anonRpc = await api('/rest/v1/rpc/create_household', {
    method: 'POST',
    body: { p_name: 'anon' },
  })
  check('anónimo no puede crear hogares', anonRpc.status >= 400)

  const renameOwn = await api(`/rest/v1/households?id=eq.${hA}`, {
    method: 'PATCH',
    token: a.token,
    body: { name: 'Hogar A renombrado' },
    prefer: 'return=representation',
  })
  check('el owner sí puede renombrar su hogar', renameOwn.data?.[0]?.name === 'Hogar A renombrado')

  // ── Núcleo del presupuesto (Finan-013) ──────────────────────────────────────

  const groupsA = await api(`/rest/v1/category_groups?select=id,kind&household_id=eq.${hA}`, {
    token: a.token,
  })
  check(
    'el hogar nace con 3 grupos (sin grupo personal, D-030)',
    groupsA.data?.length === 3 && groupsA.data.every((g) => g.kind !== 'personal'),
    JSON.stringify(groupsA.data),
  )
  const gVar = groupsA.data.find((g) => g.kind === 'variable').id

  const catsHA0 = await api(`/rest/v1/categories?select=id&household_id=eq.${hA}`, { token: a.token })
  check('el hogar nace sin sobres personales', Array.isArray(catsHA0.data) && catsHA0.data.length === 0)

  const accA = await api('/rest/v1/accounts', {
    method: 'POST',
    token: a.token,
    body: { household_id: hA, bank: 'Banco de Chile', type: 'debit', name: 'Cuenta corriente' },
    prefer: 'return=representation',
  })
  check('A crea una cuenta en su hogar', accA.status === 201, JSON.stringify(accA.data))
  const accountA = accA.data[0].id

  const catA = await api('/rest/v1/categories', {
    method: 'POST',
    token: a.token,
    body: { household_id: hA, group_id: gVar, name: 'Supermercado' },
    prefer: 'return=representation',
  })
  check('A crea un sobre compartido', catA.status === 201, JSON.stringify(catA.data))
  const superA = catA.data[0].id

  const catPrivDirect = await api('/rest/v1/categories', {
    method: 'POST',
    token: a.token,
    body: { household_id: hA, group_id: gVar, name: 'Privado', visibility: 'private', owner_id: a.id },
  })
  check('no se crean sobres privados por la API (D-030)', catPrivDirect.status >= 400)

  const periodA = await api('/rest/v1/rpc/ensure_period', {
    method: 'POST',
    token: a.token,
    body: { p_household_id: hA, p_date: '2026-10-07' },
  })
  check(
    'ensure_period crea el período de octubre',
    periodA.data?.starts_on === '2026-10-01' && periodA.data?.ends_on === '2026-10-31',
    JSON.stringify(periodA.data),
  )
  const periodIdA = periodA.data.id

  const periodAgain = await api('/rest/v1/rpc/ensure_period', {
    method: 'POST',
    token: a.token,
    body: { p_household_id: hA, p_date: '2026-10-20' },
  })
  check('ensure_period es idempotente dentro del período', periodAgain.data?.id === periodIdA)

  const periodByB = await api('/rest/v1/rpc/ensure_period', {
    method: 'POST',
    token: b.token,
    body: { p_household_id: hA, p_date: '2026-10-07' },
  })
  check('B no puede crear períodos en el hogar de A', periodByB.status >= 400)

  const periodDirect = await api('/rest/v1/budget_periods', {
    method: 'POST',
    token: a.token,
    body: { household_id: hA, starts_on: '2027-01-01', ends_on: '2027-01-31' },
  })
  check('insert directo en budget_periods está prohibido', periodDirect.status >= 400)

  const alloc = await api('/rest/v1/budget_allocations', {
    method: 'POST',
    token: a.token,
    body: { household_id: hA, period_id: periodIdA, category_id: superA, amount: 420000 },
  })
  check('A asigna monto a su sobre', alloc.status === 201, JSON.stringify(alloc.data))

  const txShared = await api('/rest/v1/transactions', {
    method: 'POST',
    token: a.token,
    body: {
      household_id: hA,
      kind: 'expense',
      account_id: accountA,
      category_id: superA,
      amount: 18490,
      occurred_on: '2026-10-07',
      merchant: 'Líder',
    },
    prefer: 'return=representation',
  })
  check(
    'A registra un gasto compartido (amount_clp = amount, created_by = A)',
    txShared.status === 201 &&
      txShared.data[0].amount_clp === 18490 &&
      txShared.data[0].created_by === a.id &&
      txShared.data[0].paid_by === a.id,
    JSON.stringify(txShared.data),
  )
  const txSharedId = txShared.data[0].id

  const txPrivate = await api('/rest/v1/transactions', {
    method: 'POST',
    token: a.token,
    body: { household_id: hA, kind: 'expense', category_id: superA, amount: 15990, visibility: 'private', occurred_on: '2026-10-06' },
  })
  check(
    'no se registran movimientos privados en el hogar (D-030, 23514)',
    txPrivate.status >= 400 && txPrivate.data?.code === '23514',
    `${txPrivate.status} ${JSON.stringify(txPrivate.data)}`,
  )

  const privInShared = await api('/rest/v1/transactions', {
    method: 'POST',
    token: a.token,
    body: { household_id: hA, kind: 'expense', category_id: superA, amount: 1, visibility: 'private' },
  })
  check('un gasto privado no puede ir a un sobre compartido', privInShared.status >= 400)

  const txPersonal = await api('/rest/v1/transactions', {
    method: 'POST',
    token: a.token,
    body: { household_id: pA, kind: 'income', amount: 5990, occurred_on: '2026-10-06' },
    prefer: 'return=representation',
  })
  check('A registra un ingreso en su espacio Personal', txPersonal.status === 201, JSON.stringify(txPersonal.data))
  const txPersonalByB = await api(`/rest/v1/transactions?select=id&household_id=eq.${pA}`, { token: b.token })
  check('B no ve los gastos del espacio Personal de A', Array.isArray(txPersonalByB.data) && txPersonalByB.data.length === 0)

  const usdNoRate = await api('/rest/v1/transactions', {
    method: 'POST',
    token: a.token,
    body: {
      household_id: hA,
      kind: 'expense',
      category_id: superA,
      amount: 1000,
      currency: 'USD',
      occurred_on: '1990-01-01',
    },
  })
  check('un gasto en USD sin tasa disponible se rechaza', usdNoRate.status >= 400)

  const usdWithRate = await api('/rest/v1/transactions', {
    method: 'POST',
    token: a.token,
    body: {
      household_id: hA,
      kind: 'expense',
      category_id: superA,
      amount: 1050,
      currency: 'USD',
      fx_rate: 967.79,
      occurred_on: '2026-10-07',
    },
    prefer: 'return=representation',
  })
  check(
    'US$10,50 a $967,79 → amount_clp = 10.162',
    usdWithRate.data?.[0]?.amount_clp === 10162,
    JSON.stringify(usdWithRate.data),
  )

  const spoofAuthor = await api('/rest/v1/transactions', {
    method: 'POST',
    token: a.token,
    body: { household_id: hA, kind: 'expense', category_id: superA, amount: 1, created_by: b.id },
  })
  check('el cliente no puede fijar created_by', spoofAuthor.status >= 400)

  // B contra los datos de A
  for (const table of ['accounts', 'categories', 'category_groups', 'budget_periods', 'budget_allocations', 'transactions']) {
    const r = await api(`/rest/v1/${table}?select=household_id&household_id=eq.${hA}`, {
      token: b.token,
    })
    check(`B no lee ${table} del hogar de A`, Array.isArray(r.data) && r.data.length === 0)
  }

  const bIntoA = await api('/rest/v1/transactions', {
    method: 'POST',
    token: b.token,
    body: { household_id: hA, kind: 'expense', category_id: superA, amount: 1 },
  })
  check('B no puede registrar gastos en el hogar de A', bIntoA.status >= 400)

  const groupsB = await api(`/rest/v1/category_groups?select=id,kind&household_id=eq.${hB}`, {
    token: b.token,
  })
  const gVarB = groupsB.data.find((g) => g.kind === 'variable').id
  const catB = await api('/rest/v1/categories', {
    method: 'POST',
    token: b.token,
    body: { household_id: hB, group_id: gVarB, name: 'Ocio' },
    prefer: 'return=representation',
  })
  const crossAccount = await api('/rest/v1/transactions', {
    method: 'POST',
    token: b.token,
    body: {
      household_id: hB,
      kind: 'expense',
      account_id: accountA,
      category_id: catB.data[0].id,
      amount: 1,
    },
  })
  check('B no puede usar la cuenta de A en su hogar (FK compuesta)', crossAccount.status >= 400)

  const crossCategory = await api('/rest/v1/categories', {
    method: 'POST',
    token: b.token,
    body: { household_id: hB, group_id: gVar, name: 'Colado' },
  })
  check('B no puede crear un sobre en un grupo de A (FK compuesta)', crossCategory.status >= 400)

  const patchTxB = await api(`/rest/v1/transactions?id=eq.${txSharedId}`, {
    method: 'PATCH',
    token: b.token,
    body: { amount: 1 },
    prefer: 'return=representation',
  })
  check('B no puede modificar gastos de A', Array.isArray(patchTxB.data) && patchTxB.data.length === 0)

  // Un segundo miembro en el hogar de A (se agrega con la secret key: las invitaciones son de Finan-027)
  const c = await createUser('c')
  const joinC = await api('/rest/v1/household_members', {
    method: 'POST',
    key: secret,
    body: { household_id: hA, user_id: c.id, role: 'member' },
  })
  check('(setup) C se une al hogar de A', joinC.status === 201, JSON.stringify(joinC.data))

  const myC = await rpc('my_households', { token: c.token })
  check(
    'api.my_households() de C: el hogar de A, rol member, 2 miembros',
    myC.data?.length === 1 && myC.data[0].id === hA && myC.data[0].role === 'member' && myC.data[0].member_count === 2,
    JSON.stringify(myC.data),
  )
  const createC = await rpc('create_household', { token: c.token, body: { p_name: 'Hogar C' } })
  check('C, ya miembro de un hogar, no puede crear otro (P0001)', createC.data?.code === 'P0001', JSON.stringify(createC.data))

  const txSeenByC = await api(`/rest/v1/transactions?select=id,visibility&household_id=eq.${hA}`, {
    token: c.token,
  })
  check(
    'C ve los gastos compartidos del hogar de A',
    txSeenByC.data?.length === 2 && txSeenByC.data.every((t) => t.visibility === 'shared'),
    JSON.stringify(txSeenByC.data),
  )

  const catsHAbyC = await api(`/rest/v1/categories?select=id,visibility&household_id=eq.${hA}`, { token: c.token })
  check(
    'unirse al hogar no crea un sobre personal (D-030)',
    catsHAbyC.data?.length === 1 && catsHAbyC.data[0].id === superA,
    JSON.stringify(catsHAbyC.data),
  )

  const spacesC = await rpc('my_spaces', { token: c.token })
  check(
    'api.my_spaces() de C: su Personal y el hogar de A (member, 2 miembros)',
    spacesC.data?.length === 2 &&
      spacesC.data[0].kind === 'personal' &&
      spacesC.data[0].id !== pA &&
      spacesC.data[1].id === hA &&
      spacesC.data[1].role === 'member' &&
      spacesC.data[1].member_count === 2,
    JSON.stringify(spacesC.data),
  )
  const pAbyC = await api(`/rest/v1/transactions?select=id&household_id=eq.${pA}`, { token: c.token })
  check(
    'C, miembro del hogar de A, no ve el espacio Personal de A',
    Array.isArray(pAbyC.data) && pAbyC.data.length === 0,
  )

  const hideTx = await api(`/rest/v1/transactions?id=eq.${txSharedId}`, {
    method: 'PATCH',
    token: c.token,
    body: { visibility: 'private', category_id: null },
  })
  check('C no puede volver privado un gasto de A', hideTx.status >= 400)

  const editTx = await api(`/rest/v1/transactions?id=eq.${txSharedId}`, {
    method: 'PATCH',
    token: c.token,
    body: { amount: 18500, paid_by: c.id },
    prefer: 'return=representation',
  })
  check(
    'C sí puede corregir un gasto compartido del hogar',
    editTx.data?.[0]?.amount_clp === 18500 && editTx.data[0].created_by === a.id,
    JSON.stringify(editTx.data),
  )

  const payRuleC = await api('/rest/v1/member_pay_rules', {
    method: 'POST',
    token: c.token,
    body: { household_id: hA, user_id: a.id, rule: 'last_business_day', expected_amount: 1 },
  })
  check('un miembro no edita la regla de pago de otro (si no es owner)', payRuleC.status >= 400)

  const ratesAnon = await api('/rest/v1/exchange_rates?select=date')
  check(
    'anónimo no lee tasas',
    ratesAnon.status >= 400 || (Array.isArray(ratesAnon.data) && ratesAnon.data.length === 0),
  )

  // ── Cuentas por espacio (issue #5) ──────────────────────────────────────────
  const inst = await rpc('institutions', { token: a.token })
  const kinds = new Set(inst.data?.map?.((i) => i.kind) ?? [])
  check(
    'api.institutions(): catálogo con bancos, cooperativas y prepago, BancoEstado primero',
    inst.status === 200 && inst.data.length >= 40 && inst.data[0].id === 'bancoestado' &&
      kinds.has('bank') && kinds.has('cooperative') && kinds.has('prepaid'),
    `${inst.status} ${inst.data?.length}`,
  )

  const accRut = await rpc('create_account', {
    token: a.token,
    body: { p_space_id: pA, p_type: 'debit', p_name: 'CuentaRUT', p_institution_id: 'bancoestado', p_owner_id: b.id },
  })
  const rut = accRut.data?.[0]
  check(
    'create_account en Personal: el titular siempre es el dueño (aunque se envíe otro)',
    accRut.status === 200 && rut?.space_id === pA && rut.owner_id === a.id && rut.owner_name === 'Smoke a' &&
      rut.institution_name === 'BancoEstado',
    JSON.stringify(accRut.data),
  )

  const accJoint = await rpc('create_account', {
    token: c.token,
    body: { p_space_id: hA, p_type: 'debit', p_name: 'Cuenta del hogar', p_institution_name: 'Banco Otro' },
  })
  check(
    'create_account en Hogar: cuenta conjunta con institución "Otra"',
    accJoint.status === 200 && accJoint.data?.[0]?.owner_id === null && accJoint.data[0].institution_name === 'Banco Otro',
    JSON.stringify(accJoint.data),
  )
  const accCredit = await rpc('create_account', {
    token: a.token,
    body: {
      p_space_id: hA, p_type: 'credit', p_name: 'Visa', p_institution_id: 'bci', p_owner_id: c.id,
      p_credit_limit: 1500000, p_statement_day: 25, p_due_day: 10,
    },
  })
  check(
    'create_account en Hogar: tarjeta de crédito con titular miembro',
    accCredit.status === 200 && accCredit.data?.[0]?.owner_id === c.id && accCredit.data[0].statement_day === 25,
    JSON.stringify(accCredit.data),
  )
  const creditNoFields = await rpc('create_account', {
    token: a.token,
    body: { p_space_id: pA, p_type: 'credit', p_name: 'Visa', p_institution_id: 'bci' },
  })
  check('crédito sin facturación ni pago falla (22023)', creditNoFields.data?.code === '22023', JSON.stringify(creditNoFields.data))
  const debitWithCredit = await rpc('create_account', {
    token: a.token,
    body: { p_space_id: pA, p_type: 'debit', p_name: 'Débito', p_institution_id: 'bci', p_credit_limit: 1000 },
  })
  check('débito con campos de crédito falla (22023)', debitWithCredit.data?.code === '22023', JSON.stringify(debitWithCredit.data))

  const upd = await rpc('update_account', {
    token: a.token,
    body: { p_id: rut?.id, p_type: 'savings', p_name: 'Ahorro', p_institution_id: 'coopeuch', p_initial_balance: 50000, p_owner_id: b.id },
  })
  check(
    'update_account reemplaza los campos (titular sigue siendo el dueño)',
    upd.status === 200 && upd.data?.[0]?.type === 'savings' && upd.data[0].institution_name === 'Coopeuch' &&
      upd.data[0].initial_balance === 50000 && upd.data[0].owner_id === a.id,
    JSON.stringify(upd.data),
  )
  const archived = await rpc('set_account_archived', { token: a.token, body: { p_id: rut?.id, p_archived: true } })
  check('set_account_archived archiva', archived.status === 200 && archived.data?.[0]?.archived_at !== null)
  const listPA = await rpc('accounts', { token: a.token, body: { p_space_id: pA } })
  const listPAall = await rpc('accounts', { token: a.token, body: { p_space_id: pA, p_include_archived: true } })
  check(
    'api.accounts oculta las archivadas salvo p_include_archived',
    listPA.data?.every?.((x) => x.id !== rut?.id) && listPAall.data?.some?.((x) => x.id === rut?.id),
    `${JSON.stringify(listPA.data)} / ${listPAall.data?.length}`,
  )

  for (const [who, tok, space, label] of [
    ['B', b.token, pA, 'del Personal de A'],
    ['B', b.token, hA, 'del hogar de A'],
    ['C', c.token, pA, 'del Personal de A'],
  ]) {
    const r = await rpc('accounts', { token: tok, body: { p_space_id: space, p_include_archived: true } })
    check(`${who} no lista cuentas ${label}`, r.status === 200 && r.data?.length === 0, JSON.stringify(r.data))
  }
  const bUpd = await rpc('update_account', {
    token: b.token,
    body: { p_id: rut?.id, p_type: 'debit', p_name: 'hackeada', p_institution_id: 'bci' },
  })
  check('B no edita cuentas del Personal de A (P0002)', bUpd.data?.code === 'P0002', JSON.stringify(bUpd.data))
  const bArch = await rpc('set_account_archived', { token: b.token, body: { p_id: accJoint.data?.[0]?.id, p_archived: true } })
  check('B no archiva cuentas del hogar de A (P0002)', bArch.data?.code === 'P0002', JSON.stringify(bArch.data))
  const bCreate = await rpc('create_account', {
    token: b.token,
    body: { p_space_id: pA, p_type: 'debit', p_name: 'Colada', p_institution_id: 'bci' },
  })
  check('B no crea cuentas en el Personal de A (42501)', bCreate.data?.code === '42501', JSON.stringify(bCreate.data))

  const accCash = await rpc('create_account', {
    token: a.token,
    body: { p_space_id: pA, p_type: 'cash', p_name: 'Billetera', p_initial_balance: -5000 },
  })
  check(
    'efectivo sin institución → institution_name "Efectivo" (y saldo inicial negativo permitido)',
    accCash.status === 200 && accCash.data?.[0]?.institution_id === null &&
      accCash.data[0].institution_name === 'Efectivo' && accCash.data[0].initial_balance === -5000,
    JSON.stringify(accCash.data),
  )
  const debitNoInst = await rpc('create_account', {
    token: a.token,
    body: { p_space_id: pA, p_type: 'debit', p_name: 'Sin banco' },
  })
  check('débito sin institución ni nombre sigue fallando (22023)', debitNoInst.data?.code === '22023', JSON.stringify(debitNoInst.data))

  const membersHA = await rpc('space_members', { token: a.token, body: { p_space_id: hA } })
  check(
    'api.space_members del hogar: A (owner) primero y C (member), con nombre',
    membersHA.status === 200 && membersHA.data?.length === 2 &&
      membersHA.data[0].user_id === a.id && membersHA.data[0].role === 'owner' &&
      membersHA.data[1].user_id === c.id && membersHA.data[1].role === 'member' &&
      membersHA.data[1].display_name === 'Smoke c',
    JSON.stringify(membersHA.data),
  )
  const membersPA = await rpc('space_members', { token: a.token, body: { p_space_id: pA } })
  check('api.space_members del Personal: solo su dueño', membersPA.data?.length === 1 && membersPA.data[0].user_id === a.id)
  for (const [who, tok, space, label] of [
    ['B', b.token, hA, 'del hogar de A'],
    ['B', b.token, pA, 'del Personal de A'],
    ['C', c.token, pA, 'del Personal de A'],
  ]) {
    const r = await rpc('space_members', { token: tok, body: { p_space_id: space } })
    check(`${who} no ve los miembros ${label} (0 filas)`, r.status === 200 && r.data?.length === 0, JSON.stringify(r.data))
  }

  for (const [fn, body] of [
    ['institutions', {}],
    ['space_members', { p_space_id: hA }],
    ['accounts', { p_space_id: pA }],
    ['create_account', { p_space_id: pA, p_type: 'debit', p_name: 'anon', p_institution_id: 'bci' }],
    ['update_account', { p_id: rut?.id, p_type: 'debit', p_name: 'anon', p_institution_id: 'bci' }],
    ['set_account_archived', { p_id: rut?.id, p_archived: false }],
  ]) {
    const r = await rpc(fn, { body })
    check(`anónimo no ejecuta api.${fn}()`, r.status >= 400 && r.data?.code === '42501', `${r.status} ${JSON.stringify(r.data)}`)
  }

  // ── Gestión del hogar (issue #9): solo casos borde (máx. 20, CLAUDE.md) ──────
  const d = await createUser('d')
  const invite = async () => (await rpc('create_invite', { token: a.token, body: { p_space_id: hA } })).data?.[0]
  const accept = (tok, token) => rpc('accept_invite', { token: tok, body: { p_token: token } })

  const inv1 = await invite()
  const preview = await rpc('invite_preview', { token: d.token, body: { p_token: inv1?.token } })
  check(
    '[#9] invite_preview expone solo nombre del hogar, invitador, vencimiento y estado',
    JSON.stringify(Object.keys(preview.data?.[0] ?? {})) === '["household_name","inviter_name","expires_at","status"]' &&
      preview.data[0].status === 'pending',
    JSON.stringify(preview.data),
  )
  await accept(d.token, inv1?.token) // (setup) D se une al hogar de A
  const used = await accept(b.token, inv1?.token)
  check('[#9] token usado → P0001', used.data?.code === 'P0001' && used.data?.message === 'La invitación ya fue usada', JSON.stringify(used.data))

  const inv2 = await invite()
  await rpc('revoke_invite', { token: a.token, body: { p_invite_id: inv2?.invite_id } })
  const revoked = await accept(b.token, inv2?.token)
  check('[#9] token revocado → P0001', revoked.data?.code === 'P0001' && revoked.data?.message === 'La invitación fue revocada', JSON.stringify(revoked.data))

  const inv3 = await invite()
  await api(`/rest/v1/household_invites?id=eq.${inv3?.invite_id}`, {
    method: 'PATCH',
    key: secret,
    body: { expires_at: new Date(Date.now() - 60_000).toISOString() },
  })
  const expired = await accept(b.token, inv3?.token)
  check('[#9] token vencido → P0001', expired.data?.code === 'P0001' && expired.data?.message === 'La invitación venció', JSON.stringify(expired.data))

  const inv4 = await invite()
  const otherHome = await accept(b.token, inv4?.token)
  check(
    '[#9] aceptar estando ya en otro hogar → P0001',
    otherHome.data?.code === 'P0001' && otherHome.data?.message === 'Ya perteneces a un hogar',
    JSON.stringify(otherHome.data),
  )

  const cInvites = await rpc('create_invite', { token: c.token, body: { p_space_id: hA } })
  check('[#9] un miembro que no es owner no invita (42501)', cInvites.data?.code === '42501', JSON.stringify(cInvites.data))
  const cRemoves = await rpc('remove_member', { token: c.token, body: { p_space_id: hA, p_user_id: d.id } })
  check('[#9] un miembro que no es owner no quita (42501)', cRemoves.data?.code === '42501', JSON.stringify(cRemoves.data))

  const hashRead = await api(`/rest/v1/household_invites?select=token_hash&household_id=eq.${hA}`, { token: a.token })
  const listed = await rpc('list_invites', { token: a.token, body: { p_space_id: hA } })
  check(
    '[#9] el hash nunca se expone (sin grant de lectura; list_invites sin token ni hash)',
    hashRead.status >= 400 && hashRead.data?.code === '42501' &&
      listed.data?.length > 0 && listed.data.every((r) => !('token' in r) && !('token_hash' in r)),
    `${hashRead.status} ${JSON.stringify(hashRead.data)}`,
  )

  for (let i = 0; i < 4; i++) await invite() // inv4 + 4 = 5 pendientes
  const sixth = await rpc('create_invite', { token: a.token, body: { p_space_id: hA } })
  check('[#9] 6.ª invitación pendiente → P0001', sixth.data?.code === 'P0001', JSON.stringify(sixth.data))

  const onPersonal = []
  for (const [fn, body] of [
    ['update_household', { p_space_id: pA, p_name: 'X' }],
    ['create_invite', { p_space_id: pA }],
    ['list_invites', { p_space_id: pA }],
    ['remove_member', { p_space_id: pA, p_user_id: b.id }],
    ['leave_household', { p_space_id: pA }],
    ['transfer_ownership', { p_space_id: pA, p_user_id: b.id }],
  ]) {
    const r = await rpc(fn, { token: a.token, body })
    if (r.data?.code !== '22023') onPersonal.push(`${fn}: ${r.status} ${JSON.stringify(r.data)}`)
  }
  check('[#9] las funciones de gestión sobre un espacio personal → 22023', onPersonal.length === 0, onPersonal.join(' | '))

  const removeSelf = await rpc('remove_member', { token: a.token, body: { p_space_id: hA, p_user_id: a.id } })
  check('[#9] el owner no se quita a sí mismo (22023)', removeSelf.data?.code === '22023', JSON.stringify(removeSelf.data))
  const ownerLeaves = await rpc('leave_household', { token: a.token, body: { p_space_id: hA } })
  check(
    '[#9] el owner no sale si quedan otros miembros (P0001)',
    ownerLeaves.data?.code === 'P0001' && ownerLeaves.data?.message === 'Transfiere la propiedad antes de salir del hogar',
    JSON.stringify(ownerLeaves.data),
  )

  // C registra un gasto que pagó y luego es quitado.
  const txC = await api('/rest/v1/transactions', {
    method: 'POST',
    token: c.token,
    body: { household_id: hA, kind: 'expense', category_id: superA, amount: 7000, occurred_on: '2026-10-08' },
    prefer: 'return=representation',
  })
  const txCId = txC.data?.[0]?.id
  await rpc('remove_member', { token: a.token, body: { p_space_id: hA, p_user_id: c.id } })
  const cSpaces = await rpc('my_spaces', { token: c.token })
  const cAccounts = await rpc('accounts', { token: c.token, body: { p_space_id: hA, p_include_archived: true } })
  const cTx = await api(`/rest/v1/transactions?select=id&household_id=eq.${hA}`, { token: c.token })
  check(
    '[#9] un miembro quitado deja de ver el hogar de inmediato (espacios, cuentas y movimientos)',
    cSpaces.data?.length === 1 && cSpaces.data[0].kind === 'personal' && cAccounts.data?.length === 0 && cTx.data?.length === 0,
    `${JSON.stringify(cSpaces.data)} ${JSON.stringify(cAccounts.data)} ${JSON.stringify(cTx.data)}`,
  )
  const histTx = await api(`/rest/v1/transactions?select=paid_by&id=eq.${txCId}`, { token: a.token })
  const histName = await api(`/rest/v1/profiles?select=display_name&id=eq.${c.id}`, { token: a.token })
  const histAcc = await rpc('accounts', { token: a.token, body: { p_space_id: hA } })
  check(
    '[#9] su historial se conserva (gasto pagado y nombre visibles) y su cuenta pasa a conjunta',
    histTx.data?.[0]?.paid_by === c.id && histName.data?.[0]?.display_name === 'Smoke c' &&
      histAcc.data?.find((x) => x.id === accCredit.data?.[0]?.id)?.owner_id === null,
    `${JSON.stringify(histTx.data)} ${JSON.stringify(histName.data)}`,
  )

  const pendingNow = await rpc('list_invites', { token: a.token, body: { p_space_id: hA } })
  await rpc('revoke_invite', { token: a.token, body: { p_invite_id: pendingNow.data?.find((x) => x.status === 'pending')?.id } })
  const back = await accept(c.token, (await invite())?.token)
  const cTxBack = await api(`/rest/v1/transactions?select=id&id=eq.${txCId}`, { token: c.token })
  check(
    '[#9] quien salió vuelve con una invitación nueva y recupera su historial',
    back.status === 200 && back.data?.[0]?.role === 'member' && cTxBack.data?.length === 1,
    `${back.status} ${JSON.stringify(back.data)}`,
  )

  const soleLeaves = await rpc('leave_household', { token: b.token, body: { p_space_id: hB } })
  const bSpaces = await rpc('my_spaces', { token: b.token })
  const hBrow = await api(`/rest/v1/households?select=deleted_at&id=eq.${hB}`, { key: secret })
  check(
    '[#9] el único miembro sale y el hogar desaparece (borrado lógico)',
    soleLeaves.status < 300 && bSpaces.data?.every?.((x) => x.id !== hB) && hBrow.data?.[0]?.deleted_at !== null,
    `${soleLeaves.status} ${JSON.stringify(soleLeaves.data)} ${JSON.stringify(hBrow.data)}`,
  )

  const anonMgmt = []
  for (const [fn, body] of [
    ['update_household', { p_space_id: hA, p_name: 'X' }],
    ['create_invite', { p_space_id: hA }],
    ['list_invites', { p_space_id: hA }],
    ['revoke_invite', { p_invite_id: inv4?.invite_id }],
    ['invite_preview', { p_token: inv4?.token }],
    ['accept_invite', { p_token: inv4?.token }],
    ['remove_member', { p_space_id: hA, p_user_id: d.id }],
    ['leave_household', { p_space_id: hA }],
    ['transfer_ownership', { p_space_id: hA, p_user_id: d.id }],
  ]) {
    const r = await rpc(fn, { body })
    if (r.data?.code !== '42501') anonMgmt.push(`${fn}: ${r.status}`)
  }
  check('[#9] anónimo no ejecuta ninguna función de gestión (42501)', anonMgmt.length === 0, anonMgmt.join(' | '))

  // ── Sobres (issue #12): solo casos borde ────────────────────────────────────
  const env = (body, tok = a.token) => rpc('create_envelope', { token: tok, body: { p_space_id: hA, ...body } })
  const envCode = async (body, tok) => (await env(body, tok)).data?.code

  check('[#12] ícono fuera de la lista del front → 22023',
    (await envCode({ p_group_kind: 'variable', p_name: 'E4', p_icon: 'rocket' })) === '22023')
  const fixedEnv = await env({ p_group_kind: 'fixed', p_name: 'Arriendo', p_icon: 'home' })
  const dup = await env({ p_group_kind: 'savings', p_name: '  SÚPERMERCADO ' })
  check('[#12] nombre duplicado sin distinguir mayúsculas ni tildes → 22023', dup.data?.code === '22023', JSON.stringify(dup.data))

  const feria = await env({ p_group_kind: 'variable', p_name: 'Feria' })
  await rpc('set_envelope_archived', { token: a.token, body: { p_id: feria.data?.[0]?.id, p_archived: true } })
  const feria2 = await env({ p_group_kind: 'variable', p_name: 'feria' })
  const unarchive = await rpc('set_envelope_archived', { token: a.token, body: { p_id: feria.data?.[0]?.id, p_archived: false } })
  check(
    '[#12] archivar libera el nombre y desarchivar con el nombre en uso → 22023',
    feria2.status === 200 && unarchive.data?.code === '22023',
    `${feria2.status} ${JSON.stringify(unarchive.data)}`,
  )

  const seed1 = await rpc('seed_default_envelopes', { token: a.token, body: { p_space_id: pA } })
  const seed2 = await rpc('seed_default_envelopes', { token: a.token, body: { p_space_id: pA } })
  check(
    '[#12] sobres sugeridos dos veces → P0001 (la primera crea 9)',
    seed1.data?.length === 9 && seed2.data?.code === 'P0001',
    `${seed1.data?.length} ${JSON.stringify(seed2.data)}`,
  )

  const bListsA = await rpc('envelopes', { token: b.token, body: { p_space_id: pA, p_include_archived: true } })
  check('[#12] B no lista sobres del Personal de A', bListsA.status === 200 && bListsA.data?.length === 0, JSON.stringify(bListsA.data))
  const bUpdEnv = await rpc('update_envelope', {
    token: b.token,
    body: { p_id: fixedEnv.data?.[0]?.id, p_group_kind: 'variable', p_name: 'x', p_icon: 'cart', p_color: 'orange' },
  })
  check('[#12] B no edita sobres del hogar de A (P0002)', bUpdEnv.data?.code === 'P0002', JSON.stringify(bUpdEnv.data))
  const bCreateEnv = await rpc('create_envelope', { token: b.token, body: { p_space_id: pA, p_group_kind: 'variable', p_name: 'Colado' } })
  const bSeed = await rpc('seed_default_envelopes', { token: b.token, body: { p_space_id: hA } })
  check(
    '[#12] B no crea ni siembra sobres en espacios de A (42501)',
    bCreateEnv.data?.code === '42501' && bSeed.data?.code === '42501',
    `${JSON.stringify(bCreateEnv.data)} ${JSON.stringify(bSeed.data)}`,
  )

  const anonEnv = []
  for (const [fn, body] of [
    ['envelopes', { p_space_id: hA }],
    ['create_envelope', { p_space_id: hA, p_group_kind: 'variable', p_name: 'anon' }],
    ['update_envelope', { p_id: fixedEnv.data?.[0]?.id, p_group_kind: 'variable', p_name: 'anon', p_icon: 'cart', p_color: 'orange' }],
    ['set_envelope_archived', { p_id: fixedEnv.data?.[0]?.id, p_archived: true }],
    ['seed_default_envelopes', { p_space_id: hA }],
  ]) {
    const r = await rpc(fn, { body })
    if (r.data?.code !== '42501') anonEnv.push(`${fn}: ${r.status}`)
  }
  check('[#12] anónimo no ejecuta ninguna función de sobres (42501)', anonEnv.length === 0, anonEnv.join(' | '))

  // ── Presupuesto del mes (issue #14): solo casos borde ────────────────────────
  await rpc('set_pay_rule', {
    token: a.token,
    body: { p_space_id: pA, p_rule: 'last_business_day', p_day: null, p_label: 'Sueldo', p_expected_amount: 1500000 },
  })
  const periodOf = async (space, date, tok = a.token) => (await rpc('period_for', { token: tok, body: { p_space_id: space, p_date: date } })).data?.[0]
  const incomesOf = async (periodId, tok = a.token) => (await rpc('period_incomes', { token: tok, body: { p_period_id: periodId } })).data
  const pOct = await periodOf(pA, '2026-10-10')
  const incOct = await incomesOf(pOct?.id)
  check(
    '[#14] pago en la ventana de anticipación: el último hábil de sep (30-sep) financia octubre',
    pOct?.starts_on === '2026-10-01' && pOct.ends_on === '2026-10-31' && pOct.day_index === 10 && pOct.prev_starts_on === '2026-09-01' &&
      pOct.next_starts_on === '2026-11-01' && incOct?.length === 1 && incOct[0].expected_on === '2026-09-30',
    `${JSON.stringify(pOct)} ${JSON.stringify(incOct)}`,
  )
  const incNov = await incomesOf((await periodOf(pA, '2026-11-10'))?.id)
  check('[#14] último día hábil de oct-2026 (31 sábado y feriado) → 30-oct', incNov?.[0]?.expected_on === '2026-10-30', JSON.stringify(incNov))
  const incJan = await incomesOf((await periodOf(pA, '2027-01-10'))?.id)
  check('[#14] último día hábil de dic-2026 (31 jueves feriado bancario) → 30-dic, financia enero', incJan?.[0]?.expected_on === '2026-12-30', JSON.stringify(incJan))

  const cyc = await rpc('update_cycle', { token: a.token, body: { p_space_id: hA, p_cycle_start_day: 28, p_income_lookahead_days: 0 } })
  const feb28 = await periodOf(hA, '2027-02-28')
  const feb27 = await periodOf(hA, '2027-02-27')
  check(
    '[#14] ciclo 28 en febrero: 28-feb–27-mar (28 días) y el anterior 28-ene–27-feb (31 días)',
    cyc.status === 200 && feb28?.starts_on === '2027-02-28' && feb28.ends_on === '2027-03-27' && feb28.days_total === 28 &&
      feb27?.starts_on === '2027-01-28' && feb27.ends_on === '2027-02-27' && feb27.days_total === 31,
    `${JSON.stringify(feb28)} ${JSON.stringify(feb27)}`,
  )
  const cycNotOwner = await rpc('update_cycle', { token: d.token, body: { p_space_id: hA, p_cycle_start_day: 5, p_income_lookahead_days: 3 } })
  check('[#14] un no-owner cambia el ciclo → 42501', cycNotOwner.data?.code === '42501', JSON.stringify(cycNotOwner.data))
  const cyc29 = await rpc('update_cycle', { token: a.token, body: { p_space_id: hA, p_cycle_start_day: 29, p_income_lookahead_days: 3 } })
  check('[#14] día de ciclo 29 → 22023', cyc29.data?.code === '22023', JSON.stringify(cyc29.data))

  const superPA = seed1.data?.find((e) => e.name === 'Supermercado')?.id
  const setAlloc = (env, amount, period = pOct?.id, tok = a.token) =>
    rpc('set_allocation', { token: tok, body: { p_period_id: period, p_envelope_id: env, p_amount: amount } })
  const allocOther = await setAlloc(superA, 1000)
  check('[#14] asignar en un sobre de otro espacio → 22023', allocOther.data?.code === '22023', JSON.stringify(allocOther.data))
  await rpc('set_envelope_archived', { token: a.token, body: { p_id: seed1.data?.find((e) => e.name === 'Ocio')?.id, p_archived: true } })
  const allocArchived = await setAlloc(seed1.data?.find((e) => e.name === 'Ocio')?.id, 1000)
  check('[#14] asignar en un sobre archivado → 22023', allocArchived.data?.code === '22023', JSON.stringify(allocArchived.data))
  const allocNeg = await setAlloc(superPA, -1)
  check('[#14] monto negativo → 22023', allocNeg.data?.code === '22023', JSON.stringify(allocNeg.data))

  await setAlloc(superPA, 400000)
  await rpc('confirm_income', { token: a.token, body: { p_income_id: incOct?.[0]?.id, p_received_amount: 1490000, p_received_on: '2026-09-29' } })
  await rpc('upsert_income', { token: a.token, body: { p_period_id: pOct?.id, p_label: 'Bono', p_expected_amount: 100000 } })
  const sumOct = (await rpc('budget_summary', { token: a.token, body: { p_period_id: pOct?.id } })).data?.[0]
  check(
    '[#14] Por asignar = confirmado (otra fecha, mismo período) + esperado − asignado',
    sumOct?.income_confirmed === 1490000 && sumOct.income_expected === 100000 && sumOct.allocated === 400000 && sumOct.unassigned === 1190000,
    JSON.stringify(sumOct),
  )
  await setAlloc(superPA, 0)
  const lineAfter0 = (await rpc('budget_lines', { token: a.token, body: { p_period_id: pOct?.id } })).data?.find((l) => l.envelope_id === superPA)
  const sumAfter0 = (await rpc('budget_summary', { token: a.token, body: { p_period_id: pOct?.id } })).data?.[0]
  check('[#14] asignar 0 elimina la asignación (línea en 0)', lineAfter0?.allocated === 0 && sumAfter0?.allocated === 0, JSON.stringify(lineAfter0))

  const dupIncome = await rpc('upsert_income', { token: a.token, body: { p_period_id: pOct?.id, p_label: 'Bono', p_expected_amount: 1 } })
  check('[#14] ingreso duplicado (misma persona y etiqueta) → 22023', dupIncome.data?.code === '22023', JSON.stringify(dupIncome.data))
  const bonoId = (await incomesOf(pOct?.id))?.find((i) => i.label === 'Bono')?.id
  const movedBono = await rpc('confirm_income', {
    token: a.token,
    body: { p_income_id: bonoId, p_received_amount: 120000, p_received_on: '2026-11-28', p_move_period: true },
  })
  const decIncomes = await incomesOf((await periodOf(pA, '2026-12-10'))?.id)
  check(
    '[#14] confirmar con p_move_period mueve al período que financia la fecha (28-nov + 5 → diciembre)',
    movedBono.status === 200 && decIncomes?.some((i) => i.id === bonoId && i.status === 'confirmed'),
    `${movedBono.status} ${JSON.stringify(movedBono.data)}`,
  )

  const bSum = await rpc('budget_summary', { token: b.token, body: { p_period_id: pOct?.id } })
  const bInc = await rpc('period_incomes', { token: b.token, body: { p_period_id: pOct?.id } })
  const bAlloc = await setAlloc(superPA, 1, pOct?.id, b.token)
  check(
    '[#14] B no ve ni asigna en el período del Personal de A (0 filas / P0002)',
    bSum.data?.length === 0 && bInc.data?.length === 0 && bAlloc.data?.code === 'P0002',
    `${JSON.stringify(bSum.data)} ${JSON.stringify(bInc.data)} ${JSON.stringify(bAlloc.data)}`,
  )
  const bPeriod = await rpc('period_for', { token: b.token, body: { p_space_id: pA } })
  check('[#14] B no crea períodos en el espacio de A (42501)', bPeriod.data?.code === '42501', JSON.stringify(bPeriod.data))

  const accBal = (await rpc('create_account', {
    token: a.token,
    body: { p_space_id: pA, p_type: 'debit', p_name: 'Corriente', p_institution_id: 'bci', p_initial_balance: 100000 },
  })).data?.[0]
  for (const [kind, amount] of [['income', 50000], ['expense', 20000], ['expense', 999]]) {
    await api('/rest/v1/transactions', {
      method: 'POST',
      token: a.token,
      body: { household_id: pA, kind, account_id: accBal?.id, amount, occurred_on: '2026-10-05', ...(kind === 'expense' ? { category_id: superPA } : {}) },
    })
  }
  await api(`/rest/v1/transactions?account_id=eq.${accBal?.id}&amount=eq.999`, {
    method: 'PATCH',
    token: a.token,
    body: { deleted_at: new Date().toISOString() },
  })
  const bal = (await rpc('accounts', { token: a.token, body: { p_space_id: pA } })).data?.find((x) => x.id === accBal?.id)
  check('[#14] balance = inicial + ingresos − gastos, sin movimientos borrados', bal?.balance === 130000, JSON.stringify(bal))

  const anonBudget = []
  for (const [fn, body] of [
    ['period_for', { p_space_id: pA }],
    ['budget_summary', { p_period_id: pOct?.id }],
    ['budget_lines', { p_period_id: pOct?.id }],
    ['set_allocation', { p_period_id: pOct?.id, p_envelope_id: superPA, p_amount: 1 }],
    ['period_incomes', { p_period_id: pOct?.id }],
    ['upsert_income', { p_period_id: pOct?.id }],
    ['confirm_income', { p_income_id: bonoId, p_received_amount: 1, p_received_on: '2026-10-01' }],
    ['unconfirm_income', { p_income_id: bonoId }],
    ['delete_income', { p_income_id: bonoId }],
    ['pay_rules', { p_space_id: pA }],
    ['set_pay_rule', { p_space_id: pA, p_rule: 'variable', p_day: null, p_label: 'x', p_expected_amount: 1 }],
    ['update_cycle', { p_space_id: pA, p_cycle_start_day: 1, p_income_lookahead_days: 0 }],
  ]) {
    const r = await rpc(fn, { body })
    if (r.data?.code !== '42501') anonBudget.push(`${fn}: ${r.status}`)
  }
  check('[#14] anónimo no ejecuta ninguna función del presupuesto (42501)', anonBudget.length === 0, anonBudget.join(' | '))

  // period_funded_by con ciclo distinto de 1 (hA quedó con ciclo 28 y anticipación 0)
  const funded = async (space, date, tok = a.token) => {
    const r = (await rpc('period_funded_by', { token: tok, body: { p_space_id: space, p_date: date } })).data?.[0]
    return r ? `${r.starts_on}..${r.ends_on}` : JSON.stringify(r)
  }
  const fTransition = await funded(hA, '2026-11-05')
  check(
    '[#14] period_funded_by ciclo 28 tras un período existente 1–31 oct → 01-nov–27-nov (no pisa el existente)',
    fTransition === '2026-11-01..2026-11-27',
    fTransition,
  )
  const fExisting = [await funded(hA, '2026-10-30'), await funded(hA, '2027-02-27')]
  check(
    '[#14] period_funded_by devuelve el período existente si lo hay (1–31 oct; 28-ene–27-feb)',
    fExisting[0] === '2026-10-01..2026-10-31' && fExisting[1] === '2027-01-28..2027-02-27',
    fExisting.join(' '),
  )
  const pD = (await rpc('me', { token: d.token })).data?.[0]?.personal_space_id
  await rpc('update_cycle', { token: d.token, body: { p_space_id: pD, p_cycle_start_day: 15, p_income_lookahead_days: 5 } })
  const fLook = [await funded(pD, '2026-11-12', d.token), await funded(pD, '2026-11-09', d.token)]
  const pDperiods = await api(`/rest/v1/budget_periods?select=id&household_id=eq.${pD}`, { key: secret })
  check(
    '[#14] period_funded_by ciclo 15 y anticipación 5: 12-nov → 15-nov–14-dic, 09-nov → 15-oct–14-nov, sin crear períodos',
    fLook[0] === '2026-11-15..2026-12-14' && fLook[1] === '2026-10-15..2026-11-14' && pDperiods.data?.length === 0,
    `${fLook.join(' ')} ${JSON.stringify(pDperiods.data)}`,
  )

  // ── Gastos y Resumen (issue #17, D-031): representativos y casos borde ──────
  const envRow = (await rpc('envelopes', { token: a.token, body: { p_space_id: hA } })).data?.[0] ?? {}
  const lineRow = (await rpc('budget_lines', { token: a.token, body: { p_period_id: periodIdA } })).data?.[0] ?? {}
  check(
    '[#17] sobres y líneas del presupuesto ya no exponen ritmo (D-031)',
    Object.keys(envRow).length > 0 && Object.keys(lineRow).length > 0 &&
      ![...Object.keys(envRow), ...Object.keys(lineRow)].some((k) => k.startsWith('pace')),
    `${Object.keys(envRow)} | ${Object.keys(lineRow)}`,
  )

  const tx = (body, tok = a.token) => rpc('create_transaction', { token: tok, body: { p_space_id: hA, p_kind: 'expense', p_occurred_on: '2026-10-15', ...body } })
  const usageEnv = {}
  for (const [label, cap, spend] of [['U ok', 1000, 849], ['U near', 1000, 850], ['U lleno', 1000, 1000], ['U over', 1000, 1001], ['U sin tope', 0, 1]]) {
    const e = (await rpc('create_envelope', { token: a.token, body: { p_space_id: hA, p_group_kind: 'variable', p_name: label } })).data?.[0]
    usageEnv[label] = e?.id
    if (cap > 0) await rpc('set_allocation', { token: a.token, body: { p_period_id: periodIdA, p_envelope_id: e?.id, p_amount: cap } })
    await tx({ p_envelope_id: e?.id, p_amount: spend })
  }
  await tx({ p_envelope_id: usageEnv['U ok'], p_amount: 5000, p_occurred_on: '2026-11-15' }) // fuera del período
  const usage = (await rpc('envelope_usage', { token: a.token, body: { p_period_id: periodIdA } })).data ?? []
  const st = (label) => usage.find((u) => u.envelope_id === usageEnv[label])
  check(
    '[#17] estado en los límites: 84,9 % ok, 85 % near, 100 % near, 100,1 % over, sin tope con gasto over',
    st('U ok')?.state === 'ok' && st('U near')?.state === 'near' && st('U lleno')?.state === 'near' &&
      st('U over')?.state === 'over' && st('U over')?.remaining === -1 && st('U sin tope')?.state === 'over',
    JSON.stringify(Object.keys(usageEnv).map((k) => [k, st(k)?.spent, st(k)?.state])),
  )
  check('[#17] un gasto fuera del período no cuenta', st('U ok')?.spent === 849, JSON.stringify(st('U ok')))
  const ov = (await rpc('period_overview', { token: a.token, body: { p_period_id: periodIdA } })).data?.[0]
  const sum = (k, pred = () => true) => usage.filter(pred).reduce((acc, u) => acc + u[k], 0)
  check(
    '[#17] period_overview cuadra con envelope_usage (totales, disponible ≥ 0, sobres excedidos y por grupo)',
    ov?.cap_total === sum('cap') && ov.spent_total === sum('spent') && ov.available === Math.max(0, sum('cap') - sum('spent')) &&
      ov.over_count === usage.filter((u) => u.state === 'over').length && ov.spent_variable === sum('spent', (u) => u.group_kind === 'variable') &&
      ov.spent_fixed === sum('spent', (u) => u.group_kind === 'fixed') && ov.spent_savings === sum('spent', (u) => u.group_kind === 'savings'),
    JSON.stringify(ov),
  )

  await rpc('remove_member', { token: a.token, body: { p_space_id: hA, p_user_id: d.id } })
  const exPaid = await tx({ p_envelope_id: usageEnv['U ok'], p_amount: 10, p_paid_by: d.id })
  check('[#17] gasto nuevo pagado por un ex miembro → 22023', exPaid.data?.code === '22023', JSON.stringify(exPaid.data))
  const otherEnv = await tx({ p_envelope_id: superPA, p_amount: 10 })
  const archivedEnv = await rpc('create_transaction', {
    token: a.token,
    body: { p_space_id: pA, p_kind: 'expense', p_amount: 10, p_envelope_id: seed1.data?.find((e) => e.name === 'Ocio')?.id },
  })
  check(
    '[#17] sobre de otro espacio o archivado → 22023',
    otherEnv.data?.code === '22023' && archivedEnv.data?.code === '22023',
    `${JSON.stringify(otherEnv.data)} ${JSON.stringify(archivedEnv.data)}`,
  )
  const noEnv = await tx({ p_amount: 10 })
  check('[#17] gasto sin sobre → 22023', noEnv.data?.code === '22023', JSON.stringify(noEnv.data))
  const incomeEnv = await tx({ p_kind: 'income', p_amount: 10, p_envelope_id: usageEnv['U ok'] })
  check('[#17] ingreso con sobre → 22023', incomeEnv.data?.code === '22023', JSON.stringify(incomeEnv.data))
  const sameAcc = await rpc('create_transaction', {
    token: a.token,
    body: { p_space_id: pA, p_kind: 'transfer', p_amount: 10, p_account_id: accBal?.id, p_transfer_account_id: accBal?.id },
  })
  check('[#17] transferencia a la misma cuenta → 22023', sameAcc.data?.code === '22023', JSON.stringify(sameAcc.data))
  const usdNoRate2 = await tx({ p_envelope_id: usageEnv['U ok'], p_amount: 1000, p_currency: 'USD', p_occurred_on: '1990-01-01' })
  check('[#17] gasto en USD sin tasa → 22023', usdNoRate2.data?.code === '22023', JSON.stringify(usdNoRate2.data))
  const personalTx = await rpc('create_transaction', {
    token: a.token,
    body: { p_space_id: pA, p_kind: 'expense', p_amount: 10, p_envelope_id: superPA, p_paid_by: b.id, p_occurred_on: '2026-10-15' },
  })
  check('[#17] en Personal, quien pagó es siempre el dueño (aunque se envíe otro)', personalTx.data?.[0]?.paid_by === a.id, JSON.stringify(personalTx.data))

  const victim = (await tx({ p_envelope_id: usageEnv['U ok'], p_amount: 1 })).data?.[0]
  const bList = await rpc('transactions', { token: b.token, body: { p_period_id: periodIdA } })
  const bCreateTx = await tx({ p_envelope_id: usageEnv['U ok'], p_amount: 1 }, b.token)
  const bUpdTx = await rpc('update_transaction', { token: b.token, body: { p_id: victim?.id, p_kind: 'expense', p_amount: 2, p_envelope_id: usageEnv['U ok'] } })
  const bDelTx = await rpc('delete_transaction', { token: b.token, body: { p_id: victim?.id } })
  check(
    '[#17] B no lista, crea, edita ni borra movimientos del hogar de A (0 filas / 42501 / P0002)',
    bList.data?.length === 0 && bCreateTx.data?.code === '42501' && bUpdTx.data?.code === 'P0002' && bDelTx.data?.code === 'P0002',
    `${JSON.stringify(bList.data)} ${JSON.stringify(bCreateTx.data)} ${JSON.stringify(bUpdTx.data)} ${JSON.stringify(bDelTx.data)}`,
  )
  const del1 = await rpc('delete_transaction', { token: a.token, body: { p_id: victim?.id } })
  const del2 = await rpc('delete_transaction', { token: a.token, body: { p_id: victim?.id } })
  const afterDel = (await rpc('transactions', { token: a.token, body: { p_period_id: periodIdA } })).data ?? []
  const okAfter = (await rpc('envelope_usage', { token: a.token, body: { p_period_id: periodIdA } })).data?.find((u) => u.envelope_id === usageEnv['U ok'])
  check(
    '[#17] borrado lógico: sale de la lista y del gastado; borrar dos veces → P0002',
    del1.status < 300 && del2.data?.code === 'P0002' && afterDel.every((t) => t.id !== victim?.id) && okAfter?.spent === 849,
    `${del1.status} ${JSON.stringify(del2.data)} ${okAfter?.spent}`,
  )

  const anonTx = []
  for (const [fn, body] of [
    ['transactions', { p_period_id: periodIdA }],
    ['create_transaction', { p_space_id: hA, p_kind: 'expense', p_amount: 1 }],
    ['update_transaction', { p_id: victim?.id, p_kind: 'expense', p_amount: 1 }],
    ['delete_transaction', { p_id: victim?.id }],
    ['envelope_usage', { p_period_id: periodIdA }],
    ['period_overview', { p_period_id: periodIdA }],
  ]) {
    const r = await rpc(fn, { body })
    if (r.data?.code !== '42501') anonTx.push(`${fn}: ${r.status}`)
  }
  check('[#17] anónimo no ejecuta ninguna función de movimientos ni del resumen (42501)', anonTx.length === 0, anonTx.join(' | '))

  // ── Login solo con Google (D-027): el proveedor de correo está desactivado ──
  const signup = await api('/auth/v1/signup', {
    method: 'POST',
    body: { email: `rls-smoke-signup-${rand().slice(0, 8)}@example.com`, password: rand() },
  })
  const signupId = signup.data?.id ?? signup.data?.user?.id
  if (signupId) users.push(signupId)
  check(
    'registro con correo/contraseña rechazado (email_provider_disabled)',
    signup.status >= 400 && signup.data?.error_code === 'email_provider_disabled',
    `${signup.status} ${signup.data?.error_code ?? ''}`,
  )
} catch (err) {
  check('ejecución sin errores', false, err.message)
} finally {
  const ids = [...new Set(households.filter(Boolean))]
  if (ids.length > 0) {
    await api(`/rest/v1/households?id=in.(${ids.join(',')})`, { method: 'DELETE', key: secret })
  }
  for (const id of users) await api(`/auth/v1/admin/users/${id}`, { method: 'DELETE', key: secret })
  console.log(`Limpieza: ${ids.length} hogares y ${users.length} usuarios temporales eliminados.`)
}

console.log(failures === 0 ? '\nOK: aislamiento verificado.' : `\n${failures} verificación(es) fallaron.`)
// exitCode en vez de process.exit(): en Windows, salir con sockets aún cerrándose aborta Node.
process.exitCode = failures === 0 ? 0 : 1
