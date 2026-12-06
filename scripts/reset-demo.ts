import { createClient } from '@supabase/supabase-js'
import * as dotenv from 'dotenv'
import * as path from 'path'

dotenv.config({ path: path.resolve(process.cwd(), '.env.local') })

const supabaseUrl = process.env.VITE_SUPABASE_URL
const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY

// Guard 1: Must explicitly opt-in via VITE_DEMO_MODE=true or DEMO_RESET_ALLOW=true
if (process.env.VITE_DEMO_MODE !== 'true' && process.env.DEMO_RESET_ALLOW !== 'true') {
  console.error('ABORTED: Set VITE_DEMO_MODE=true or DEMO_RESET_ALLOW=true to allow demo reset.')
  process.exit(1)
}

if (!supabaseUrl || !serviceRoleKey) {
  console.error('Missing VITE_SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY')
  process.exit(1)
}

const isConfirmed = process.argv.includes('--confirm')
const adminClient = createClient(supabaseUrl, serviceRoleKey)

async function countRows(table: string, column: string, ids: string[]): Promise<number> {
  if (ids.length === 0) return 0
  const { count, error } = await adminClient
    .from(table)
    .select('id', { count: 'exact', head: true })
    .in(column, ids)
  if (error) throw error
  return count || 0
}

async function resetDemo() {
  console.log('Inspecting demo-user records (profiles.is_demo = true)...')

  // Scope strictly to demo users
  const { data: demoProfiles, error: profErr } = await adminClient
    .from('profiles')
    .select('id')
    .eq('is_demo', true)
  if (profErr) throw profErr

  const demoUserIds = (demoProfiles || []).map((p) => p.id)
  if (demoUserIds.length === 0) {
    console.log('No demo profiles found (is_demo = true). Nothing to delete.')
    return
  }

  const [{ data: demoBookings }, { data: demoIncidents }, { data: demoReports }, { data: demoTrainings }] =
    await Promise.all([
      adminClient.from('bookings').select('id').in('requester_id', demoUserIds),
      adminClient.from('incidents').select('id').in('reporter_id', demoUserIds),
      adminClient.from('condition_reports').select('id').in('reporter_id', demoUserIds),
      adminClient.from('training_records').select('id').in('user_id', demoUserIds),
    ])

  const demoBookingIds = (demoBookings || []).map((b) => b.id)

  // Also include incidents/reports attached to demo bookings
  const [{ data: bookingIncidents }, { data: bookingReports }] = await Promise.all([
    demoBookingIds.length > 0
      ? adminClient.from('incidents').select('id').in('booking_id', demoBookingIds)
      : Promise.resolve({ data: [] as Array<{ id: string }> }),
    demoBookingIds.length > 0
      ? adminClient.from('condition_reports').select('id').in('booking_id', demoBookingIds)
      : Promise.resolve({ data: [] as Array<{ id: string }> }),
  ])

  const demoIncidentIds = Array.from(
    new Set([...(demoIncidents || []).map((i) => i.id), ...(bookingIncidents || []).map((i) => i.id)])
  )
  const demoReportIds = Array.from(
    new Set([...(demoReports || []).map((r) => r.id), ...(bookingReports || []).map((r) => r.id)])
  )
  const demoTrainingIds = (demoTrainings || []).map((t) => t.id)

  // Compute exact counts in dependency order
  const counts = {
    incident_updates_by_incident: await countRows('incident_updates', 'incident_id', demoIncidentIds),
    incidents: demoIncidentIds.length,
    condition_report_images: await countRows('condition_report_images', 'report_id', demoReportIds),
    condition_reports: demoReportIds.length,
    booking_decisions: await countRows('booking_decisions', 'booking_id', demoBookingIds),
    waitlist_entries: await countRows('waitlist_entries', 'requester_id', demoUserIds),
    usage_records: await countRows('usage_records', 'user_id', demoUserIds),
    notifications: await countRows('notifications', 'recipient_id', demoUserIds),
    bookings: demoBookingIds.length,
    eligibility_reviews: await countRows('eligibility_reviews', 'user_id', demoUserIds),
    training_records: demoTrainingIds.length,
  }

  console.log(`Found ${demoUserIds.length} demo user(s). Rows queued for deletion:`)
  console.table(counts)

  if (!isConfirmed) {
    console.error('ABORTED: Dry run only. Pass --confirm to delete the demo-user rows listed above.')
    process.exit(1)
  }

  // Delete strictly in FK dependency order, scoped to demoUserIds / child IDs
  if (demoIncidentIds.length > 0) {
    await adminClient.from('incident_updates').delete().in('incident_id', demoIncidentIds)
  }
  await adminClient.from('incident_updates').delete().in('author_id', demoUserIds)
  if (demoIncidentIds.length > 0) {
    await adminClient.from('incidents').delete().in('id', demoIncidentIds)
  }

  if (demoReportIds.length > 0) {
    await adminClient.from('condition_report_images').delete().in('report_id', demoReportIds)
    await adminClient.from('condition_reports').delete().in('id', demoReportIds)
  }

  if (demoBookingIds.length > 0) {
    await adminClient.from('booking_decisions').delete().in('booking_id', demoBookingIds)
    await adminClient.from('waitlist_entries').delete().in('booking_id', demoBookingIds)
    await adminClient.from('usage_records').delete().in('booking_id', demoBookingIds)
  }
  await adminClient.from('waitlist_entries').delete().in('requester_id', demoUserIds)
  await adminClient.from('usage_records').delete().in('user_id', demoUserIds)
  await adminClient.from('notifications').delete().in('recipient_id', demoUserIds)

  if (demoBookingIds.length > 0) {
    await adminClient.from('bookings').delete().in('id', demoBookingIds)
  }

  if (demoTrainingIds.length > 0) {
    await adminClient.from('eligibility_reviews').delete().in('training_record_id', demoTrainingIds)
  }
  await adminClient.from('eligibility_reviews').delete().in('user_id', demoUserIds)
  await adminClient.from('training_records').delete().in('user_id', demoUserIds)

  console.log('Demo transaction data for demo users cleared. Re-running seed...')
  const { execSync } = await import('child_process')
  execSync('npx tsx scripts/seed-demo-users.ts', { stdio: 'inherit' })
  console.log('Demo reset complete.')
}

resetDemo().catch((err) => {
  console.error(err)
  process.exit(1)
})
