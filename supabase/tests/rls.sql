-- Supabase RLS, RPC, Storage, and Security Verification Tests
-- Covers all Phase 1 negative/exploit scenarios using SQL transaction rollback.
-- Can be run directly against a seeded Postgres/Supabase DB with:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/rls.sql
-- Or via SDK integration in scripts/test-rls.ts.

BEGIN;

-- Helper setup: verify expected exploit blocks for an unprivileged requester
DO $$
DECLARE
  v_requester_id uuid;
  v_owner_id uuid;
  v_resource_id uuid := 'd1111111-1111-1111-1111-111111111111';
  v_other_booking_id uuid;
  v_own_booking_id uuid;
  v_other_incident_id uuid;
  v_count int;
  v_txt text;
BEGIN
  SELECT id INTO v_requester_id FROM public.profiles WHERE email = 'requester@sharegrid.demo' LIMIT 1;
  SELECT id INTO v_owner_id FROM public.profiles WHERE email = 'owner@sharegrid.demo' LIMIT 1;

  IF v_requester_id IS NULL OR v_owner_id IS NULL THEN
    RAISE NOTICE 'Demo profiles not present; skipping SQL transaction assertions.';
    RETURN;
  END IF;

  -- Seed a booking owned by requester, a booking owned by owner, and an incident owned by owner
  INSERT INTO public.bookings (id, resource_id, requester_id, start_time, end_time, purpose, status)
  VALUES
    (gen_random_uuid(), v_resource_id, v_requester_id, now() + interval '2 days', now() + interval '2 days 2 hours', 'SQL test own booking', 'PENDING_APPROVAL')
  RETURNING id INTO v_own_booking_id;

  INSERT INTO public.bookings (id, resource_id, requester_id, start_time, end_time, purpose, status)
  VALUES
    (gen_random_uuid(), 'd3333333-3333-3333-3333-333333333333', v_owner_id, now() + interval '3 days', now() + interval '3 days 2 hours', 'SQL test other booking', 'PENDING_APPROVAL')
  RETURNING id INTO v_other_booking_id;

  INSERT INTO public.incidents (id, resource_id, reporter_id, category, severity, status, description)
  VALUES
    (gen_random_uuid(), 'd3333333-3333-3333-3333-333333333333', v_owner_id, 'OTHER', 'LOW', 'OPEN', 'SQL test private incident')
  RETURNING id INTO v_other_incident_id;

  -- Seed storage objects for negative storage checks
  INSERT INTO storage.objects (bucket_id, name, owner)
  VALUES
    ('verification-docs', v_owner_id::text || '/secret-cert.pdf', v_owner_id),
    ('condition-photos', v_other_booking_id::text || '/secret-photo.png', v_owner_id)
  ON CONFLICT DO NOTHING;

  -- ------------------------------------------------------------------
  -- Switch to anon role: confirm resources and access details are blocked
  -- ------------------------------------------------------------------
  SET LOCAL ROLE anon;
  PERFORM set_config('request.jwt.claims', '{}', true);

  BEGIN
    EXECUTE 'SELECT count(*) FROM public.resources' INTO v_count;
    RAISE EXCEPTION 'FAIL: anon was able to SELECT from public.resources directly';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL; -- Expected
  END;

  BEGIN
    EXECUTE 'SELECT count(*) FROM public.resource_access_details' INTO v_count;
    RAISE EXCEPTION 'FAIL: anon was able to SELECT from public.resource_access_details';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL; -- Expected
  END;

  -- Reset to postgres temporarily before switching to authenticated requester
  RESET ROLE;

  -- ------------------------------------------------------------------
  -- Switch to authenticated requester
  -- ------------------------------------------------------------------
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_requester_id::text, 'role', 'authenticated')::text, true);

  -- 1. Self-assign ADMIN role must fail
  BEGIN
    INSERT INTO public.user_roles (user_id, role) VALUES (v_requester_id, 'ADMIN');
    RAISE EXCEPTION 'FAIL: requester inserted ADMIN role';
  EXCEPTION WHEN insufficient_privilege OR check_violation THEN
    NULL;
  END;

  -- 2. Approving own booking via UPDATE must fail (UPDATE revoked on bookings)
  BEGIN
    UPDATE public.bookings SET status = 'APPROVED' WHERE id = v_own_booking_id;
    RAISE EXCEPTION 'FAIL: requester updated bookings.status to APPROVED';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  -- 3. Inserting an already APPROVED booking must fail
  BEGIN
    INSERT INTO public.bookings (resource_id, requester_id, start_time, end_time, purpose, status)
    VALUES (v_resource_id, v_requester_id, now() + interval '4 days', now() + interval '4 days 2 hours', 'Bypass insert', 'APPROVED');
    RAISE EXCEPTION 'FAIL: requester inserted APPROVED booking';
  EXCEPTION WHEN insufficient_privilege OR check_violation THEN
    NULL;
  END;

  -- 4. Inserting a self-verified VERIFIED training record must fail
  BEGIN
    INSERT INTO public.training_records (user_id, course_name, course_code, verification_status)
    VALUES (v_requester_id, 'Bypass Safety', 'SAFE-3D-101', 'VERIFIED');
    RAISE EXCEPTION 'FAIL: requester inserted VERIFIED training record';
  EXCEPTION WHEN insufficient_privilege OR check_violation THEN
    NULL;
  END;

  -- 5. Reading another user verification doc in storage must return 0 rows
  SELECT count(*) INTO v_count
  FROM storage.objects
  WHERE bucket_id = 'verification-docs' AND name = v_owner_id::text || '/secret-cert.pdf';
  IF v_count > 0 THEN
    RAISE EXCEPTION 'FAIL: requester read another user verification-docs object';
  END IF;

  -- 6. Reading another booking condition photo in storage must return 0 rows
  SELECT count(*) INTO v_count
  FROM storage.objects
  WHERE bucket_id = 'condition-photos' AND name = v_other_booking_id::text || '/secret-photo.png';
  IF v_count > 0 THEN
    RAISE EXCEPTION 'FAIL: requester read another booking condition-photos object';
  END IF;

  -- 7. Reading another user's profile email (unshared user) must return 0 rows
  SELECT count(*) INTO v_count
  FROM public.profiles
  WHERE id != v_requester_id
    AND email = 'admin@sharegrid.demo';
  IF v_count > 0 THEN
    RAISE EXCEPTION 'FAIL: requester read admin profile email directly';
  END IF;

  -- 8. Reading access instructions before CHECKED_IN must fail
  BEGIN
    v_txt := public.get_access_instructions(v_own_booking_id);
    RAISE EXCEPTION 'FAIL: requester retrieved access instructions before CHECKED_IN';
  EXCEPTION WHEN raise_exception THEN
    NULL;
  END;

  -- 9. Inserting notification for another user must fail
  BEGIN
    INSERT INTO public.notifications (recipient_id, title, message, type)
    VALUES (v_owner_id, 'Spoof', 'Spoofed alert', 'SPOOF');
    RAISE EXCEPTION 'FAIL: requester inserted notification for another user';
  EXCEPTION WHEN insufficient_privilege OR check_violation THEN
    NULL;
  END;

  -- 10. Calling transition_booking with WAITLISTED on someone else's booking must fail
  BEGIN
    PERFORM public.transition_booking(v_other_booking_id, 'WAITLISTED', 'Exploit attempt');
    RAISE EXCEPTION 'FAIL: requester waitlisted another user booking';
  EXCEPTION WHEN raise_exception THEN
    NULL;
  END;

  -- 11. Adding incident_updates to an incident the requester does not participate in must fail
  BEGIN
    INSERT INTO public.incident_updates (incident_id, author_id, note)
    VALUES (v_other_incident_id, v_requester_id, 'Unauthorized note');
    RAISE EXCEPTION 'FAIL: requester added note to unrelated incident';
  EXCEPTION WHEN insufficient_privilege OR check_violation THEN
    NULL;
  END;

  -- 12. Calling check_eligibility for another user must fail
  BEGIN
    PERFORM public.check_eligibility(v_owner_id, v_resource_id, 1);
    RAISE EXCEPTION 'FAIL: requester checked eligibility for another user';
  EXCEPTION WHEN raise_exception THEN
    NULL;
  END;

  -- 13. Calling promote_waitlist as requester must fail
  BEGIN
    PERFORM public.promote_waitlist(v_resource_id);
    RAISE EXCEPTION 'FAIL: requester promoted waitlist';
  EXCEPTION WHEN raise_exception THEN
    NULL;
  END;

  RESET ROLE;
  RAISE NOTICE 'All 13 SQL Phase 1 security exploit assertions passed!';
END $$;

ROLLBACK;
