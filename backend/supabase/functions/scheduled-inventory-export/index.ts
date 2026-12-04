import { serve } from 'https://deno.land/std@0.168.0/http/server.ts'
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
// @deno-types="https://cdn.sheetjs.com/xlsx-0.20.3/package/types/index.d.ts"
import * as XLSX from 'https://cdn.sheetjs.com/xlsx-0.20.3/package/xlsx.mjs'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-cron-secret',
}

const RESEND_API_KEY = Deno.env.get('RESEND_API_KEY') ?? ''
const CRON_SECRET = Deno.env.get('CRON_SECRET') ?? ''
// After you verify your domain in Resend, set EXPORT_FROM_EMAIL to something like
// "SmarterTracks Reports <reports@smartertracks.com>". Until then it falls back to
// Resend's sandbox sender, which can only deliver to your own Resend account email.
const EXPORT_FROM_EMAIL =
  Deno.env.get('EXPORT_FROM_EMAIL') ?? 'SmarterTracks Reports <onboarding@resend.dev>'
const EXPORT_REPLY_TO = Deno.env.get('EXPORT_REPLY_TO') ?? 'brockcoburn@smartertracks.com'

const XLSX_CONTENT_TYPE =
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'

type ExportType = 'personal' | 'company'

interface CompanyRow {
  company_id: string
  auto_export_enabled: boolean
  auto_export_frequency: string
  auto_export_recipients: string[] | null
  auto_export_last_sent_at: string | null
  company_export_enabled: boolean
  company_export_frequency: string
  company_export_recipients: string[] | null
  company_export_last_sent_at: string | null
}

const COMPANY_FIELDS =
  'company_id, auto_export_enabled, auto_export_frequency, auto_export_recipients, auto_export_last_sent_at, ' +
  'company_export_enabled, company_export_frequency, company_export_recipients, company_export_last_sent_at'

interface PersonalToolRow {
  id: string
  owner_id: string
  number: string | null
  number_numeric: number | null
  name: string
  photo_url: string | null
  holder_type: string
  lent_to_name: string | null
  lent_location: string | null
  created_at: string
  images?: { image_url: string; is_primary: boolean; uploaded_at: string }[]
}

interface CompanyToolRow {
  id: string
  number: string | null
  number_numeric: number | null
  name: string
  description: string | null
  current_owner: string | null
  deleted_owner_name: string | null
  estimated_cost: number | null
  photo_url: string | null
  created_at: string
  images?: { image_url: string; is_primary: boolean; uploaded_at: string }[]
}

type CellValue = string | number

// PostgREST/Supabase caps each request at max_rows (1000). A single
// .select() of tool_transactions therefore only returns the 1000 newest
// rows company-wide, so tools whose latest transfer is older show up as
// "No Location" even though the admin portal (search RPC / DISTINCT ON)
// still has a location. Page through every row so the export matches.
const PAGE_SIZE = 1000

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
}

async function fetchAllRows<T>(
  page: (from: number, to: number) => Promise<{ data: T[] | null; error: { message: string } | null }>
): Promise<{ data: T[]; error: { message: string } | null }> {
  const all: T[] = []
  let from = 0
  for (;;) {
    const { data, error } = await page(from, from + PAGE_SIZE - 1)
    if (error) return { data: all, error }
    const rows = data ?? []
    all.push(...rows)
    if (rows.length < PAGE_SIZE) break
    from += PAGE_SIZE
  }
  return { data: all, error: null }
}

type ToolLocation = { location: string; stored_at: string }

async function latestLocByTool(
  admin: ReturnType<typeof createClient>,
  companyId: string,
  toolIds: string[]
): Promise<{ data: Map<string, ToolLocation>; error: { message: string } | null }> {
  const locByTool = new Map<string, ToolLocation>()
  if (toolIds.length === 0) return { data: locByTool, error: null }

  const applyRows = (rows: { tool_id: string; location?: string; stored_at?: string }[]) => {
    for (const tx of rows) {
      if (tx.tool_id && !locByTool.has(tx.tool_id)) {
        locByTool.set(tx.tool_id, { location: tx.location || '', stored_at: tx.stored_at || '' })
      }
    }
  }

  // Same one-row-per-tool lookup the admin search / mobile All Tools screens use.
  const chunkSize = 200
  let rpcOk = true
  for (let i = 0; i < toolIds.length; i += chunkSize) {
    const chunk = toolIds.slice(i, i + chunkSize)
    const { data, error } = await admin.rpc('latest_transactions_for_tools', { p_tool_ids: chunk })
    if (error) {
      rpcOk = false
      locByTool.clear()
      break
    }
    applyRows((data || []) as { tool_id: string; location?: string; stored_at?: string }[])
  }
  if (rpcOk) return { data: locByTool, error: null }

  const { data: txRows, error: txError } = await fetchAllRows<{
    tool_id: string
    location: string
    stored_at: string
  }>(async (from, to) => {
    const result = await admin
      .from('tool_transactions')
      .select('tool_id, location, stored_at, timestamp')
      .eq('company_id', companyId)
      .order('timestamp', { ascending: false })
      .order('id', { ascending: false })
      .range(from, to)
    return { data: result.data, error: result.error }
  })
  if (txError) return { data: locByTool, error: txError }
  applyRows(txRows as { tool_id: string; location: string; stored_at: string }[])
  return { data: locByTool, error: null }
}

// All schedule math is done in the company's local zone (Eastern) rather than
// UTC. Using UTC caused the weekday/"already sent today" checks to roll over at
// 8 PM local, so a run scheduled for a given local day could be evaluated as the
// wrong day and silently skipped.
const REPORT_TIMEZONE = 'America/New_York'
// 0 = Sunday … 6 = Saturday. Weekly reports go out on Monday.
const REPORT_WEEKDAY = 1

const WEEKDAY_INDEX: Record<string, number> = {
  Sun: 0, Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6,
}

/** Local (Eastern) calendar date as YYYY-MM-DD for the given instant. */
function easternDate(instant: Date): string {
  return new Intl.DateTimeFormat('en-CA', {
    timeZone: REPORT_TIMEZONE,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).format(instant)
}

/** Local (Eastern) day-of-week, 0 = Sunday … 6 = Saturday. */
function easternWeekday(instant: Date): number {
  const name = new Intl.DateTimeFormat('en-US', {
    timeZone: REPORT_TIMEZONE,
    weekday: 'short',
  }).format(instant)
  return WEEKDAY_INDEX[name] ?? instant.getUTCDay()
}

/** Weekly = Mondays, Monthly = the 1st (Eastern). Guard against double-sends per day. */
function isDue(frequency: string, lastSentAt: string | null, now: Date): boolean {
  const today = easternDate(now)
  if (lastSentAt && easternDate(new Date(lastSentAt)) === today) {
    return false
  }
  if (frequency === 'monthly') {
    return Number(today.slice(8, 10)) === 1
  }
  return easternWeekday(now) === REPORT_WEEKDAY
}

function escapeHtml(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

/** Photo URLs for a tool, primary first, falling back to the legacy photo_url. */
function photoArray(
  images: { image_url: string; is_primary: boolean }[] | undefined,
  fallback: string | null
): string[] {
  const sorted = (images || [])
    .slice()
    .sort((a, b) => (a.is_primary === b.is_primary ? 0 : a.is_primary ? -1 : 1))
    .map((i) => i.image_url)
  if (sorted.length === 0 && fallback) sorted.push(fallback)
  return sorted
}

function slugify(name: string): string {
  return name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '')
}

/**
 * Build a real .xlsx (base64) with AutoFilter enabled so recipients get the
 * native Excel sort/filter dropdowns out of the box. Photo columns are written
 * as clickable hyperlinks; currency columns get a $ number format.
 */
function buildXlsxBase64(opts: {
  sheetName: string
  header: string[]
  rows: CellValue[][]
  colWidths: number[]
  photoColStart: number
  currencyCols?: number[]
  metaLines?: string[]
}): string {
  const metaLines = opts.metaLines || []
  const metaRows: CellValue[][] = metaLines.map((line) => [line])
  const headerRowIdx = metaRows.length
  const aoa: CellValue[][] = [...metaRows, opts.header, ...opts.rows]
  const ws = XLSX.utils.aoa_to_sheet(aoa)

  // Sort/filter controls scoped to the header row through the last data row
  // (skipping the info rows above the table).
  const ref = ws['!ref']
  if (ref) {
    const full = XLSX.utils.decode_range(ref)
    ws['!autofilter'] = {
      ref: XLSX.utils.encode_range({ s: { r: headerRowIdx, c: full.s.c }, e: full.e }),
    }
  }
  ws['!cols'] = opts.colWidths.map((w) => ({ wch: w }))

  // Make photo cells clickable links.
  for (let r = 0; r < opts.rows.length; r++) {
    const row = opts.rows[r]
    for (let c = opts.photoColStart; c < opts.header.length; c++) {
      const val = row[c]
      if (typeof val === 'string' && val.startsWith('http')) {
        const addr = XLSX.utils.encode_cell({ r: r + 1 + headerRowIdx, c })
        ws[addr] = { t: 's', v: val, l: { Target: val, Tooltip: 'Open photo' } }
      }
    }
  }

  // Currency formatting for numeric cost cells.
  for (const cc of opts.currencyCols || []) {
    for (let r = 0; r < opts.rows.length; r++) {
      const addr = XLSX.utils.encode_cell({ r: r + 1 + headerRowIdx, c: cc })
      const cell = ws[addr]
      if (cell && typeof cell.v === 'number') cell.z = '$#,##0'
    }
  }

  const wb = XLSX.utils.book_new()
  XLSX.utils.book_append_sheet(wb, ws, opts.sheetName)
  return XLSX.write(wb, { bookType: 'xlsx', type: 'base64' }) as string
}

/** Pad photo URLs into a fixed number of trailing cells. */
function padPhotos(photos: string[], count: number): string[] {
  const out = photos.slice(0, count)
  while (out.length < count) out.push('')
  return out
}

const EMAIL_FONT = "-apple-system,BlinkMacSystemFont,'Segoe UI',Helvetica,Arial,sans-serif"

function reportDates(now: Date): { fileDate: string; displayDate: string; shortDate: string } {
  const displayDate = new Intl.DateTimeFormat('en-US', {
    timeZone: REPORT_TIMEZONE,
    month: 'long',
    day: 'numeric',
    year: 'numeric',
  }).format(now)
  const shortDate = new Intl.DateTimeFormat('en-US', {
    timeZone: REPORT_TIMEZONE,
    month: 'short',
    day: 'numeric',
    year: 'numeric',
  }).format(now)
  return { fileDate: easternDate(now), displayDate, shortDate }
}

function formatCount(n: number): string {
  return Math.round(n).toLocaleString('en-US')
}

function cadenceLabel(frequency: string | null | undefined): string {
  return frequency === 'monthly' ? 'Monthly' : 'Weekly'
}

const EMAIL_TEXT = `font-family:${EMAIL_FONT};color:#111827;`

function statTable(stats: { value: string; label: string }[]): string {
  const n = Math.max(1, stats.length)
  const gap = n > 1 ? 2 : 0
  const cell = n > 1 ? Math.floor((100 - gap * (n - 1)) / n) : 100
  const cells = stats.map((s, i) => {
    const spacer = i > 0 ? `<td width="${gap}%"></td>` : ''
    return `${spacer}<td width="${cell}%" valign="top" style="background:#f8fafc;border:1px solid #e5e7eb;border-radius:8px;padding:16px 8px;text-align:center;">
      <div style="${EMAIL_TEXT}font-size:22px;line-height:1.15;font-weight:700;">${escapeHtml(s.value)}</div>
      <div style="margin-top:6px;${EMAIL_TEXT}font-size:15px;line-height:1.35;">${escapeHtml(s.label)}</div>
    </td>`
  }).join('')
  return `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:20px 0 4px;"><tr>${cells}</tr></table>`
}

function locationTable(
  locations: { name: string; count: number }[],
  extraLocations: number
): string {
  if (locations.length === 0) return ''
  const rows = locations.map((loc) => `<tr>
      <td style="padding:10px 12px 10px 0;border-bottom:1px solid #e5e7eb;${EMAIL_TEXT}font-size:15px;line-height:1.4;">${escapeHtml(loc.name)}</td>
      <td align="right" width="72" style="padding:10px 0;border-bottom:1px solid #e5e7eb;${EMAIL_TEXT}font-size:15px;line-height:1.4;font-weight:700;">${escapeHtml(formatCount(loc.count))}</td>
    </tr>`).join('')
  const more = extraLocations > 0
    ? `<p style="margin:10px 0 0;${EMAIL_TEXT}font-size:15px;line-height:1.45;">Plus ${formatCount(extraLocations)} more in the attached spreadsheet.</p>`
    : ''
  return `<p style="margin:26px 0 8px;${EMAIL_TEXT}font-size:16px;line-height:1.3;font-weight:700;">Largest locations</p>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
      <tr>
        <td style="padding:8px 12px 8px 0;border-bottom:2px solid #e5e7eb;${EMAIL_TEXT}font-size:15px;font-weight:700;">Location</td>
        <td align="right" width="72" style="padding:8px 0;border-bottom:2px solid #e5e7eb;${EMAIL_TEXT}font-size:15px;font-weight:700;">Tools</td>
      </tr>
      ${rows}
    </table>
    ${more}`
}

/** Table-based HTML so the snapshot stays readable in Gmail and Outlook. attachmentHtml is trusted copy. */
function buildSnapshotEmail(opts: {
  preheader: string
  cadence: string
  title: string
  companyName: string
  displayDate: string
  stats: { value: string; label: string }[]
  locations?: { name: string; count: number }[]
  extraLocations?: number
  attachmentHtml: string
}): string {
  const company = escapeHtml(opts.companyName)
  const title = escapeHtml(opts.title)
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${title} — ${company}</title>
</head>
<body style="margin:0;padding:0;background:#f3f4f6;">
  <div style="display:none;max-height:0;overflow:hidden;mso-hide:all;font-size:1px;line-height:1px;color:#f3f4f6;">${escapeHtml(opts.preheader)}</div>
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f3f4f6;">
    <tr>
      <td align="center" style="padding:24px 12px;">
        <table role="presentation" width="600" cellpadding="0" cellspacing="0" style="width:600px;max-width:600px;background:#ffffff;border:1px solid #e5e7eb;border-radius:12px;">
          <tr>
            <td style="background:#2563eb;padding:20px 28px;">
              <p style="margin:0;font-family:${EMAIL_FONT};font-size:13px;line-height:1.3;letter-spacing:0.08em;text-transform:uppercase;color:#ffffff;font-weight:700;">Smarter Tracks</p>
              <p style="margin:6px 0 0;font-family:${EMAIL_FONT};font-size:20px;line-height:1.3;color:#ffffff;font-weight:700;">${escapeHtml(opts.cadence)} snapshot</p>
            </td>
          </tr>
          <tr>
            <td style="padding:28px 28px 8px;">
              <p style="margin:0;${EMAIL_TEXT}font-size:20px;line-height:1.3;font-weight:700;">${title}</p>
              <p style="margin:8px 0 0;${EMAIL_TEXT}font-size:16px;line-height:1.4;font-weight:700;">${company}</p>
              <p style="margin:2px 0 0;${EMAIL_TEXT}font-size:16px;line-height:1.4;">As of ${escapeHtml(opts.displayDate)}</p>
              ${statTable(opts.stats)}
              ${locationTable(opts.locations || [], opts.extraLocations || 0)}
              <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:24px 0 8px;">
                <tr>
                  <td style="background:#f8fafc;border:1px solid #e5e7eb;border-radius:8px;padding:14px 16px;">
                    <p style="margin:0;${EMAIL_TEXT}font-size:15px;line-height:1.5;"><strong>Full list attached.</strong> ${opts.attachmentHtml}</p>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
          <tr>
            <td style="padding:8px 28px 24px;">
              <p style="margin:0;padding-top:16px;border-top:1px solid #e5e7eb;${EMAIL_TEXT}font-size:15px;line-height:1.5;">Sent automatically by Smarter Tracks.</p>
            </td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>`
}

async function getActiveCompanyName(
  admin: ReturnType<typeof createClient>,
  companyId: string
): Promise<string | null> {
  const { data } = await admin
    .from('companies')
    .select('name, is_active')
    .eq('id', companyId)
    .single()
  if (!data || (data as { is_active: boolean }).is_active === false) return null
  return (data as { name: string }).name || 'Company'
}

async function sendReport(opts: {
  recipients: string[]
  subject: string
  html: string
  filename: string
  contentBase64: string
}): Promise<{ ok: boolean; detail?: string }> {
  const payload: Record<string, unknown> = {
    from: EXPORT_FROM_EMAIL,
    to: opts.recipients,
    subject: opts.subject,
    html: opts.html,
    attachments: [
      { filename: opts.filename, content: opts.contentBase64, content_type: XLSX_CONTENT_TYPE },
    ],
  }
  if (EXPORT_REPLY_TO) payload.reply_to = EXPORT_REPLY_TO

  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${RESEND_API_KEY}`,
    },
    body: JSON.stringify(payload),
  })

  if (!res.ok) {
    const detail = await res.text()
    return { ok: false, detail: detail.slice(0, 300) }
  }
  return { ok: true }
}

// ---- Personal tools report ------------------------------------------------

async function exportPersonal(
  admin: ReturnType<typeof createClient>,
  company: CompanyRow
): Promise<{ company_id: string; type: ExportType; status: string; detail?: string }> {
  const recipients = (company.auto_export_recipients || []).map((r) => (r || '').trim()).filter(Boolean)
  if (recipients.length === 0) {
    return { company_id: company.company_id, type: 'personal', status: 'skipped', detail: 'no recipients configured' }
  }
  const companyName = await getActiveCompanyName(admin, company.company_id)
  if (!companyName) {
    return { company_id: company.company_id, type: 'personal', status: 'skipped', detail: 'company inactive' }
  }

  const { data: userRows, error: usersError } = await admin
    .from('users')
    .select('id, name, email')
    .eq('company_id', company.company_id)
  if (usersError) {
    return { company_id: company.company_id, type: 'personal', status: 'error', detail: usersError.message }
  }

  const owners = new Map<string, { name: string; email: string }>()
  for (const u of (userRows || []) as { id: string; name: string; email: string }[]) {
    owners.set(u.id, { name: u.name || u.email || 'Unknown', email: u.email || '' })
  }
  const ownerIds = [...owners.keys()]

  let tools: PersonalToolRow[] = []
  if (ownerIds.length > 0) {
    const { data: toolRows, error: toolsError } = await admin
      .from('personal_tools')
      .select(
        'id, owner_id, number, number_numeric, name, photo_url, holder_type, lent_to_name, lent_location, created_at, images:personal_tool_images(image_url, is_primary, uploaded_at)'
      )
      .in('owner_id', ownerIds)
      .eq('is_deleted', false)
    if (toolsError) {
      return { company_id: company.company_id, type: 'personal', status: 'error', detail: toolsError.message }
    }
    tools = (toolRows || []) as PersonalToolRow[]
  }

  const sorted = [...tools].sort((a, b) => {
    const an = owners.get(a.owner_id)?.name || ''
    const bn = owners.get(b.owner_id)?.name || ''
    if (an !== bn) return an.localeCompare(bn)
    return (a.number_numeric ?? 0) - (b.number_numeric ?? 0)
  })

  const photoCount = Math.max(1, ...sorted.map((t) => photoArray(t.images, t.photo_url).length))
  const fixed = ['Employee', 'Email', 'Tool #', 'Tool Name', 'Status', 'Lent To', 'Location', 'Date Added']
  const header = [...fixed, ...Array.from({ length: photoCount }, (_, i) => `Photo ${i + 1}`)]

  const rows: CellValue[][] = sorted.map((tool) => {
    const owner = owners.get(tool.owner_id)
    const isLent = tool.holder_type === 'lent'
    return [
      owner?.name || 'Unknown',
      owner?.email || '',
      tool.number ?? '',
      tool.name,
      isLent ? 'Lent out' : 'In possession',
      isLent ? tool.lent_to_name || '' : '',
      isLent ? tool.lent_location || '' : '',
      tool.created_at ? new Date(tool.created_at).toISOString().slice(0, 10) : '',
      ...padPhotos(photoArray(tool.images, tool.photo_url), photoCount),
    ]
  })

  const colWidths = [22, 26, 8, 28, 16, 22, 22, 12, ...Array(photoCount).fill(44)]
  const now = new Date()
  const dates = reportDates(now)
  const filename = `${slugify(companyName) || 'company'}-personal-tool-inventory-${dates.fileDate}.xlsx`
  const contentBase64 = buildXlsxBase64({
    sheetName: 'Personal Tools',
    header,
    rows,
    colWidths,
    photoColStart: fixed.length,
    metaLines: [`Company: ${companyName}`, `Generated: ${dates.displayDate}`],
  })

  const totalTools = tools.length
  const lentCount = tools.filter((t) => t.holder_type === 'lent').length
  const employeesWithTools = new Set(tools.map((t) => t.owner_id)).size
  const stats = [
    { value: formatCount(totalTools), label: 'Tools tracked' },
    { value: formatCount(employeesWithTools), label: employeesWithTools === 1 ? 'Employee' : 'Employees' },
  ]
  if (lentCount > 0) stats.push({ value: formatCount(lentCount), label: 'Lent out' })

  const preheader = lentCount > 0
    ? `${formatCount(totalTools)} personal tools across ${formatCount(employeesWithTools)} employees. ${formatCount(lentCount)} lent out. Full spreadsheet attached.`
    : `${formatCount(totalTools)} personal tools across ${formatCount(employeesWithTools)} employees. Full spreadsheet attached.`

  const html = buildSnapshotEmail({
    preheader,
    cadence: cadenceLabel(company.auto_export_frequency),
    title: 'Personal tool inventory',
    companyName,
    displayDate: dates.displayDate,
    stats,
    attachmentHtml: 'Each photo is a clickable link, and Excel sort and filter are already turned on.',
  })

  const sent = await sendReport({
    recipients,
    subject: `${companyName} — Personal Tool Inventory — ${dates.shortDate}`,
    html,
    filename,
    contentBase64,
  })
  if (!sent.ok) {
    return { company_id: company.company_id, type: 'personal', status: 'error', detail: sent.detail }
  }
  return { company_id: company.company_id, type: 'personal', status: 'sent', detail: `${totalTools} tools` }
}

// ---- Company tools report -------------------------------------------------

function ownerLabel(tool: CompanyToolRow, owners: Map<string, { name: string }>): string {
  if (tool.current_owner && owners.has(tool.current_owner)) {
    return owners.get(tool.current_owner)!.name
  }
  if (tool.deleted_owner_name) return `${tool.deleted_owner_name} (removed)`
  return 'Unassigned'
}

async function exportCompanyTools(
  admin: ReturnType<typeof createClient>,
  company: CompanyRow
): Promise<{ company_id: string; type: ExportType; status: string; detail?: string }> {
  const recipients = (company.company_export_recipients || []).map((r) => (r || '').trim()).filter(Boolean)
  if (recipients.length === 0) {
    return { company_id: company.company_id, type: 'company', status: 'skipped', detail: 'no recipients configured' }
  }
  const companyName = await getActiveCompanyName(admin, company.company_id)
  if (!companyName) {
    return { company_id: company.company_id, type: 'company', status: 'skipped', detail: 'company inactive' }
  }

  const { data: userRows, error: usersError } = await admin
    .from('users')
    .select('id, name')
    .eq('company_id', company.company_id)
  if (usersError) {
    return { company_id: company.company_id, type: 'company', status: 'error', detail: usersError.message }
  }
  const owners = new Map<string, { name: string }>()
  for (const u of (userRows || []) as { id: string; name: string }[]) {
    owners.set(u.id, { name: u.name || 'Unknown' })
  }

  const { data: toolRows, error: toolsError } = await fetchAllRows<CompanyToolRow>(async (from, to) => {
    const result = await admin
      .from('tools')
      .select(
        'id, number, number_numeric, name, description, current_owner, deleted_owner_name, estimated_cost, photo_url, created_at, images:tool_images(image_url, is_primary, uploaded_at)'
      )
      .eq('company_id', company.company_id)
      .eq('is_deleted', false)
      .order('id', { ascending: true })
      .range(from, to)
    return { data: (result.data || null) as CompanyToolRow[] | null, error: result.error }
  })
  if (toolsError) {
    return { company_id: company.company_id, type: 'company', status: 'error', detail: toolsError.message }
  }
  const tools = toolRows

  // Latest transaction per tool — same source as the admin Tools page
  // (search RPC DISTINCT ON), not a truncated 1000-row dump of all txs.
  const { data: locByTool, error: txError } = await latestLocByTool(
    admin,
    company.company_id,
    tools.map((t) => t.id)
  )
  if (txError) {
    return { company_id: company.company_id, type: 'company', status: 'error', detail: txError.message }
  }

  const sorted = [...tools].sort((a, b) => {
    const al = (locByTool.get(a.id)?.location || '').trim()
    const bl = (locByTool.get(b.id)?.location || '').trim()
    if (!al && bl) return 1
    if (al && !bl) return -1
    const byLoc = al.toLowerCase().localeCompare(bl.toLowerCase())
    if (byLoc !== 0) return byLoc
    return (a.number_numeric ?? 999999) - (b.number_numeric ?? 999999)
  })

  const photoCount = Math.max(1, ...sorted.map((t) => photoArray(t.images, t.photo_url).length))
  const fixed = ['Location', 'Stored At', 'Tool #', 'Tool Name', 'Description', 'Current Owner', 'Est. Cost', 'Date Added']
  const header = [...fixed, ...Array.from({ length: photoCount }, (_, i) => `Photo ${i + 1}`)]

  const rows: CellValue[][] = sorted.map((tool) => {
    const loc = locByTool.get(tool.id)
    return [
      loc?.location || 'No Location',
      loc?.stored_at || '',
      tool.number ?? '',
      tool.name,
      tool.description || '',
      ownerLabel(tool, owners),
      tool.estimated_cost != null ? tool.estimated_cost : '',
      tool.created_at ? new Date(tool.created_at).toISOString().slice(0, 10) : '',
      ...padPhotos(photoArray(tool.images, tool.photo_url), photoCount),
    ]
  })

  const colWidths = [22, 18, 8, 28, 36, 22, 10, 12, ...Array(photoCount).fill(44)]
  const now = new Date()
  const dates = reportDates(now)
  const filename = `${slugify(companyName) || 'company'}-company-tool-inventory-${dates.fileDate}.xlsx`
  const contentBase64 = buildXlsxBase64({
    sheetName: 'Company Tools',
    header,
    rows,
    colWidths,
    photoColStart: fixed.length,
    currencyCols: [6],
    metaLines: [`Company: ${companyName}`, `Generated: ${dates.displayDate}`],
  })

  const totalTools = tools.length
  const byLoc = new Map<string, { name: string; count: number }>()
  for (const tool of tools) {
    const raw = (locByTool.get(tool.id)?.location || '').trim()
    if (!raw) continue
    const key = raw.toLowerCase()
    const existing = byLoc.get(key)
    if (existing) existing.count += 1
    else byLoc.set(key, { name: raw, count: 1 })
  }
  const ranked = [...byLoc.values()].sort((a, b) => b.count - a.count || a.name.localeCompare(b.name))
  const topLocations = ranked.slice(0, 3)
  const locationCount = ranked.length

  const stats = [
    { value: formatCount(totalTools), label: 'Tools tracked' },
    { value: formatCount(locationCount), label: locationCount === 1 ? 'Location' : 'Locations' },
  ]

  const preheader = `${formatCount(totalTools)} tools across ${formatCount(locationCount)} locations. Full spreadsheet attached.`

  const html = buildSnapshotEmail({
    preheader,
    cadence: cadenceLabel(company.company_export_frequency),
    title: 'Company tool inventory',
    companyName,
    displayDate: dates.displayDate,
    stats,
    locations: topLocations,
    extraLocations: Math.max(0, ranked.length - topLocations.length),
    attachmentHtml: 'The spreadsheet is sorted by location. Each photo is a clickable link, and Excel sort and filter are already turned on.',
  })

  const sent = await sendReport({
    recipients,
    subject: `Company Tool Inventory — ${companyName} — ${dates.shortDate}`,
    html,
    filename,
    contentBase64,
  })
  if (!sent.ok) {
    return { company_id: company.company_id, type: 'company', status: 'error', detail: sent.detail }
  }
  return { company_id: company.company_id, type: 'company', status: 'sent', detail: `${totalTools} tools` }
}

// ---- Request handler ------------------------------------------------------

serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }

  if (!RESEND_API_KEY) {
    return json({ error: 'RESEND_API_KEY is not configured' }, 500)
  }

  const admin = createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    Deno.env.get('SERVICE_KEY') ?? ''
  )

  // Parse the body once (it can only be read a single time).
  let body: { type?: string; one_off?: boolean; company_id?: string } | null = null
  try {
    body = await req.json()
  } catch (_e) {
    body = null
  }

  // Three ways in:
  //  1) The scheduler sends the shared CRON secret -> process every due company.
  //  2) The CRON secret + { one_off, company_id, type } -> force-send ONE company
  //     immediately (used by the one-off "test the scheduler" feature). Never
  //     advances the weekly/monthly clock.
  //  3) An admin clicks "Send test now" (their JWT) -> force-send their own company.
  const cronSecret = req.headers.get('x-cron-secret') || ''
  let mode: 'cron' | 'manual'
  let manualCompanyId: string | null = null
  let manualType: ExportType = 'personal'

  if (CRON_SECRET && cronSecret === CRON_SECRET) {
    mode = 'cron'
  } else {
    const authHeader = req.headers.get('Authorization') || ''
    const token = authHeader.replace('Bearer ', '')
    if (!token) return json({ error: 'Unauthorized' }, 401)
    const { data: { user }, error: authError } = await admin.auth.getUser(token)
    if (authError || !user) return json({ error: 'Invalid token' }, 401)
    const { data: profile } = await admin
      .from('users')
      .select('role, company_id')
      .eq('id', user.id)
      .single()
    const prof = profile as { role: string; company_id: string | null } | null
    if (!prof || prof.role !== 'admin' || !prof.company_id) {
      return json({ error: 'Only company admins can run this' }, 403)
    }
    mode = 'manual'
    manualCompanyId = prof.company_id
    if (body?.type === 'company' || body?.type === 'personal') manualType = body.type
  }

  const now = new Date()
  const results: { company_id: string; type: ExportType; status: string; detail?: string }[] = []

  // One-off scheduled run for a single company (force-send, ignore the clock).
  if (mode === 'cron' && body?.one_off && body?.company_id) {
    const oneOffType: ExportType = body.type === 'company' ? 'company' : 'personal'
    const { data, error } = await admin
      .from('company_settings')
      .select(COMPANY_FIELDS)
      .eq('company_id', body.company_id)
      .maybeSingle()
    if (error) return json({ error: error.message }, 500)
    if (!data) {
      return json({ error: 'No export settings found for that company.' }, 400)
    }
    const company = data as CompanyRow
    const r =
      oneOffType === 'company'
        ? await exportCompanyTools(admin, company)
        : await exportPersonal(admin, company)
    return json({ mode: 'one_off', type: oneOffType, results: [r] })
  }

  if (mode === 'cron') {
    const { data, error } = await admin
      .from('company_settings')
      .select(COMPANY_FIELDS)
      .or('auto_export_enabled.eq.true,company_export_enabled.eq.true')
    if (error) return json({ error: error.message }, 500)

    for (const company of (data || []) as CompanyRow[]) {
      if (
        company.auto_export_enabled &&
        isDue(company.auto_export_frequency || 'weekly', company.auto_export_last_sent_at, now)
      ) {
        try {
          const r = await exportPersonal(admin, company)
          results.push(r)
          if (r.status === 'sent') {
            await admin
              .from('company_settings')
              .update({ auto_export_last_sent_at: now.toISOString() })
              .eq('company_id', company.company_id)
          }
        } catch (e) {
          results.push({ company_id: company.company_id, type: 'personal', status: 'error', detail: (e as Error).message })
        }
      }
      if (
        company.company_export_enabled &&
        isDue(company.company_export_frequency || 'weekly', company.company_export_last_sent_at, now)
      ) {
        try {
          const r = await exportCompanyTools(admin, company)
          results.push(r)
          if (r.status === 'sent') {
            await admin
              .from('company_settings')
              .update({ company_export_last_sent_at: now.toISOString() })
              .eq('company_id', company.company_id)
          }
        } catch (e) {
          results.push({ company_id: company.company_id, type: 'company', status: 'error', detail: (e as Error).message })
        }
      }
    }
    return json({ mode, processed: results.length, results })
  }

  // Manual single-company test (never advances the schedule clock).
  const { data, error } = await admin
    .from('company_settings')
    .select(COMPANY_FIELDS)
    .eq('company_id', manualCompanyId)
    .maybeSingle()
  if (error) return json({ error: error.message }, 500)
  if (!data) {
    return json({ error: 'No export settings found. Add recipients and save first.' }, 400)
  }

  const company = data as CompanyRow
  const r =
    manualType === 'company'
      ? await exportCompanyTools(admin, company)
      : await exportPersonal(admin, company)
  results.push(r)
  return json({ mode, type: manualType, processed: results.length, results })
})
