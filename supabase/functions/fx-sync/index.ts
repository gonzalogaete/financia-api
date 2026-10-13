// fx-sync (D-007): guarda la UF y el dólar del mes en public.exchange_rates.
// Fuente: API de la CMF (CMF_API_KEY, secret de Supabase); respaldo: mindicador.cl.
// Se llama a diario desde el workflow keepalive. Es idempotente y, si ya corrió en las últimas
// 6 horas, no consulta afuera (por eso puede ser pública: verify_jwt = false).
import postgres from 'npm:postgres@3.4.5'

type Rate = { date: string; currency: 'UF' | 'USD'; value: number; source: 'cmf' | 'mindicador' }

const CMF = 'https://api.cmfchile.cl/api-sbifv3/recursos_api'

// "39.485,65" → 39485.65
export function parseCl(text: string): number {
  const value = Number(text.trim().replace(/\./g, '').replace(',', '.'))
  if (!Number.isFinite(value) || value <= 0) throw new Error(`Valor inválido: ${text}`)
  return value
}

function monthsToFetch(now: Date): Array<[number, string]> {
  const y = now.getUTCFullYear()
  const m = now.getUTCMonth() + 1
  const next = m === 12 ? [y + 1, 1] : [y, m + 1]
  return [
    [y, String(m).padStart(2, '0')],
    [next[0], String(next[1]).padStart(2, '0')],
  ]
}

async function fromCmf(key: string, now: Date): Promise<Rate[]> {
  const rates: Rate[] = []
  for (const [y, m] of monthsToFetch(now)) {
    // UF: la CMF publica por adelantado hasta el día 9 del mes siguiente.
    const uf = await fetch(`${CMF}/uf/${y}/${m}?apikey=${key}&formato=json`)
    if (uf.ok) {
      const body = await uf.json()
      for (const r of body.UFs ?? []) {
        rates.push({ date: r.Fecha, currency: 'UF', value: parseCl(r.Valor), source: 'cmf' })
      }
    } else if (uf.status === 421) {
      throw new Error('CMF: key inválida (421)')
    }
    const usd = await fetch(`${CMF}/dolar/${y}/${m}?apikey=${key}&formato=json`)
    if (usd.ok) {
      const body = await usd.json()
      for (const r of body.Dolares ?? []) {
        rates.push({ date: r.Fecha, currency: 'USD', value: parseCl(r.Valor), source: 'cmf' })
      }
    }
  }
  if (!rates.some((r) => r.currency === 'UF')) throw new Error('CMF: sin valores de UF')
  return rates
}

async function fromMindicador(): Promise<Rate[]> {
  const rates: Rate[] = []
  for (const [path, currency] of [['uf', 'UF'], ['dolar', 'USD']] as const) {
    const res = await fetch(`https://mindicador.cl/api/${path}`)
    if (!res.ok) throw new Error(`mindicador ${path}: HTTP ${res.status}`)
    const body = await res.json()
    for (const r of body.serie ?? []) {
      rates.push({ date: String(r.fecha).slice(0, 10), currency, value: Number(r.valor), source: 'mindicador' })
    }
  }
  return rates
}

Deno.serve(async () => {
  const sql = postgres(Deno.env.get('SUPABASE_DB_URL')!, { prepare: false, max: 1 })
  try {
    const [recent] = await sql`
      select exists (select 1 from public.exchange_rates where fetched_at > now() - interval '6 hours') as fresh`
    if (recent.fresh) return Response.json({ skipped: true })

    let rates: Rate[]
    try {
      rates = await fromCmf(Deno.env.get('CMF_API_KEY') ?? '', new Date())
    } catch (error) {
      console.error(`CMF falló, uso mindicador: ${error}`)
      rates = await fromMindicador()
    }
    rates = rates.filter((r) => /^\d{4}-\d{2}-\d{2}$/.test(r.date) && r.value > 0)

    for (const r of rates) {
      await sql`
        insert into public.exchange_rates (date, currency, value_clp, source)
        values (${r.date}, ${r.currency}, ${r.value}, ${r.source})
        on conflict (currency, date)
        do update set value_clp = excluded.value_clp, source = excluded.source, fetched_at = now()`
    }
    return Response.json({ saved: rates.length, source: rates[0]?.source ?? null })
  } catch (error) {
    console.error(error)
    return Response.json({ error: 'No se pudieron actualizar las tasas' }, { status: 500 })
  } finally {
    await sql.end()
  }
})
