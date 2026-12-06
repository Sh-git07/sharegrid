// Follows Supabase Edge Function standards (Deno)
import { serve } from 'https://deno.land/std@0.168.0/http/server.ts'
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-demo-secret',
}

serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }

  try {
    // Fail closed if DEMO_RESET_SECRET is unset or blank
    const demoSecret = Deno.env.get('DEMO_RESET_SECRET')
    if (!demoSecret || demoSecret.trim() === '') {
      return new Response(
        JSON.stringify({ error: 'Server misconfigured: DEMO_RESET_SECRET is not set' }),
        {
          status: 503,
          headers: { ...corsHeaders, 'Content-Type': 'application/json' },
        }
      )
    }

    const incomingSecret = req.headers.get('x-demo-secret')
    if (!incomingSecret || incomingSecret !== demoSecret) {
      return new Response(JSON.stringify({ error: 'Unauthorized: Invalid demo reset secret' }), {
        status: 401,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      })
    }

    const supabaseUrl = Deno.env.get('SUPABASE_URL')!
    const supabaseServiceRole = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
    const adminClient = createClient(supabaseUrl, supabaseServiceRole)

    // Scope strictly to users where profiles.is_demo = true
    const { data: demoProfiles, error: profErr } = await adminClient
      .from('profiles')
      .select('id')
      .eq('is_demo', true)
    if (profErr) throw profErr

    const demoUserIds = (demoProfiles || []).map((p: { id: string }) => p.id)
    if (demoUserIds.length === 0) {
      return new Response(
        JSON.stringify({ success: true, message: 'No demo user rows found to clean.', demoUsers: 0 }),
        {
          status: 200,
          headers: { ...corsHeaders, 'Content-Type': 'application/json' },
        }
      )
    }

    const [{ data: demoBookings }, { data: demoIncidents }, { data: demoReports }, { data: demoTrainings }] =
      await Promise.all([
        adminClient.from('bookings').select('id').in('requester_id', demoUserIds),
        adminClient.from('incidents').select('id').in('reporter_id', demoUserIds),
        adminClient.from('condition_reports').select('id').in('reporter_id', demoUserIds),
        adminClient.from('training_records').select('id').in('user_id', demoUserIds),
      ])

    const demoBookingIds = (demoBookings || []).map((b: { id: string }) => b.id)

    const [{ data: bookingIncidents }, { data: bookingReports }] = await Promise.all([
      demoBookingIds.length > 0
        ? adminClient.from('incidents').select('id').in('booking_id', demoBookingIds)
        : Promise.resolve({ data: [] as Array<{ id: string }> }),
      demoBookingIds.length > 0
        ? adminClient.from('condition_reports').select('id').in('booking_id', demoBookingIds)
        : Promise.resolve({ data: [] as Array<{ id: string }> }),
    ])

    const demoIncidentIds = Array.from(
      new Set([
        ...(demoIncidents || []).map((i: { id: string }) => i.id),
        ...(bookingIncidents || []).map((i: { id: string }) => i.id),
      ])
    )
    const demoReportIds = Array.from(
      new Set([
        ...(demoReports || []).map((r: { id: string }) => r.id),
        ...(bookingReports || []).map((r: { id: string }) => r.id),
      ])
    )
    const demoTrainingIds = (demoTrainings || []).map((t: { id: string }) => t.id)

    // Delete strictly in FK dependency order for demo users only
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

    return new Response(
      JSON.stringify({
        success: true,
        message: 'Demo data for demo users cleaned successfully',
        deletedForDemoUsers: demoUserIds.length,
        bookingsCleared: demoBookingIds.length,
        incidentsCleared: demoIncidentIds.length,
      }),
      {
        status: 200,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      }
    )
  } catch (err: any) {
    return new Response(JSON.stringify({ error: err.message }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    })
  }
})
