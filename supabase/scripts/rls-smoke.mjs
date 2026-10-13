// Prueba de aislamiento end-to-end contra Supabase dev (capa 1: identidad, espacios e invitaciones).
// Máximo 20 comprobaciones, solo casos borde (REGLAS de LESSONS.md). Crea usuarios temporales,
// prueba la API como cada uno y limpia todo al final. Se niega a correr contra producción.
//
// Uso (PowerShell; la secret key requiere --reveal, L-007):
//   $k = npx supabase projects api-keys --project-ref <ref> --reveal -o json | ConvertFrom-Json
//   $env:SUPABASE_URL='https://<ref>.supabase.co'
//   $env:SUPABASE_PUBLISHABLE_KEY=($k | ? type -eq 'publishable')[0].api_key
//   $env:SUPABASE_SECRET_KEY=($k | ? type -eq 'secret')[0].api_key
//   npm run test:rls

const { SUPABASE_URL: url, SUPABASE_PUBLISHABLE_KEY: pub, SUPABASE_SECRET_KEY: secret } = process.env
if (!url || !pub || !secret) {
  console.error('Faltan SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY o SUPABASE_SECRET_KEY')
  process.exitCode = 2
} else if (url.includes('lityigwgckenirueblao')) {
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
