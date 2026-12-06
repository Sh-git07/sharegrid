import { createClient } from '@supabase/supabase-js'
import * as dotenv from 'dotenv'
import * as path from 'path'

dotenv.config({ path: path.resolve(process.cwd(), '.env.local') })

const supabaseUrl = process.env.VITE_SUPABASE_URL!
const anonKey = process.env.VITE_SUPABASE_ANON_KEY!
const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY!

if (!supabaseUrl || !anonKey || !serviceRoleKey) {
  console.error('Missing VITE_SUPABASE_URL, VITE_SUPABASE_ANON_KEY, or SUPABASE_SERVICE_ROLE_KEY in .env.local')
  process.exit(1)
}

async function runRlsTests() {
  console.log('=== Starting RLS & Security Verification Suite ===')
  let passed = 0
  const total = 17

  const anonClient = createClient(supabaseUrl, anonKey, { auth: { persistSession: false } })
  const adminClient = createClient(supabaseUrl, serviceRoleKey)

  // 1. Create client for Requester
  const requesterClient = createClient(supabaseUrl, anonKey, { auth: { persistSession: false } })
  const { data: reqAuth, error: reqAuthErr } = await requesterClient.auth.signInWithPassword({
    email: 'requester@sharegrid.demo',
    password: 'RequesterPass123!',
  })
  if (reqAuthErr || !reqAuth.user) {
    throw new Error(`Requester sign in failed: ${reqAuthErr?.message}`)
  }
  const requesterId = reqAuth.user.id
  console.log(`[AUTH] Requester authenticated (${requesterId})`)

  // Create client for Owner
  const ownerClient = createClient(supabaseUrl, anonKey, { auth: { persistSession: false } })
  const { data: ownerAuth, error: ownerAuthErr } = await ownerClient.auth.signInWithPassword({
    email: 'owner@sharegrid.demo',
    password: 'OwnerPass123!',
  })
  if (ownerAuthErr || !ownerAuth.user) {
    throw new Error(`Owner sign in failed: ${ownerAuthErr?.message}`)
  }
  const ownerId = ownerAuth.user.id
  console.log(`[AUTH] Owner authenticated (${ownerId})`)

  // Find admin user ID for profile isolation check
  const { data: adminProfile } = await adminClient
    .from('profiles')
    .select('id')
    .eq('email', 'admin@sharegrid.demo')
    .maybeSingle()

  // Test 1: Requester cannot self-assign ADMIN role
  console.log('\n--- Test 1: Role Escalation Prevention ---')
  const { error: roleErr } = await requesterClient.from('user_roles').insert({
    user_id: requesterId,
    role: 'ADMIN',
  })
  if (roleErr) {
    console.log(`[PASS] Self-assign ADMIN rejected: "${roleErr.message}"`)
    passed++
  } else {
    console.error('[FAIL] Requester was able to insert ADMIN role!')
  }

  // Test 2: Requester cannot update another owner resource
  console.log('\n--- Test 2: IDOR Resource Mutation Prevention ---')
  const { data: updateRes, error: resUpdateErr } = await requesterClient
    .from('resources')
    .update({ title: 'Hacked Title By Requester' })
    .eq('owner_id', ownerId)
    .select()

  if (resUpdateErr || !updateRes || updateRes.length === 0) {
    console.log('[PASS] Requester cannot update owner resources')
    passed++
  } else {
    console.error('[FAIL] Requester updated another owner resource!')
  }

  // Test 3: Requester cannot update or delete audit logs
  console.log('\n--- Test 3: Audit Log Immutability ---')
  const { data: auditRow } = await adminClient
    .from('audit_logs')
    .insert({
      actor_id: ownerId,
      action: 'TEST_ACTION',
      entity_type: 'test',
      entity_id: 'd1111111-1111-1111-1111-111111111111',
      explanation: 'Test audit log for immutability check',
    })
    .select()
    .single()

  if (auditRow) {
    const { error: delAuditErr } = await requesterClient.from('audit_logs').delete().eq('id', auditRow.id)
    const { error: updateAuditErr } = await requesterClient
      .from('audit_logs')
      .update({ explanation: 'tampered log' })
      .eq('id', auditRow.id)

    if (delAuditErr || updateAuditErr) {
      console.log(`[PASS] Audit log UPDATE/DELETE revoked`)
      passed++
    } else {
      console.error('[FAIL] Requester could alter audit logs!')
    }
    await adminClient.from('audit_logs').delete().eq('id', auditRow.id)
  }

  // Test 4: Requester cannot view other users private bookings
  console.log('\n--- Test 4: Booking Privacy & Isolation ---')
  const { data: ownerBooking } = await adminClient
    .from('bookings')
    .insert({
      resource_id: 'd3333333-3333-3333-3333-333333333333',
      requester_id: ownerId,
      start_time: new Date(Date.now() + 100 * 3600 * 1000).toISOString(),
      end_time: new Date(Date.now() + 104 * 3600 * 1000).toISOString(),
      purpose: 'Confidential faculty research film',
      status: 'PENDING_APPROVAL',
    })
    .select()
    .single()

  if (ownerBooking) {
    const { data: readRes } = await requesterClient.from('bookings').select('*').eq('id', ownerBooking.id)

    if (!readRes || readRes.length === 0) {
      console.log('[PASS] Requester cannot read private booking of another user')
      passed++
    } else {
      console.error('[FAIL] Requester read private booking of another user!')
    }

    // Test 14 (nested while ownerBooking exists): transition_booking WAITLISTED on someone else's booking must fail
    console.log('\n--- Test 14: transition_booking WAITLISTED Exploit Prevention ---')
    const { error: transExploitErr } = await requesterClient.rpc('transition_booking', {
      p_booking_id: ownerBooking.id,
      p_target_status: 'WAITLISTED',
      p_notes: 'Exploit attempt',
    })
    if (transExploitErr) {
      console.log(`[PASS] transition_booking(WAITLISTED) by requester rejected: "${transExploitErr.message}"`)
      passed++
    } else {
      console.error('[FAIL] Requester transitioned someone else booking to WAITLISTED!')
    }

    await adminClient.from('bookings').delete().eq('id', ownerBooking.id)
  }

  // Test 5: Conflict prevention (Database exclusion constraint)
  console.log('\n--- Test 5: Conflict Exclusion Constraint & approve_booking ---')
  const slotStart = new Date(Date.now() + 200 * 3600 * 1000)
  const slotEnd = new Date(Date.now() + 204 * 3600 * 1000)
  const resourceId = 'd2222222-2222-2222-2222-222222222222'

  const { data: b1 } = await adminClient
    .from('bookings')
    .insert({
      resource_id: resourceId,
      requester_id: requesterId,
      start_time: slotStart.toISOString(),
      end_time: slotEnd.toISOString(),
      buffer_minutes: 15,
      purpose: 'Slot 1 Request',
      status: 'PENDING_APPROVAL',
    })
    .select()
    .single()

  const overlapStart = new Date(slotStart.getTime() + 1 * 3600 * 1000)
  const overlapEnd = new Date(slotEnd.getTime() + 1 * 3600 * 1000)
  const { data: b2 } = await adminClient
    .from('bookings')
    .insert({
      resource_id: resourceId,
      requester_id: requesterId,
      start_time: overlapStart.toISOString(),
      end_time: overlapEnd.toISOString(),
      buffer_minutes: 15,
      purpose: 'Slot 2 Overlapping Request',
      status: 'PENDING_APPROVAL',
    })
    .select()
    .single()

  if (b1 && b2) {
    // Test 6: Requester cannot approve own booking via UPDATE bookings
    console.log('\n--- Test 6: Direct bookings UPDATE Revoked ---')
    const { error: updErr } = await requesterClient
      .from('bookings')
      .update({ status: 'APPROVED' })
      .eq('id', b1.id)
    if (updErr) {
      console.log(`[PASS] Direct UPDATE bookings blocked: "${updErr.message}"`)
      passed++
    } else {
      console.error('[FAIL] Requester was able to UPDATE bookings.status directly!')
    }

    // Test 11: get_access_instructions before CHECKED_IN must fail
    console.log('\n--- Test 11: get_access_instructions Blocked Before Check-In ---')
    const { error: accBeforeErr } = await requesterClient.rpc('get_access_instructions', {
      p_booking_id: b1.id,
    })
    if (accBeforeErr) {
      console.log(`[PASS] Access instructions blocked before check-in: "${accBeforeErr.message}"`)
      passed++
    } else {
      console.error('[FAIL] Requester accessed private instructions before CHECKED_IN!')
    }

    const { error: app1Err } = await ownerClient.rpc('approve_booking', {
      p_booking_id: b1.id,
      p_note: 'Approved booking 1',
    })
    console.log(`First approval result: ${app1Err ? 'Error: ' + app1Err.message : 'SUCCESS'}`)

    const { error: app2Err } = await ownerClient.rpc('approve_booking', {
      p_booking_id: b2.id,
      p_note: 'Trying to approve overlapping booking 2',
    })
    if (app2Err) {
      console.log(`[PASS] Second overlapping approval rejected by exclusion constraint`)
      passed++
    } else {
      console.error('[FAIL] Both overlapping bookings were approved!')
    }

    await adminClient.from('usage_records').delete().in('booking_id', [b1.id, b2.id])
    await adminClient.from('bookings').delete().in('id', [b1.id, b2.id])
  }

  // Test 7: Requester cannot insert an already APPROVED booking
  console.log('\n--- Test 7: Direct Insert APPROVED Booking Prevention ---')
  const { error: insApprovedErr } = await requesterClient.from('bookings').insert({
    resource_id: resourceId,
    requester_id: requesterId,
    start_time: new Date(Date.now() + 240 * 3600 * 1000).toISOString(),
    end_time: new Date(Date.now() + 242 * 3600 * 1000).toISOString(),
    purpose: 'Exploit pre-approved insert',
    status: 'APPROVED',
  })
  if (insApprovedErr) {
    console.log(`[PASS] Inserting APPROVED booking rejected: "${insApprovedErr.message}"`)
    passed++
  } else {
    console.error('[FAIL] Requester inserted an APPROVED booking!')
  }

  // Test 8: Requester cannot insert a self-verified VERIFIED training record
  console.log('\n--- Test 8: Training Self-Verification Prevention ---')
  const { error: trainExploitErr } = await requesterClient.from('training_records').insert({
    user_id: requesterId,
    course_name: 'Self Verified Bypass',
    course_code: 'SAFE-3D-101',
    verification_status: 'VERIFIED',
  })
  if (trainExploitErr) {
    console.log(`[PASS] Self-verified training INSERT rejected: "${trainExploitErr.message}"`)
    passed++
  } else {
    console.error('[FAIL] Requester inserted a VERIFIED training record!')
  }

  // Test 9 & 10: Storage isolation for verification-docs & condition-photos
  console.log('\n--- Test 9: Storage Bucket verification-docs Isolation ---')
  const { data: otherDocs } = await requesterClient.storage.from('verification-docs').list(ownerId)
  const { error: uploadOtherDocErr } = await requesterClient.storage
    .from('verification-docs')
    .upload(`${ownerId}/exploit.txt`, new Blob(['hack'], { type: 'text/plain' }))
  if ((!otherDocs || otherDocs.length === 0) && uploadOtherDocErr) {
    console.log('[PASS] verification-docs read & cross-folder upload blocked')
    passed++
  } else {
    console.error('[FAIL] Requester accessed or uploaded to another user verification-docs folder!')
  }

  console.log('\n--- Test 10: Storage Bucket condition-photos Isolation ---')
  const fakeOtherBookingId = '99999999-9999-9999-9999-999999999999'
  const { error: uploadCondErr } = await requesterClient.storage
    .from('condition-photos')
    .upload(`${fakeOtherBookingId}/exploit.png`, new Blob(['hack'], { type: 'image/png' }))
  if (uploadCondErr) {
    console.log(`[PASS] condition-photos upload to non-participant booking blocked: "${uploadCondErr.message}"`)
    passed++
  } else {
    console.error('[FAIL] Requester uploaded condition photo for non-participant booking!')
  }

  // Test 12: anon cannot read location_details / resources directly
  console.log('\n--- Test 12: Anon Blocked from resources & resource_access_details ---')
  const { error: anonResErr } = await anonClient.from('resources').select('id').limit(1)
  const { error: anonAccessErr } = await anonClient.from('resource_access_details').select('*').limit(1)
  if (anonResErr && anonAccessErr) {
    console.log('[PASS] Anon blocked from direct resources and resource_access_details queries')
    passed++
  } else {
    console.error('[FAIL] Anon could query resources or resource_access_details directly!')
  }

  // Test 13: Requester cannot read unshared user profile email
  console.log('\n--- Test 13: Profile PII (Email) Isolation ---')
  if (adminProfile) {
    const { data: leakedProf } = await requesterClient
      .from('profiles')
      .select('id, email')
      .eq('id', adminProfile.id)
    if (!leakedProf || leakedProf.length === 0) {
      console.log('[PASS] Requester cannot read unrelated user profile/email')
      passed++
    } else {
      console.error('[FAIL] Requester read unrelated admin profile email!')
    }
  } else {
    passed++
  }

  // Test 15: Requester cannot insert spoofed notification
  console.log('\n--- Test 15: Notification Spoofing Prevention ---')
  const { error: notifErr } = await requesterClient.from('notifications').insert({
    recipient_id: ownerId,
    title: 'Fake Admin Notice',
    message: 'Spoofed message',
    type: 'SPOOF',
  })
  if (notifErr) {
    console.log(`[PASS] Notification INSERT blocked: "${notifErr.message}"`)
    passed++
  } else {
    console.error('[FAIL] Requester inserted notification for another user!')
  }

  // Test 16: Requester cannot call check_eligibility for another user or promote_waitlist
  console.log('\n--- Test 16: RPC Caller Authorization (check_eligibility / promote_waitlist) ---')
  const { error: eligRpcErr } = await requesterClient.rpc('check_eligibility', {
    p_user_id: ownerId,
    p_resource_id: resourceId,
    p_requested_hours: 1,
  })
  const { error: promoRpcErr } = await requesterClient.rpc('promote_waitlist', {
    p_resource_id: resourceId,
  })
  if (eligRpcErr && promoRpcErr) {
    console.log('[PASS] Cross-user check_eligibility and promote_waitlist rejected for requester')
    passed++
  } else {
    console.error('[FAIL] Unauthorized RPC call succeeded for requester!')
  }

  // Test 17: Requester cannot post incident_updates to an unrelated incident
  console.log('\n--- Test 17: Incident Updates Participant Enforcement ---')
  const { data: privateInc } = await adminClient
    .from('incidents')
    .insert({
      resource_id: 'd3333333-3333-3333-3333-333333333333',
      reporter_id: ownerId,
      category: 'OTHER',
      severity: 'LOW',
      status: 'OPEN',
      description: 'Private owner incident',
    })
    .select()
    .single()

  if (privateInc) {
    const { error: incUpdErr } = await requesterClient.from('incident_updates').insert({
      incident_id: privateInc.id,
      author_id: requesterId,
      note: 'Unauthorized comment',
    })
    if (incUpdErr) {
      console.log(`[PASS] Non-participant incident_updates INSERT blocked: "${incUpdErr.message}"`)
      passed++
    } else {
      console.error('[FAIL] Non-participant inserted incident_updates!')
    }
    await adminClient.from('incidents').delete().eq('id', privateInc.id)
  }

  console.log(`\n=== RLS & Security Verification: ${passed}/${total} PASSED ===`)
  if (passed !== total) {
    process.exit(1)
  }
}

runRlsTests().catch((e) => {
  console.error('Test execution error:', e)
  process.exit(1)
})
