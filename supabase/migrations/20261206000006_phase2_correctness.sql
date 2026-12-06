-- Phase 2: Correctness (Usage cap accounting, Dashboard stats RPC, Booking finalisation)

-- =====================================================================
-- 1. check_eligibility: existing_hours + requested_hours <= max_rolling_hours_30d
-- =====================================================================
CREATE OR REPLACE FUNCTION public.check_eligibility(
  p_user_id uuid,
  p_resource_id uuid,
  p_requested_hours numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  req RECORD;
  u_profile RECORD;
  r_rec RECORD;
  t_record RECORD;
  all_satisfied jsonb := '[]'::jsonb;
  all_missing jsonb := '[]'::jsonb;
  all_expiring jsonb := '[]'::jsonb;
  all_next_steps jsonb := '[]'::jsonb;
  is_eligible boolean := true;
  total_hours numeric := 0;
  v_caller uuid := auth.uid();
  v_jwt_role text := current_setting('request.jwt.claim.role', true);
BEGIN
  IF v_caller IS NULL AND v_jwt_role IS DISTINCT FROM 'service_role' AND current_user NOT IN ('postgres', 'supabase_admin') THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_caller IS NOT NULL AND p_user_id != v_caller
     AND NOT public.has_role('MANAGER')
     AND NOT public.has_role('ADMIN')
     AND NOT EXISTS (
       SELECT 1 FROM public.resources r
       WHERE r.id = p_resource_id AND (r.owner_id = v_caller OR r.manager_id = v_caller)
     ) THEN
    RAISE EXCEPTION 'Unauthorized: cannot check eligibility for another user';
  END IF;

  SELECT * INTO u_profile FROM public.profiles WHERE id = p_user_id;
  SELECT * INTO r_rec FROM public.resources WHERE id = p_resource_id;

  IF u_profile IS NULL OR r_rec IS NULL THEN
    RETURN jsonb_build_object(
      'eligible', false,
      'satisfied', '[]'::jsonb,
      'missing', jsonb_build_array('User or resource not found'),
      'expiring', '[]'::jsonb,
      'nextSteps', '[]'::jsonb,
      'verificationStatus', 'INELIGIBLE'
    );
  END IF;

  IF r_rec.institution_id IS NOT NULL AND u_profile.institution_id IS NOT NULL THEN
    IF r_rec.institution_id = u_profile.institution_id THEN
      all_satisfied := all_satisfied || jsonb_build_object('type', 'INSTITUTION', 'title', 'Campus Member');
    ELSE
      is_eligible := false;
      all_missing := all_missing || jsonb_build_object('type', 'INSTITUTION', 'title', 'Cross-institution sharing not enabled');
      all_next_steps := all_next_steps || 'Contact institution admin for cross-campus access authorization';
    END IF;
  END IF;

  FOR req IN SELECT * FROM public.resource_requirements WHERE resource_id = p_resource_id LOOP
    IF req.requirement_type = 'TRAINING' OR req.requirement_type = 'QUALIFICATION' THEN
      SELECT * INTO t_record FROM public.training_records
      WHERE user_id = p_user_id
        AND course_code = req.training_course_code
        AND verification_status = 'VERIFIED'
        AND (expires_at IS NULL OR expires_at > now())
      ORDER BY issued_at DESC LIMIT 1;

      IF t_record IS NOT NULL THEN
        all_satisfied := all_satisfied || jsonb_build_object(
          'type', req.requirement_type,
          'title', req.title,
          'code', req.training_course_code,
          'expires_at', t_record.expires_at
        );
        IF t_record.expires_at IS NOT NULL AND t_record.expires_at <= (now() + interval '14 days') THEN
          all_expiring := all_expiring || jsonb_build_object(
            'title', req.title,
            'expires_at', t_record.expires_at
          );
        END IF;
      ELSE
        SELECT * INTO t_record FROM public.training_records
        WHERE user_id = p_user_id
          AND course_code = req.training_course_code
          AND verification_status = 'PENDING'
        ORDER BY created_at DESC LIMIT 1;

        is_eligible := false;
        IF t_record IS NOT NULL THEN
          all_missing := all_missing || jsonb_build_object(
            'type', req.requirement_type,
            'title', req.title || ' (Verification Pending)',
            'status', 'PENDING_REVIEW'
          );
          all_next_steps := all_next_steps || ('Awaiting manager verification for ' || req.title);
        ELSE
          all_missing := all_missing || jsonb_build_object(
            'type', req.requirement_type,
            'title', req.title,
            'status', 'MISSING',
            'course_code', req.training_course_code
          );
          all_next_steps := all_next_steps || ('Submit evidence or certificate for ' || req.title);
        END IF;
      END IF;

    ELSIF req.requirement_type = 'VERIFIED_ACCOUNT' THEN
      IF u_profile.email IS NOT NULL THEN
        all_satisfied := all_satisfied || jsonb_build_object('type', 'VERIFIED_ACCOUNT', 'title', 'Account Verified');
      ELSE
        is_eligible := false;
        all_missing := all_missing || jsonb_build_object('type', 'VERIFIED_ACCOUNT', 'title', 'Unverified Account');
        all_next_steps := all_next_steps || 'Complete profile email verification';
      END IF;

    ELSIF req.requirement_type = 'DEPOSIT' THEN
      all_satisfied := all_satisfied || jsonb_build_object('type', 'DEPOSIT', 'title', 'Security Deposit Agreed');
    END IF;
  END LOOP;

  -- Sum 30-day rolling usage: count APPROVED, CHECKED_IN, COMPLETED (and active return/overdue/incident),
  -- exclude cancelled and rejected bookings.
  SELECT COALESCE(SUM(u.duration_hours), 0) INTO total_hours
  FROM public.usage_records u
  LEFT JOIN public.bookings b ON b.id = u.booking_id
  WHERE u.user_id = p_user_id
    AND u.recorded_at >= (now() - interval '30 days')
    AND COALESCE(u.is_cancelled, false) = false
    AND (
      b.id IS NULL
      OR b.status IN ('APPROVED', 'CHECKED_IN', 'RETURN_PENDING_INSPECTION', 'OVERDUE', 'INCIDENT_REPORTED', 'COMPLETED')
    );

  IF r_rec.max_rolling_hours_30d IS NOT NULL
     AND (total_hours + COALESCE(p_requested_hours, 0)) > r_rec.max_rolling_hours_30d THEN
    is_eligible := false;
    all_missing := all_missing || jsonb_build_object(
      'type', 'USAGE_CAP',
      'title', '30-Day Rolling Usage Limit Exceeded (' || ROUND(total_hours + COALESCE(p_requested_hours, 0), 2) || '/' || r_rec.max_rolling_hours_30d || ' hrs)'
    );
    all_next_steps := all_next_steps || 'Wait for previous bookings to roll off the 30-day window or shorten the requested duration';
  END IF;

  RETURN jsonb_build_object(
    'eligible', is_eligible,
    'satisfied', all_satisfied,
    'missing', all_missing,
    'expiring', all_expiring,
    'nextSteps', all_next_steps,
    'verificationStatus', CASE WHEN is_eligible THEN 'ELIGIBLE' ELSE 'INELIGIBLE' END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.check_eligibility(uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.check_eligibility(uuid, uuid, numeric) TO authenticated;

-- =====================================================================
-- 2. approve_booking: upsert/avoid duplicate usage_records per booking
-- =====================================================================
CREATE OR REPLACE FUNCTION public.approve_booking(
  p_booking_id uuid,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b_rec RECORD;
  r_rec RECORD;
  caller_id uuid := auth.uid();
  eligibility_res jsonb;
  v_req_hours numeric;
BEGIN
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT * INTO b_rec
  FROM public.bookings
  WHERE id = p_booking_id
  FOR UPDATE;

  IF b_rec IS NULL THEN
    RAISE EXCEPTION 'Booking not found.';
  END IF;

  IF b_rec.status NOT IN ('PENDING_APPROVAL', 'WAITLISTED') THEN
    RAISE EXCEPTION 'Booking cannot be approved from status %', b_rec.status;
  END IF;

  SELECT * INTO r_rec
  FROM public.resources
  WHERE id = b_rec.resource_id;

  IF NOT (
    caller_id = r_rec.owner_id OR
    caller_id = r_rec.manager_id OR
    public.has_role('MANAGER') OR
    public.has_role('ADMIN')
  ) THEN
    RAISE EXCEPTION 'Unauthorized: Only the resource owner, manager, or admin can approve this booking.';
  END IF;

  v_req_hours := ROUND(EXTRACT(EPOCH FROM (b_rec.end_time - b_rec.start_time)) / 3600.0, 2);
  eligibility_res := public.check_eligibility(b_rec.requester_id, b_rec.resource_id, v_req_hours);
  IF (eligibility_res->>'eligible')::boolean = false THEN
    RAISE EXCEPTION 'Cannot approve: Requester is no longer eligible (%: %)',
      jsonb_array_length(eligibility_res->'missing'),
      eligibility_res->'missing';
  END IF;

  BEGIN
    UPDATE public.bookings
    SET
      status = 'APPROVED',
      notes = COALESCE(p_note, notes),
      updated_at = now()
    WHERE id = p_booking_id;
  EXCEPTION
    WHEN exclusion_violation THEN
      RAISE EXCEPTION 'This time slot (including buffer) conflicts with an existing approved booking.';
  END;

  INSERT INTO public.booking_decisions (
    booking_id,
    reviewer_id,
    decision,
    reason
  ) VALUES (
    p_booking_id,
    caller_id,
    'APPROVED',
    p_note
  );

  UPDATE public.usage_records
  SET
    duration_hours = v_req_hours,
    is_cancelled = false,
    is_late_cancellation = false,
    recorded_at = now()
  WHERE booking_id = b_rec.id;

  IF NOT FOUND THEN
    INSERT INTO public.usage_records (
      user_id,
      resource_id,
      booking_id,
      category_id,
      duration_hours
    ) VALUES (
      b_rec.requester_id,
      b_rec.resource_id,
      b_rec.id,
      r_rec.category_id,
      v_req_hours
    );
  END IF;

  INSERT INTO public.notifications (
    recipient_id,
    title,
    message,
    type,
    entity_type,
    entity_id
  ) VALUES (
    b_rec.requester_id,
    'Booking Approved',
    'Your reservation for ' || r_rec.title || ' from ' ||
      to_char(b_rec.start_time AT TIME ZONE 'Asia/Kolkata', 'Mon DD, HH24:MI') || ' to ' ||
      to_char(b_rec.end_time AT TIME ZONE 'Asia/Kolkata', 'HH24:MI') || ' has been approved.',
    'BOOKING_APPROVED',
    'booking',
    b_rec.id
  );

  INSERT INTO public.audit_logs (
    actor_id,
    action,
    entity_type,
    entity_id,
    explanation,
    before_state,
    after_state
  ) VALUES (
    caller_id,
    'APPROVE_BOOKING',
    'booking',
    p_booking_id,
    'Booking approved by resource owner/manager',
    jsonb_build_object('status', b_rec.status),
    jsonb_build_object('status', 'APPROVED', 'note', p_note)
  );

  RETURN jsonb_build_object('success', true, 'booking_id', p_booking_id, 'status', 'APPROVED');
END;
$$;

REVOKE ALL ON FUNCTION public.approve_booking(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_booking(uuid, text) TO authenticated;

-- =====================================================================
-- 3. transition_booking: cancel usage on CANCELLED, finalise on COMPLETED
-- =====================================================================
CREATE OR REPLACE FUNCTION public.transition_booking(
  p_booking_id uuid,
  p_target_status text,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b_rec RECORD;
  r_rec RECORD;
  caller_id uuid := auth.uid();
  valid_transition boolean := false;
  v_is_requester boolean;
  v_is_staff boolean;
  v_final_hours numeric;
BEGIN
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT * INTO b_rec FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF b_rec IS NULL THEN
    RAISE EXCEPTION 'Booking not found';
  END IF;

  SELECT * INTO r_rec FROM public.resources WHERE id = b_rec.resource_id;

  IF b_rec.status = 'PENDING_APPROVAL' AND p_target_status IN ('REJECTED', 'WAITLISTED', 'CANCELLED') THEN
    valid_transition := true;
  ELSIF b_rec.status = 'APPROVED' AND p_target_status IN ('CHECKED_IN', 'CANCELLED') THEN
    valid_transition := true;
  ELSIF b_rec.status = 'CHECKED_IN' AND p_target_status IN ('RETURN_PENDING_INSPECTION', 'OVERDUE', 'INCIDENT_REPORTED') THEN
    valid_transition := true;
  ELSIF b_rec.status = 'RETURN_PENDING_INSPECTION' AND p_target_status IN ('COMPLETED', 'INCIDENT_REPORTED') THEN
    valid_transition := true;
  ELSIF b_rec.status = 'WAITLISTED' AND p_target_status IN ('CANCELLED', 'PENDING_APPROVAL') THEN
    valid_transition := true;
  ELSIF b_rec.status = 'OVERDUE' AND p_target_status IN ('RETURN_PENDING_INSPECTION', 'COMPLETED', 'INCIDENT_REPORTED') THEN
    valid_transition := true;
  ELSIF b_rec.status = 'INCIDENT_REPORTED' AND p_target_status IN ('COMPLETED') THEN
    valid_transition := true;
  END IF;

  IF NOT valid_transition THEN
    RAISE EXCEPTION 'Illegal state transition from % to %', b_rec.status, p_target_status;
  END IF;

  v_is_requester := (caller_id = b_rec.requester_id);
  v_is_staff := (
    caller_id = r_rec.owner_id
    OR caller_id = r_rec.manager_id
    OR public.has_role('MANAGER')
    OR public.has_role('ADMIN')
  );

  CASE p_target_status
    WHEN 'CHECKED_IN', 'RETURN_PENDING_INSPECTION' THEN
      IF NOT (v_is_requester OR v_is_staff) THEN
        RAISE EXCEPTION 'Only requester, owner, manager, or admin can check in or return this booking.';
      END IF;
    WHEN 'REJECTED', 'COMPLETED', 'WAITLISTED', 'OVERDUE', 'PENDING_APPROVAL' THEN
      IF NOT v_is_staff THEN
        RAISE EXCEPTION 'Only owner, manager, or admin can transition booking to %.', p_target_status;
      END IF;
    WHEN 'CANCELLED' THEN
      IF NOT (v_is_requester OR v_is_staff) THEN
        RAISE EXCEPTION 'Unauthorized to cancel this booking.';
      END IF;
    WHEN 'INCIDENT_REPORTED' THEN
      IF NOT (v_is_requester OR v_is_staff) THEN
        RAISE EXCEPTION 'Only requester, owner, manager, or admin can report an incident on this booking.';
      END IF;
    ELSE
      RAISE EXCEPTION 'Unsupported or unauthorized target booking status: %', p_target_status;
  END CASE;

  UPDATE public.bookings
  SET
    status = p_target_status,
    notes = COALESCE(p_notes, notes),
    updated_at = now()
  WHERE id = p_booking_id;

  -- Usage accounting updates
  IF p_target_status = 'CANCELLED' THEN
    UPDATE public.usage_records
    SET
      is_cancelled = true,
      is_late_cancellation = (b_rec.start_time <= now() + make_interval(hours => COALESCE(r_rec.min_notice_hours, 0)))
    WHERE booking_id = p_booking_id;
  ELSIF p_target_status = 'COMPLETED' THEN
    v_final_hours := ROUND(
      EXTRACT(EPOCH FROM (
        CASE
          WHEN now() > b_rec.end_time THEN now() - b_rec.start_time
          ELSE b_rec.end_time - b_rec.start_time
        END
      )) / 3600.0,
      2
    );

    UPDATE public.usage_records
    SET
      duration_hours = v_final_hours,
      is_cancelled = false,
      recorded_at = now()
    WHERE booking_id = p_booking_id;

    IF NOT FOUND THEN
      INSERT INTO public.usage_records (
        user_id,
        resource_id,
        booking_id,
        category_id,
        duration_hours,
        is_cancelled,
        recorded_at
      ) VALUES (
        b_rec.requester_id,
        b_rec.resource_id,
        b_rec.id,
        r_rec.category_id,
        v_final_hours,
        false,
        now()
      );
    END IF;
  END IF;

  IF p_target_status IN ('REJECTED', 'WAITLISTED') THEN
    INSERT INTO public.booking_decisions (booking_id, reviewer_id, decision, reason)
    VALUES (p_booking_id, caller_id, p_target_status, p_notes);
  END IF;

  IF p_target_status = 'REJECTED' THEN
    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (b_rec.requester_id, 'Booking Rejected', 'Your reservation for ' || r_rec.title || ' was rejected: ' || COALESCE(p_notes, 'No reason specified'), 'BOOKING_REJECTED', 'booking', b_rec.id);
  ELSIF p_target_status = 'COMPLETED' THEN
    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (b_rec.requester_id, 'Booking Completed', 'Your return for ' || r_rec.title || ' has been inspected and completed. Thank you!', 'BOOKING_COMPLETED', 'booking', b_rec.id);
  ELSIF p_target_status = 'CHECKED_IN' THEN
    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (r_rec.owner_id, 'Resource Checked In', b_rec.purpose || ' has been checked in for ' || r_rec.title, 'RESOURCE_CHECKED_IN', 'booking', b_rec.id);
  ELSIF p_target_status = 'RETURN_PENDING_INSPECTION' THEN
    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (r_rec.owner_id, 'Return Awaiting Inspection', 'Item returned for ' || r_rec.title || '. Please inspect and confirm.', 'RETURN_PENDING_INSPECTION', 'booking', b_rec.id);
  ELSIF p_target_status = 'WAITLISTED' THEN
    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (b_rec.requester_id, 'Booking Waitlisted', 'Your reservation for ' || r_rec.title || ' was placed on the waitlist.', 'BOOKING_WAITLISTED', 'booking', b_rec.id);
  ELSIF p_target_status = 'OVERDUE' THEN
    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (b_rec.requester_id, 'Booking Overdue', 'Your booking for ' || r_rec.title || ' is overdue. Please return immediately.', 'BOOKING_OVERDUE', 'booking', b_rec.id);
  END IF;

  INSERT INTO public.audit_logs (
    actor_id, action, entity_type, entity_id, explanation, before_state, after_state
  ) VALUES (
    caller_id,
    'TRANSITION_BOOKING',
    'booking',
    p_booking_id,
    'Status transitioned from ' || b_rec.status || ' to ' || p_target_status,
    jsonb_build_object('status', b_rec.status),
    jsonb_build_object('status', p_target_status, 'notes', p_notes)
  );

  RETURN jsonb_build_object('success', true, 'status', p_target_status);
END;
$$;

REVOKE ALL ON FUNCTION public.transition_booking(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.transition_booking(uuid, text, text) TO authenticated;

-- =====================================================================
-- 4. promote_waitlist: pass booking duration into check_eligibility
-- =====================================================================
CREATE OR REPLACE FUNCTION public.promote_waitlist(p_resource_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  w_rec RECORD;
  r_rec RECORD;
  b_rec RECORD;
  v_req_hours numeric := 0;
  eligibility_res jsonb;
  v_caller uuid := auth.uid();
  v_jwt_role text := current_setting('request.jwt.claim.role', true);
BEGIN
  IF v_caller IS NULL THEN
    IF v_jwt_role IS DISTINCT FROM 'service_role' AND current_user NOT IN ('postgres', 'supabase_admin') THEN
      RAISE EXCEPTION 'Unauthorized';
    END IF;
  ELSIF NOT (public.is_resource_manager(p_resource_id) OR public.has_role('ADMIN')) THEN
    RAISE EXCEPTION 'Unauthorized: only resource owner, manager, admin, or service role can promote waitlist';
  END IF;

  SELECT * INTO r_rec FROM public.resources WHERE id = p_resource_id;
  IF r_rec IS NULL THEN
    RETURN jsonb_build_object('promoted', false, 'reason', 'Resource not found');
  END IF;

  SELECT * INTO w_rec
  FROM public.waitlist_entries
  WHERE resource_id = p_resource_id AND status = 'WAITING'
  ORDER BY position ASC, created_at ASC
  LIMIT 1
  FOR UPDATE;

  IF w_rec IS NULL THEN
    RETURN jsonb_build_object('promoted', false, 'reason', 'No waitlist entries');
  END IF;

  SELECT * INTO b_rec FROM public.bookings WHERE id = w_rec.booking_id;
  IF b_rec IS NOT NULL THEN
    v_req_hours := ROUND(EXTRACT(EPOCH FROM (b_rec.end_time - b_rec.start_time)) / 3600.0, 2);
  END IF;

  eligibility_res := public.check_eligibility(w_rec.requester_id, p_resource_id, v_req_hours);

  IF (eligibility_res->>'eligible')::boolean = true THEN
    UPDATE public.waitlist_entries SET status = 'PROMOTED' WHERE id = w_rec.id;
    UPDATE public.bookings SET status = 'PENDING_APPROVAL', updated_at = now() WHERE id = w_rec.booking_id;

    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (
      w_rec.requester_id,
      'Waitlist Promotion',
      'A slot freed up for ' || r_rec.title || '! Your booking has been moved to pending approval.',
      'WAITLIST_PROMOTED',
      'booking',
      w_rec.booking_id
    );

    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (
      r_rec.owner_id,
      'Waitlist Entry Promoted',
      'A waitlist request for ' || r_rec.title || ' is now ready for your review.',
      'WAITLIST_PROMOTED',
      'booking',
      w_rec.booking_id
    );

    RETURN jsonb_build_object('promoted', true, 'booking_id', w_rec.booking_id);
  ELSE
    INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
    VALUES (
      r_rec.owner_id,
      'Waitlist Entry Ineligible',
      'A waitlisted user for ' || r_rec.title || ' is currently ineligible. Manual review required.',
      'WAITLIST_ATTENTION',
      'booking',
      w_rec.booking_id
    );

    RETURN jsonb_build_object('promoted', false, 'reason', 'Next entry ineligible');
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.promote_waitlist(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.promote_waitlist(uuid) TO authenticated, service_role;

-- =====================================================================
-- 5. get_dashboard_stats(): single RPC with 30-day rolling filter & scope
-- =====================================================================
CREATE OR REPLACE FUNCTION public.get_dashboard_stats()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller uuid := auth.uid();
  v_is_campus boolean;
  v_total_hours numeric := 0;
  v_active_count int := 0;
  v_incident_count int := 0;
  v_verified_count int := 0;
  v_category_usage jsonb := '[]'::jsonb;
  v_status_data jsonb := '[]'::jsonb;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  v_is_campus := public.has_role('ADMIN') OR public.has_role('MANAGER');

  -- 30-day rolling usage hours (excluding cancelled & rejected)
  SELECT ROUND(COALESCE(SUM(u.duration_hours), 0), 1) INTO v_total_hours
  FROM public.usage_records u
  LEFT JOIN public.bookings b ON b.id = u.booking_id
  WHERE u.recorded_at >= (now() - interval '30 days')
    AND COALESCE(u.is_cancelled, false) = false
    AND (b.id IS NULL OR b.status NOT IN ('CANCELLED', 'REJECTED'))
    AND (v_is_campus OR u.user_id = v_caller);

  SELECT COUNT(*)::int INTO v_active_count
  FROM public.bookings
  WHERE status IN ('APPROVED', 'CHECKED_IN', 'RETURN_PENDING_INSPECTION')
    AND (v_is_campus OR requester_id = v_caller);

  SELECT COUNT(*)::int INTO v_incident_count
  FROM public.incidents
  WHERE status NOT IN ('RESOLVED', 'DISMISSED')
    AND (v_is_campus OR reporter_id = v_caller OR assignee_id = v_caller);

  SELECT COUNT(*)::int INTO v_verified_count
  FROM public.training_records
  WHERE verification_status = 'VERIFIED'
    AND (expires_at IS NULL OR expires_at > now())
    AND (v_is_campus OR user_id = v_caller);

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'name', split_part(c.name, ' ', 1),
        'fullName', c.name,
        'hours', ROUND(COALESCE(cat_totals.hours, 0), 1)
      )
      ORDER BY c.name
    ),
    '[]'::jsonb
  ) INTO v_category_usage
  FROM public.categories c
  LEFT JOIN (
    SELECT
      u.category_id,
      SUM(u.duration_hours) AS hours
    FROM public.usage_records u
    LEFT JOIN public.bookings b ON b.id = u.booking_id
    WHERE u.recorded_at >= (now() - interval '30 days')
      AND COALESCE(u.is_cancelled, false) = false
      AND (b.id IS NULL OR b.status NOT IN ('CANCELLED', 'REJECTED'))
      AND (v_is_campus OR u.user_id = v_caller)
    GROUP BY u.category_id
  ) cat_totals ON cat_totals.category_id = c.id;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'name', replace(status, '_', ' '),
        'value', cnt
      )
    ),
    '[]'::jsonb
  ) INTO v_status_data
  FROM (
    SELECT status, COUNT(*)::int AS cnt
    FROM public.bookings
    WHERE v_is_campus OR requester_id = v_caller
    GROUP BY status
    ORDER BY status
  ) s;

  RETURN jsonb_build_object(
    'scope', CASE WHEN v_is_campus THEN 'CAMPUS' ELSE 'PERSONAL' END,
    'totalHours', v_total_hours,
    'activeCount', v_active_count,
    'incidentCount', v_incident_count,
    'verifiedCount', v_verified_count,
    'categoryUsage', v_category_usage,
    'statusData', v_status_data
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_dashboard_stats() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_stats() TO authenticated;
