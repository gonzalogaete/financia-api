// Prueba de aislamiento end-to-end contra Supabase dev (capas 1 a 5: identidad, espacios, cuentas, sobres, movimientos, ahorros y aportes).
// Máximo 20 comprobaciones por capa, solo casos borde (REGLAS de LESSONS.md). Crea usuarios temporales,
// prueba la API como cada uno y limpia todo al final. Se niega a correr contra producción.
//
// Uso (PowerShell; la secret key requiere --reveal, L-007):
//   $k = npx supabase projects api-keys --project-ref <ref> --reveal -o json | ConvertFrom-Json
//   $env:SUPABASE_URL='https://<ref>.supabase.co'
//   $env:SUPABASE_PUBLISHABLE_KEY=($k | ? type -eq 'publishable')[0].api_key
//   $env:SUPABASE_SECRET_KEY=($k | ? type -eq 'secret')[0].api_key
//   npm run test:rls

import { readFileSync } from 'node:fs'

// El ref de producción se lee de config.toml ([remotes.production]); sin él, el script no corre.
const prodRef = readFileSync(new URL('../config.toml', import.meta.url), 'utf8').match(
  /\[remotes\.production\]\s+project_id\s*=\s*"([a-z0-9]{20})"/,
)?.[1]

const { SUPABASE_URL: url, SUPABASE_PUBLISHABLE_KEY: pub, SUPABASE_SECRET_KEY: secret } = process.env
if (!url || !pub || !secret) {
  console.error('Faltan SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY o SUPABASE_SECRET_KEY')
  process.exitCode = 2
} else if (!prodRef) {
  console.error('No se encontró el ref de producción en supabase/config.toml; no se corre.')
  process.exitCode = 2
} else if (url.includes(prodRef)) {
  console.error('Este script no se corre contra producción.')
  process.exitCode = 2
} else {
  await main()
}

async function main() {
  let failures = 0
  const check = (name, ok, detail = '') => {
    console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${ok || !detail ? '' : `  → ${detail}`}`)
    if (!ok) failures++
  }

  async function http(path, { method = 'GET', key = pub, token, body, profile } = {}) {
    const headers = { apikey: key, 'Content-Type': 'application/json' }
    if (token) headers.Authorization = `Bearer ${token}`
    if (profile) {
      headers['Content-Profile'] = profile
      headers['Accept-Profile'] = profile
    }
    const res = await fetch(`${url}${path}`, { method, headers, body: body && JSON.stringify(body) })
    const text = await res.text()
    let data
    try {
      data = text ? JSON.parse(text) : null
    } catch {
      data = text
    }
    return { status: res.status, data, code: data?.code }
  }
  const rpc = (fn, token, body = {}) =>
    http(`/rest/v1/rpc/${fn}`, { method: 'POST', token, body, profile: 'api' })

  const rand = () => crypto.randomUUID().replaceAll('-', '')
  const users = []

  async function createUser(label) {
    const email = `rls-smoke-${label}-${rand().slice(0, 8)}@example.com`
    const password = `Aa1${rand()}`
    const created = await http('/auth/v1/admin/users', {
      method: 'POST',
      key: secret,
      body: { email, password, email_confirm: true, user_metadata: { full_name: `Smoke ${label}` } },
    })
    if (created.status >= 300) throw new Error(`No se pudo crear el usuario ${label}: ${created.status}`)
    users.push(created.data.id)
    const session = await http('/auth/v1/token?grant_type=password', {
      method: 'POST',
      body: { email, password },
    })
    if (session.status >= 300) throw new Error(`No se pudo iniciar sesión ${label}: ${session.status}`)
    return { id: created.data.id, token: session.data.access_token }
  }

  let householdId
  try {
    const a = await createUser('a')
    const b = await createUser('b')
    const c = await createUser('c')

    const meA = await rpc('me', a.token)
    check(
      'al registrarse se crean el perfil y el espacio Personal',
      meA.data?.[0]?.display_name === 'Smoke a' && Boolean(meA.data[0].personal_space_id),
      JSON.stringify(meA.data),
    )
    const personalA = meA.data[0].personal_space_id

    const seePersonal = await http(`/rest/v1/households?select=id&id=eq.${personalA}`, { token: b.token })
    check('B no ve el espacio Personal de A', Array.isArray(seePersonal.data) && seePersonal.data.length === 0)

    const badName = await rpc('update_profile', a.token, { p_display_name: '   ' })
    check('nombre vacío en el perfil → 22023', badName.code === '22023', JSON.stringify(badName.data))

    const created = await rpc('create_household', a.token, { p_name: 'Hogar Smoke' })
    householdId = created.data?.[0]?.id
    check('A crea su Hogar como owner', created.data?.[0]?.role === 'owner', JSON.stringify(created.data))

    const second = await rpc('create_household', a.token, { p_name: 'Otro' })
    check('un segundo Hogar → "Ya perteneces a un hogar" (P0001)', second.code === 'P0001')

    const inviteByB = await rpc('create_invite', b.token, { p_space_id: householdId })
    check('quien no es miembro no puede invitar (42501)', inviteByB.code === '42501')

    const invite = await rpc('create_invite', a.token, { p_space_id: householdId })
    const token = invite.data?.[0]?.token
    check('la invitación entrega un token de 64 hex', /^[0-9a-f]{64}$/.test(token ?? ''))

    const hash = await http(`/rest/v1/household_invites?select=token_hash&household_id=eq.${householdId}`, {
      token: a.token,
    })
    check('el hash del token nunca sale por la API', hash.status >= 400)

    const joined = await rpc('accept_invite', b.token, { p_token: token })
    check('B se une al Hogar como editor', joined.data?.[0]?.role === 'editor', JSON.stringify(joined.data))

    const reuse = await rpc('accept_invite', c.token, { p_token: token })
    check('el mismo enlace no sirve dos veces (P0001)', reuse.code === 'P0001')

    const inviteByEditor = await rpc('create_invite', b.token, { p_space_id: householdId })
    check('un editor no puede invitar (42501)', inviteByEditor.code === '42501')

    const renameByEditor = await rpc('update_household', b.token, { p_space_id: householdId, p_name: 'X' })
    check('un editor no puede renombrar el Hogar (42501)', renameByEditor.code === '42501')

    const profilesC = await http(`/rest/v1/profiles?select=id&id=eq.${a.id}`, { token: c.token })
    check('C (sin hogar) no ve el perfil de A', Array.isArray(profilesC.data) && profilesC.data.length === 0)

    const membersC = await rpc('space_members', c.token, { p_space_id: householdId })
    check('C no ve los miembros del Hogar', Array.isArray(membersC.data) && membersC.data.length === 0)

    // ── Capa 2: cuentas, sobres, sueldo y Home ──────────────────────────────────────────────
    const acc = await rpc('create_account', a.token, {
      p_space_id: householdId, p_name: 'Cuenta conjunta', p_type: 'debit', p_opening_balance: 250000,
    })
    check('el saldo de la cuenta es su saldo inicial', acc.data?.[0]?.balance === 250000, JSON.stringify(acc.data))

    const byEditor = await rpc('create_account', b.token, { p_space_id: householdId, p_name: 'Tarjeta', p_type: 'credit' })
    check('un editor del Hogar crea cuentas', byEditor.status < 300, JSON.stringify(byEditor.data))

    const dup = await rpc('create_account', b.token, { p_space_id: householdId, p_name: ' cuenta CONJUNTA ', p_type: 'debit' })
    check('nombre de cuenta repetido en el espacio → 23505', dup.code === '23505', JSON.stringify(dup.data))

    const cash = await rpc('create_account', a.token, { p_space_id: personalA, p_name: 'Billetera', p_type: 'cash' })
    check('no existe el tipo efectivo (22023)', cash.code === '22023')

    const accC = await rpc('accounts', c.token, { p_space_id: householdId })
    const createC = await rpc('create_account', c.token, { p_space_id: householdId, p_name: 'Intrusa', p_type: 'debit' })
    check(
      'C no ve ni crea cuentas del Hogar',
      Array.isArray(accC.data) && accC.data.length === 0 && createC.code === '42501',
      JSON.stringify([accC.data, createC.data]),
    )

    const groupP = await rpc('create_envelope_group', a.token, { p_space_id: personalA, p_name: 'Gastos del mes' })
    const fixedPersonal = await rpc('create_envelope', a.token, {
      p_group_id: groupP.data, p_name: 'Arriendo', p_is_mandatory: true,
    })
    check('un sobre Personal no puede ser gasto fijo del Hogar (22023)', fixedPersonal.code === '22023')

    const env = await rpc('create_envelope', a.token, { p_group_id: groupP.data, p_name: 'Super', p_amount: 100000 })
    const thisMonth = new Date().toLocaleDateString('en-CA', { timeZone: 'America/Santiago' }).slice(0, 7)
    const [y, m] = thisMonth.split('-').map(Number)
    const nextMonth = m === 12 ? `${y + 1}-01` : `${y}-${String(m + 1).padStart(2, '0')}`
    await rpc('set_month_budget', a.token, { p_envelope_id: env.data, p_month: thisMonth, p_amount: 80000 })
    const [now, next] = await Promise.all([
      rpc('budget', a.token, { p_space_id: personalA, p_month: thisMonth }),
      rpc('budget', a.token, { p_space_id: personalA, p_month: nextMonth }),
    ])
    check(
      'el cambio de un mes no toca el plan de los meses siguientes',
      now.data?.[0]?.budgeted === 80000 && now.data[0].is_override && next.data?.[0]?.budgeted === 100000,
      JSON.stringify([now.data, next.data]),
    )

    await rpc('set_salary', a.token, { p_amount: 1500000, p_pay_day: 1 })
    const homeA = await rpc('home', a.token, { p_space_id: personalA })
    check('pasado el día de pago sin ingreso, el Home avisa', homeA.data?.[0]?.awaiting_income === true, JSON.stringify(homeA.data))

    const [salaryB, homeShared] = await Promise.all([
      rpc('my_salary', b.token),
      rpc('home', b.token, { p_space_id: householdId }),
    ])
    check(
      'el sueldo de A no aparece para B ni en el Home del Hogar',
      salaryB.data?.length === 0 && homeShared.data?.[0]?.salary === null,
      JSON.stringify([salaryB.data, homeShared.data]),
    )

    const seedAgain = await rpc('seed_default_envelopes', a.token, { p_space_id: personalA })
    check('los sobres sugeridos no se duplican (P0001)', seedAgain.code === 'P0001')

    const delAcc = await rpc('delete_account', a.token, { p_account_id: acc.data?.[0]?.id })
    const afterDel = await rpc('accounts', a.token, { p_space_id: householdId })
    check(
      'una cuenta solo con saldo inicial se puede eliminar',
      delAcc.status < 300 && !afterDel.data?.some((x) => x.id === acc.data?.[0]?.id),
      JSON.stringify(delAcc.data),
    )

    // ── Capa 3: movimientos ─────────────────────────────────────────────────────────────────
    const deb = (await rpc('create_account', a.token, { p_space_id: personalA, p_name: 'Débito', p_type: 'debit', p_opening_balance: 500000 })).data?.[0]
    const today = new Date().toLocaleDateString('en-CA', { timeZone: 'America/Santiago' })
    const visa = (await rpc('create_account', a.token, { p_space_id: personalA, p_name: 'Visa', p_type: 'credit' })).data?.[0]
    await rpc('create_transaction', a.token, { p_account_id: visa?.id, p_kind: 'expense', p_amount: 30000, p_envelope_id: env.data })
    const balances = await rpc('accounts', a.token, { p_space_id: personalA })
    const budgetNow = await rpc('budget', a.token, { p_space_id: personalA, p_month: thisMonth })
    check(
      'un gasto con tarjeta sube la deuda y cuenta en el sobre ese mes',
      balances.data?.find((x) => x.id === visa?.id)?.balance === -30000 && budgetNow.data?.[0]?.spent === 30000,
      JSON.stringify([balances.data, budgetNow.data]),
    )

    const prevDay = new Date(Date.UTC(y, m - 2, 15)).toISOString().slice(0, 10)
    await rpc('create_transaction', a.token, { p_account_id: deb?.id, p_kind: 'income', p_amount: 900000, p_date: prevDay })
    await rpc('create_transaction', a.token, { p_account_id: deb?.id, p_kind: 'expense', p_amount: 880000, p_date: prevDay })
    const homePrev = await rpc('home', a.token, { p_space_id: personalA })
    const h = homePrev.data?.[0]
    check(
      'lo registrado con fecha del mes anterior entra en su cierre (te sobraron 20.000)',
      h?.prev_income - h?.prev_expense === 20000 && h?.uncategorized_count === 1,
      JSON.stringify(h),
    )

    const future = await rpc('create_transaction', a.token, { p_account_id: deb?.id, p_kind: 'expense', p_amount: 1000, p_date: '2099-01-01' })
    const incomeEnv = await rpc('create_transaction', a.token, { p_account_id: deb?.id, p_kind: 'income', p_amount: 1000, p_envelope_id: env.data })
    check('fecha futura o ingreso en un sobre → 22023', future.code === '22023' && incomeEnv.code === '22023')

    const pay = await rpc('create_transfer', a.token, { p_from_account_id: deb?.id, p_to_account_id: visa?.id, p_amount: 30000 })
    const afterPay = await rpc('accounts', a.token, { p_space_id: personalA })
    const bal = (id) => afterPay.data?.find((x) => x.id === id)?.balance
    check(
      'pagar la tarjeta es una transferencia: la deuda queda en cero',
      pay.status < 300 && bal(visa?.id) === 0 && bal(deb?.id) === 500000 + 900000 - 880000 - 30000,
      JSON.stringify(afterPay.data),
    )

    const hogarAcc = (await rpc('create_account', b.token, { p_space_id: householdId, p_name: 'Conjunta', p_type: 'debit' })).data?.[0]
    const cross = await rpc('create_transfer', a.token, { p_from_account_id: deb?.id, p_to_account_id: hogarAcc?.id, p_amount: 1000 })
    check('una transferencia entre Personal y Hogar no se permite aún (22023)', cross.code === '22023', JSON.stringify(cross.data))

    const loose = await http('/rest/v1/transactions', {
      method: 'POST', token: a.token,
      body: { account_id: deb?.id, kind: 'transfer', amount: -5000, date: `${thisMonth}-01`, transfer_id: pay.data },
    })
    check('una transferencia sin su par no se puede insertar directo', loose.status >= 400, JSON.stringify(loose.data))

    await rpc('delete_transaction', a.token, { p_id: pay.data })
    const afterDelPay = await rpc('accounts', a.token, { p_space_id: personalA })
    check('eliminar una transferencia elimina sus dos partes', afterDelPay.data?.find((x) => x.id === visa?.id)?.balance === -30000)

    await rpc('set_unassigned_balance', a.token, { p_space_id: personalA, p_amount: 40000 })
    await rpc('create_transaction', a.token, { p_space_id: personalA, p_kind: 'expense', p_amount: 15000 })
    const pocket = (await rpc('accounts', a.token, { p_space_id: personalA })).data?.find((x) => x.is_unassigned)
    check('dinero sin cuenta: saldo inicial y gastos sin elegir cuenta', pocket?.balance === 25000, JSON.stringify(pocket))

    const delPocket = await rpc('delete_account', a.token, { p_account_id: pocket?.id })
    check('el dinero sin cuenta no se elimina (22023)', delPocket.code === '22023')

    await rpc('create_transaction', b.token, { p_account_id: hogarAcc?.id, p_kind: 'expense', p_amount: 5000 })
    const movC = await rpc('transactions', c.token, { p_space_id: householdId })
    const movA = await rpc('transactions', a.token, { p_space_id: householdId })
    check(
      'C no ve movimientos del Hogar; A ve quién los registró',
      movC.data?.length === 0 && movA.data?.[0]?.created_by_name === 'Smoke b',
      JSON.stringify([movC.data, movA.data]),
    )

    // ── Capa 4: ahorros ─────────────────────────────────────────────────────────────────────
    const fintual = (await rpc('create_account', a.token, { p_space_id: personalA, p_name: 'Fintual', p_type: 'tracking', p_opening_balance: 200000 })).data?.[0]
    const goalF = await rpc('create_goal', a.token, {
      p_space_id: personalA, p_name: 'Fondo', p_target_amount: 1200000, p_monthly_amount: 100000, p_account_id: fintual?.id,
    })
    await rpc('create_transfer', a.token, { p_from_account_id: deb?.id, p_to_account_id: fintual?.id, p_amount: 100000 })
    const goalsA = await rpc('goals', a.token, { p_space_id: personalA })
    const gf = goalsA.data?.find((g) => g.id === goalF.data)
    check(
      'una meta ligada a una cuenta avanza con su saldo y proyecta los meses',
      gf?.saved === 300000 && gf?.months_to_goal === 9 && Number(gf?.progress) === 0.25,
      JSON.stringify(gf),
    )

    const foreign = await rpc('create_goal', a.token, { p_space_id: personalA, p_name: 'X', p_account_id: hogarAcc?.id })
    check('una meta no se liga a una cuenta de otro espacio (22023)', foreign.code === '22023', JSON.stringify(foreign.data))

    const trip = await rpc('create_goal', a.token, { p_space_id: householdId, p_name: 'Viaje marzo' })
    await rpc('add_goal_contribution', a.token, { p_goal_id: trip.data, p_amount: 150000, p_account_id: deb?.id })
    await rpc('add_goal_contribution', b.token, { p_goal_id: trip.data, p_amount: 100000 })
    const [tripGoals, tripMembers, tripC] = await Promise.all([
      rpc('goals', b.token, { p_space_id: householdId }),
      rpc('goal_members', b.token, { p_goal_id: trip.data }),
      rpc('goal_members', c.token, { p_goal_id: trip.data }),
    ])
    check(
      'el pozo del Hogar suma lo de cada uno, sin objetivo; C no lo ve',
      tripGoals.data?.[0]?.saved === 250000 && tripGoals.data[0].target_clp === null &&
        tripMembers.data?.length === 2 && tripC.data?.length === 0,
      JSON.stringify([tripGoals.data, tripMembers.data, tripC.data]),
    )

    const reservedDeb = (await rpc('accounts', a.token, { p_space_id: personalA })).data?.find((x) => x.id === deb?.id)
    check('la cuenta muestra cuánto de su saldo está apartado', reservedDeb?.reserved === 150000, JSON.stringify(reservedDeb))

    const overUse = await rpc('add_goal_contribution', b.token, { p_goal_id: trip.data, p_amount: -300000 })
    check('no se usa más de lo apartado (22023)', overUse.code === '22023', JSON.stringify(overUse.data))

    const contribs = await rpc('goal_contributions', b.token, { p_goal_id: trip.data })
    const ofA = contribs.data?.find((x) => !x.is_mine)
    const delOther = await rpc('delete_goal_contribution', b.token, { p_id: ofA?.id })
    check(
      'B no borra apartados de A ni ve su cuenta',
      delOther.code === '42501' && ofA?.account_name === null,
      JSON.stringify([delOther.data, ofA]),
    )

    // ── Capa 5: aportes al Hogar ────────────────────────────────────────────────────────────
    const groupH = await rpc('create_envelope_group', b.token, { p_space_id: householdId, p_name: 'Vivienda' })
    await rpc('create_envelope', b.token, {
      p_group_id: groupH.data, p_name: 'Arriendo', p_amount: 1000000, p_is_mandatory: true,
    })
    const split = async () => (await rpc('household_month', a.token, { p_space_id: householdId })).data ?? []
    const req = (rows, id) => rows.find((r) => r.user_id === id)?.required

    let rows = await split()
    check(
      'sin el sueldo de B, la propuesta es en partes iguales',
      rows[0]?.total_required === 1000000 && req(rows, a.id) === 500000 && req(rows, b.id) === 500000,
      JSON.stringify(rows),
    )

    await rpc('set_salary', b.token, { p_amount: 500000, p_pay_day: 5 })
    rows = await split()
    check(
      'con ambos sueldos, la propuesta es proporcional (75/25) sin exponer sueldos',
      req(rows, a.id) === 750000 && req(rows, b.id) === 250000 && !('salary' in (rows[0] ?? {})),
      JSON.stringify(rows),
    )

    await rpc('set_my_share', a.token, { p_space_id: householdId, p_share_bp: 6000 })
    const tooMuch = await rpc('set_my_share', b.token, { p_space_id: householdId, p_share_bp: 5000 })
    rows = await split()
    check(
      'A fija 60%, B recibe el resto; los fijos no pasan de 100% (22023)',
      req(rows, a.id) === 600000 && req(rows, b.id) === 400000 && tooMuch.code === '22023',
      JSON.stringify([rows, tooMuch.data]),
    )

    const contrib = await rpc('record_contribution', a.token, {
      p_household_id: householdId, p_amount: 300000, p_from_account_id: deb?.id, p_to_account_id: hogarAcc?.id,
    })
    rows = await split()
    const myBudget = (await rpc('budget', a.token, { p_space_id: personalA, p_month: thisMonth })).data ?? []
    const aporte = myBudget.find((l) => l.name === 'Aporte al hogar')
    check(
      'el aporte cuenta en el Hogar y en el sobre personal "Aporte al hogar"',
      rows.find((r) => r.user_id === a.id)?.contributed === 300000 && aporte?.budgeted === 600000 && aporte?.spent === 300000,
      JSON.stringify([rows, aporte]),
    )

    const [seenByB, seenByC] = await Promise.all([
      rpc('contributions', b.token, { p_household_id: householdId }),
      rpc('contributions', c.token, { p_household_id: householdId }),
    ])
    check(
      'B ve el aporte de A sin su cuenta de origen; C no lo ve',
      seenByB.data?.[0]?.amount === 300000 && seenByB.data[0].from_account_name === null && seenByC.data?.length === 0,
      JSON.stringify([seenByB.data, seenByC.data]),
    )

    const outTx = (await rpc('transactions', a.token, { p_space_id: personalA })).data?.find((t) => t.envelope_name === 'Aporte al hogar')
    const delOut = await rpc('delete_transaction', a.token, { p_id: outTx?.id })
    check('un movimiento de aporte no se borra suelto (22023)', delOut.code === '22023', JSON.stringify(delOut.data))

    const revB = await rpc('reverse_contribution', b.token, { p_id: contrib.data })
    await rpc('reverse_contribution', a.token, { p_id: contrib.data })
    rows = await split()
    check(
      'solo quien aportó lo anula, y al anular se van sus dos movimientos',
      revB.code === '42501' && rows.find((r) => r.user_id === a.id)?.contributed === 0,
      JSON.stringify([revB.data, rows]),
    )

    const directJoin = await http('/rest/v1/household_members', {
      method: 'POST',
      token: c.token,
      body: { household_id: householdId, user_id: c.id, role: 'owner' },
    })
    check('nadie se agrega como miembro por insert directo', directJoin.status >= 400)

    const ownerLeaves = await rpc('leave_household', a.token, { p_space_id: householdId })
    check('el owner no sale si quedan miembros (P0001)', ownerLeaves.code === 'P0001')

    await rpc('transfer_ownership', a.token, { p_space_id: householdId, p_user_id: b.id })
    const spacesA = await rpc('my_spaces', a.token)
    check(
      'al transferir, el owner anterior queda como editor',
      spacesA.data?.find((s) => s.id === householdId)?.role === 'editor',
      JSON.stringify(spacesA.data),
    )

    // ── Fix: sobres de pago único ───────────────────────────────────────────────────────────
    const pending = async () => (await rpc('home', a.token, { p_space_id: personalA })).data?.[0]
    const before = await pending()
    const netflix = await rpc('create_envelope', a.token, {
      p_group_id: groupP.data, p_name: 'Netflix', p_amount: 9990, p_pays_once: true,
    })
    const withNetflix = await pending()
    check(
      'un sobre de pago único sin pagar queda pendiente en el Home',
      withNetflix?.pending_payments === before?.pending_payments + 1 &&
        withNetflix?.pending_amount === before?.pending_amount + 9990,
      JSON.stringify([before, withNetflix]),
    )
    await rpc('update_envelope', a.token, { p_envelope_id: netflix.data, p_name: 'Netflix', p_group_id: groupP.data })
    await rpc('create_transaction', a.token, { p_account_id: deb?.id, p_kind: 'expense', p_amount: 9990, p_envelope_id: netflix.data })
    const paidLine = (await rpc('budget', a.token, { p_space_id: personalA, p_month: thisMonth })).data?.find((x) => x.envelope_id === netflix.data)
    const pendingAfter = await pending()
    check(
      'pagarlo lo saca de pendientes y recuerda la cuenta (editar sin la marca la conserva)',
      paidLine?.pays_once === true && paidLine?.last_account_id === deb?.id && paidLine?.available === 0 &&
        pendingAfter?.pending_payments === before?.pending_payments,
      JSON.stringify([paidLine, pendingAfter]),
    )

    // ── Fix: eliminar un sobre con gastos ───────────────────────────────────────────────────
    const superBefore = (await rpc('budget', a.token, { p_space_id: personalA, p_month: thisMonth })).data?.find((x) => x.envelope_id === env.data)
    const noChoice = await rpc('delete_envelope', a.token, { p_envelope_id: netflix.data })
    const moved = await rpc('delete_envelope', a.token, { p_envelope_id: netflix.data, p_movements: 'move', p_move_to: env.data })
    const afterDelete = (await rpc('budget', a.token, { p_space_id: personalA, p_month: thisMonth })).data ?? []
    check(
      'un sobre con gastos pide elegir (P0001); al moverlos, el otro sobre los recibe',
      noChoice.code === 'P0001' && moved.status < 300 && !afterDelete.some((x) => x.envelope_id === netflix.data) &&
        afterDelete.find((x) => x.envelope_id === env.data)?.spent === superBefore?.spent + 9990,
      JSON.stringify([noChoice, moved.data, superBefore, afterDelete]),
    )

    // ── Gráficos del resumen ────────────────────────────────────────────────────────────────
    const homeNow = (await rpc('home', a.token, { p_space_id: personalA })).data?.[0]
    const flow = (await rpc('cash_flow', a.token, { p_space_id: personalA, p_months: 2 })).data ?? []
    const days = (await rpc('daily_balance', a.token, { p_space_id: personalA })).data ?? []
    const flowByC = await rpc('cash_flow', c.token, { p_space_id: personalA })
    check(
      'el flujo y el saldo diario cuadran con el Home; quien no es miembro no los ve (42501)',
      flow.length === 2 && flow[1]?.month === thisMonth && flow[1]?.income === homeNow?.month_income &&
        flow[1]?.expense === homeNow?.month_expense && flow[0]?.income === homeNow?.prev_income &&
        days.at(-1)?.balance === homeNow?.balance && flowByC.code === '42501',
      JSON.stringify([homeNow, flow, days.at(-1), flowByC.code]),
    )

    // ── Finan-036: ordenar sobres ───────────────────────────────────────────────────────────
    const g2 = (await rpc('create_envelope_group', a.token, { p_space_id: personalA, p_name: 'Orden' })).data
    const ex = (await rpc('create_envelope', a.token, { p_group_id: g2, p_name: 'Equis' })).data
    const ey = (await rpc('create_envelope', a.token, { p_group_id: g2, p_name: 'Ye' })).data
    await rpc('reorder_envelopes', a.token, { p_group_id: g2, p_envelope_ids: [ey, ex] })
    await rpc('reorder_envelopes', a.token, { p_group_id: groupP.data, p_envelope_ids: [ex, env.data] })
    const ordered = (await rpc('budget', a.token, { p_space_id: personalA, p_month: thisMonth })).data ?? []
    const reorderByC = await rpc('reorder_envelopes', c.token, { p_group_id: g2, p_envelope_ids: [ey] })
    check(
      'reordenar fija el orden y mueve sobres entre grupos; otro usuario no puede (42501)',
      ordered.find((x) => x.envelope_id === ex)?.group_id === groupP.data &&
        ordered.findIndex((x) => x.envelope_id === ex) < ordered.findIndex((x) => x.envelope_id === env.data) &&
        reorderByC.code === '42501',
      JSON.stringify([ordered.map((x) => [x.name, x.group_id, x.sort_order]), reorderByC.code]),
    )
    const groupsBefore = ((await rpc('envelope_groups', a.token, { p_space_id: personalA })).data ?? []).map((x) => x.id)
    await rpc('reorder_envelope_groups', a.token, { p_space_id: personalA, p_group_ids: [...groupsBefore].reverse() })
    const groupsAfter = ((await rpc('envelope_groups', a.token, { p_space_id: personalA })).data ?? []).map((x) => x.id)
    const groupsByC = await rpc('reorder_envelope_groups', c.token, { p_space_id: personalA, p_group_ids: groupsBefore })
    check(
      'reordenar grupos fija su orden; otro usuario no puede (42501)',
      groupsBefore.length > 1 && groupsAfter.join() === [...groupsBefore].reverse().join() && groupsByC.code === '42501',
      JSON.stringify([groupsBefore, groupsAfter, groupsByC.code]),
    )

    // ── Finan-037: repartir una cuenta entre metas ──────────────────────────────────────────
    const fondo = (await rpc('create_account', a.token, { p_space_id: personalA, p_name: 'Fondo reparto', p_type: 'tracking', p_opening_balance: 1000000 })).data?.[0]
    const depto = (await rpc('create_goal', a.token, { p_space_id: personalA, p_name: 'Depto', p_account_id: fondo?.id })).data
    const viaje = (await rpc('create_goal', a.token, { p_space_id: personalA, p_name: 'Viaje', p_account_id: fondo?.id })).data
    const savedOf = async () => Object.fromEntries(((await rpc('goals', a.token, { p_space_id: personalA })).data ?? []).map((g) => [g.id, g.saved]))
    const before037 = await savedOf()
    await rpc('allocate_account', a.token, { p_account_id: fondo?.id, p_allocations: { [viaje]: 300000 }, p_remainder_goal_id: depto })
    const split037 = await savedOf()
    const overAlloc = await rpc('allocate_account', a.token, { p_account_id: fondo?.id, p_allocations: { [viaje]: 1200000 }, p_remainder_goal_id: depto })
    await rpc('goal_transfer', a.token, { p_goal_id: viaje, p_amount: 100000, p_other_account_id: deb?.id })
    const afterDeposit = await savedOf()
    check(
      'una cuenta con dos metas no cuenta el saldo dos veces; el reparto no pasa del saldo y depositar asigna a la meta',
      before037[depto] === 1000000 && before037[viaje] === 0 &&
        split037[depto] === 700000 && split037[viaje] === 300000 && overAlloc.code === '22023' &&
        afterDeposit[viaje] === 400000 && afterDeposit[depto] === 700000,
      JSON.stringify([before037[depto], before037[viaje], split037[depto], split037[viaje], overAlloc.code, afterDeposit[depto], afterDeposit[viaje]]),
    )

    // ── Finan-038: compras en cuotas ────────────────────────────────────────────────────────
    const addMonths = (m, n) => {
      const d = new Date(Date.UTC(Number(m.slice(0, 4)), Number(m.slice(5, 7)) - 1 + n, 1))
      return d.toISOString().slice(0, 7)
    }
    const cuotasCard = (await rpc('create_account', a.token, { p_space_id: personalA, p_name: 'Visa cuotas', p_type: 'credit', p_statement_day: 31 })).data?.[0]
    const tech = (await rpc('create_envelope', a.token, { p_group_id: groupP.data, p_name: 'Tecnología' })).data
    const balanceOf = async (id) => ((await rpc('accounts', a.token, { p_space_id: personalA })).data ?? []).find((x) => x.id === id)?.balance
    const techSpent = async (m) => ((await rpc('budget', a.token, { p_space_id: personalA, p_month: m })).data ?? []).find((x) => x.envelope_id === tech)?.spent
    const notebook = await rpc('create_transaction', a.token, { p_kind: 'expense', p_amount: 600000, p_account_id: cuotasCard?.id, p_envelope_id: tech, p_installments: 6 })
    const months038 = await Promise.all([0, 1, 5, 6].map((n) => techSpent(addMonths(thisMonth, n))))
    const debt038 = await balanceOf(cuotasCard?.id)
    const fromDefault = ((await rpc('transactions', a.token, { p_space_id: personalA, p_account_id: cuotasCard?.id })).data ?? [])[0]?.installments_from
    const onDebit = await rpc('create_transaction', a.token, { p_kind: 'expense', p_amount: 1000, p_account_id: deb?.id, p_installments: 3 })
    const plansByC = await rpc('installments', c.token, { p_space_id: personalA })
    check(
      'una compra en 6 cuotas: deuda completa al tiro y $100.000 por mes en el sobre; solo en crédito; otro usuario no ve las cuotas',
      notebook.status < 300 && debt038 === -600000 && fromDefault === thisMonth &&
        JSON.stringify(months038) === JSON.stringify([100000, 100000, 100000, 0]) &&
        onDebit.code === '22023' && plansByC.code === '42501',
      JSON.stringify([notebook.code, debt038, fromDefault, months038, onDebit.code, plansByC.code]),
    )
    await rpc('update_transaction', a.token, { p_id: notebook.data, p_amount: 660000, p_date: today, p_account_id: cuotasCard?.id, p_envelope_id: tech, p_installments: 6, p_installments_from: addMonths(thisMonth, 1) })
    const plan038 = ((await rpc('installments', a.token, { p_space_id: personalA, p_month: addMonths(thisMonth, 2) })).data ?? [])[0]
    const withInterest = [await techSpent(thisMonth), await techSpent(addMonths(thisMonth, 1)), await balanceOf(cuotasCard?.id)]
    await rpc('delete_transaction', a.token, { p_id: notebook.data })
    const afterDelete038 = [await techSpent(addMonths(thisMonth, 1)), await balanceOf(cuotasCard?.id)]
    check(
      'con interés (6 × $110.000) cuenta $110.000 por mes y la deuda es $660.000; anular borra deuda y cuotas',
      JSON.stringify(withInterest) === JSON.stringify([0, 110000, -660000]) &&
        plan038?.installment_no === 2 && plan038?.billed === 220000 && plan038?.remaining === 440000 &&
        JSON.stringify(afterDelete038) === JSON.stringify([0, 0]),
      JSON.stringify([withInterest, plan038, afterDelete038]),
    )

    // ── Finan-042: tarjetas aparte, con cupo ────────────────────────────────────────────────
    const homeOf = async () => (await rpc('home', a.token, { p_space_id: personalA })).data?.[0]
    const before042 = await homeOf()
    const master = (await rpc('create_account', a.token, { p_space_id: personalA, p_name: 'Master cupo', p_type: 'credit', p_credit_limit: 1000000 })).data?.[0]
    await rpc('create_transaction', a.token, { p_kind: 'expense', p_amount: 300000, p_account_id: master?.id })
    const bought042 = await homeOf()
    await rpc('create_transfer', a.token, { p_from_account_id: deb?.id, p_to_account_id: master?.id, p_space_id: personalA, p_amount: 100000 })
    const paid042 = await homeOf()
    check(
      'la deuda de la tarjeta no resta del saldo; pagarla sale de tu dinero y libera cupo',
      bought042?.balance === before042?.balance && paid042?.balance === before042?.balance - 100000 &&
        bought042?.credit_available === (before042?.credit_available ?? 0) + 700000 &&
        paid042?.credit_available === bought042.credit_available + 100000 && master?.credit_limit === 1000000,
      JSON.stringify([before042?.balance, bought042?.balance, paid042?.balance, before042?.credit_available, bought042?.credit_available, paid042?.credit_available]),
    )

    await rpc('remove_member', b.token, { p_space_id: householdId, p_user_id: a.id })
    const afterRemove = await rpc('my_spaces', a.token)
    check(
      'a quien quitan del Hogar solo le queda su Personal',
      afterRemove.data?.length === 1 && afterRemove.data[0].kind === 'personal',
      JSON.stringify(afterRemove.data),
    )

    const anonMe = await rpc('me')
    check('anónimo no ejecuta la API', anonMe.status >= 400)
  } catch (err) {
    check('ejecución sin errores', false, err.message)
  } finally {
    if (householdId) await http(`/rest/v1/households?id=eq.${householdId}`, { method: 'DELETE', key: secret })
    if (users.length > 0) {
      await http(`/rest/v1/households?created_by=in.(${users.join(',')})`, { method: 'DELETE', key: secret })
    }
    for (const id of users) await http(`/auth/v1/admin/users/${id}`, { method: 'DELETE', key: secret })
    console.log(`Limpieza: ${users.length} usuarios temporales eliminados.`)
  }

  console.log(failures === 0 ? '\nOK: aislamiento verificado.' : `\n${failures} comprobación(es) fallaron.`)
  // exitCode en vez de process.exit(): en Windows, salir con sockets aún cerrándose aborta Node (L-007).
  process.exitCode = failures === 0 ? 0 : 1
}
