-- Phase 1: Critical Security Hardening Migration
-- Do NOT edit migrations 20261028000001..04; all remediations live here.

-- =====================================================================
-- 1. RESOURCE ACCESS DETAILS (Isolate private location_details)
-- =====================================================================
CREATE TABLE IF NOT EXISTS public.resource_access_details (
  resource_id UUID PRIMARY KEY REFERENCES public.resources(id) ON DELETE CASCADE,
  location_details TEXT,
  updated_at TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE public.resource_access_details ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.resource_access_details FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.resource_access_details TO authenticated;

-- Migrate existing location_details safely
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'resources'
      AND column_name = 'location_details'
  ) THEN
    INSERT INTO public.resource_access_details (resource_id, location_details)
    SELECT id, location_details
    FROM public.resources
    WHERE location_details IS NOT NULL
    ON CONFLICT (resource_id) DO UPDATE
      SET location_details = EXCLUDED.location_details,
          updated_at = now();

    ALTER TABLE public.resources DROP COLUMN location_details;
  END IF;
END $$;

DROP POLICY IF EXISTS "Resource access details readable by owner, manager, or admin" ON public.resource_access_details;
CREATE POLICY "Resource access details readable by owner, manager, or admin"
ON public.resource_access_details FOR SELECT TO authenticated
USING (
  public.has_role('ADMIN')
  OR public.has_role('MANAGER')
  OR EXISTS (
    SELECT 1 FROM public.resources r
    WHERE r.id = resource_id
      AND (r.owner_id = (select auth.uid()) OR r.manager_id = (select auth.uid()))
  )
);

DROP POLICY IF EXISTS "Resource access details writable by owner, manager, or admin" ON public.resource_access_details;
CREATE POLICY "Resource access details writable by owner, manager, or admin"
ON public.resource_access_details FOR ALL TO authenticated
USING (
  public.has_role('ADMIN')
  OR EXISTS (
    SELECT 1 FROM public.resources r
    WHERE r.id = resource_id
      AND (r.owner_id = (select auth.uid()) OR r.manager_id = (select auth.uid()))
  )
)
WITH CHECK (
  public.has_role('ADMIN')
  OR EXISTS (
    SELECT 1 FROM public.resources r
    WHERE r.id = resource_id
      AND (r.owner_id = (select auth.uid()) OR r.manager_id = (select auth.uid()))
  )
);

-- =====================================================================
-- 2. PROFILES PRIVACY & PUBLIC VIEWS (public_profiles, public_resources)
-- =====================================================================
CREATE OR REPLACE VIEW public.public_profiles AS
SELECT
  id,
  full_name,
  department,
  avatar_url
FROM public.profiles;

REVOKE ALL ON public.public_profiles FROM PUBLIC;
GRANT SELECT ON public.public_profiles TO anon, authenticated;

DROP VIEW IF EXISTS public.public_resources;
CREATE VIEW public.public_resources AS
SELECT
  r.id,
  r.institution_id,
  r.owner_id,
  r.manager_id,
  r.category_id,
  r.title,
  r.description,
  r.resource_type,
  r.location_name,
  r.quantity,
  r.status,
  r.is_published,
  r.is_exclusive,
  r.min_duration_minutes,
  r.max_duration_minutes,
  r.buffer_minutes,
  r.min_notice_hours,
  r.max_advance_days,
  r.operating_hours,
  r.rules,
  r.cancellation_policy,
  r.deposit_amount,
  r.requires_supervision,
  r.max_rolling_hours_30d,
  r.is_demo,
  r.created_at,
  r.updated_at,
  c.name AS category_name,
  c.slug AS category_slug,
  c.icon AS category_icon,
  p.full_name AS owner_name,
  p.department AS owner_department,
  p.avatar_url AS owner_avatar_url
FROM public.resources r
LEFT JOIN public.categories c ON r.category_id = c.id
LEFT JOIN public.profiles p ON r.owner_id = p.id
WHERE r.is_published = true;

REVOKE ALL ON public.public_resources FROM PUBLIC;
GRANT SELECT ON public.public_resources TO anon, authenticated;

-- Revoke direct anon SELECT on base resources table
DROP POLICY IF EXISTS "Published resources viewable by all" ON public.resources;
REVOKE SELECT ON public.resources FROM anon;

DROP POLICY IF EXISTS "Published resources viewable by authenticated users" ON public.resources;
CREATE POLICY "Published resources viewable by authenticated users"
ON public.resources FOR SELECT TO authenticated
USING (
  is_published = true
  OR owner_id = (select auth.uid())
  OR manager_id = (select auth.uid())
  OR public.has_role('ADMIN')
);

-- Restrict profiles SELECT to self, ADMIN, MANAGER, or booking/incident co-participants
DROP POLICY IF EXISTS "Profiles viewable by authenticated users" ON public.profiles;
DROP POLICY IF EXISTS "Profiles viewable by self, managers, admins, or participants" ON public.profiles;
CREATE POLICY "Profiles viewable by self, managers, admins, or participants"
ON public.profiles FOR SELECT TO authenticated
USING (
  id = (select auth.uid())
  OR public.has_role('ADMIN')
  OR public.has_role('MANAGER')
  OR EXISTS (
    SELECT 1 FROM public.bookings b
    JOIN public.resources r ON r.id = b.resource_id
    WHERE (
      (b.requester_id = profiles.id AND (r.owner_id = (select auth.uid()) OR r.manager_id = (select auth.uid())))
      OR (b.requester_id = (select auth.uid()) AND (r.owner_id = profiles.id OR r.manager_id = profiles.id))
    )
  )
  OR EXISTS (
    SELECT 1 FROM public.incidents inc
    JOIN public.resources r ON r.id = inc.resource_id
    WHERE (
      inc.reporter_id = (select auth.uid())
      OR inc.assignee_id = (select auth.uid())
      OR r.owner_id = (select auth.uid())
      OR r.manager_id = (select auth.uid())
    )
    AND (
      inc.reporter_id = profiles.id
      OR inc.assignee_id = profiles.id
      OR r.owner_id = profiles.id
      OR r.manager_id = profiles.id
    )
  )
);

-- Prevent non-admins from flipping is_demo on profiles
CREATE OR REPLACE FUNCTION public.protect_profile_is_demo()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.is_demo IS DISTINCT FROM OLD.is_demo THEN
    IF auth.uid() IS NOT NULL AND NOT public.has_role('ADMIN') THEN
      RAISE EXCEPTION 'Only administrators can modify is_demo flag.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_profile_is_demo ON public.profiles;
CREATE TRIGGER trg_protect_profile_is_demo
BEFORE UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.protect_profile_is_demo();

-- =====================================================================
-- 3. HARDEN HELPER & AUTH FUNCTIONS (search_path & grants)
-- =====================================================================
CREATE OR REPLACE FUNCTION public.has_role(check_role text)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = (select auth.uid()) AND role = check_role
  );
$$;

REVOKE ALL ON FUNCTION public.has_role(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_role(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.is_resource_owner(r_id uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.resources
    WHERE id = r_id AND owner_id = (select auth.uid())
  );
$$;

REVOKE ALL ON FUNCTION public.is_resource_owner(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_resource_owner(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.is_resource_manager(r_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public.has_role('ADMIN') OR public.has_role('MANAGER') THEN
    RETURN true;
  END IF;

  RETURN EXISTS (
    SELECT 1 FROM public.resources
    WHERE id = r_id AND (owner_id = (select auth.uid()) OR manager_id = (select auth.uid()))
  );
END;
$$;

REVOKE ALL ON FUNCTION public.is_resource_manager(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_resource_manager(uuid) TO authenticated;

-- Fix handle_new_user(): never trust raw_user_meta_data->>'is_demo'
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  default_inst_id UUID;
  user_full_name TEXT;
BEGIN
  SELECT id INTO default_inst_id FROM public.institutions LIMIT 1;

  user_full_name := COALESCE(
    NEW.raw_user_meta_data->>'full_name',
    split_part(NEW.email, '@', 1)
  );

  INSERT INTO public.profiles (
    id,
    institution_id,
    email,
    full_name,
    avatar_url,
    is_demo
  ) VALUES (
    NEW.id,
    default_inst_id,
    NEW.email,
    user_full_name,
    NEW.raw_user_meta_data->>'avatar_url',
    false
  )
  ON CONFLICT (id) DO UPDATE SET
    email = EXCLUDED.email,
    full_name = EXCLUDED.full_name;

  INSERT INTO public.user_roles (user_id, role)
  VALUES (NEW.id, 'REQUESTER')
  ON CONFLICT (user_id, role) DO NOTHING;

  RETURN NEW;
END;
$$;

-- =====================================================================
-- 4. BOOKINGS & TRAINING RECORDS RLS HARDENING
-- =====================================================================
REVOKE UPDATE ON public.bookings FROM authenticated, anon;

DROP POLICY IF EXISTS "Requesters and managers can update bookings" ON public.bookings;
DROP POLICY IF EXISTS "Requesters can insert bookings" ON public.bookings;
DROP POLICY IF EXISTS "Requesters can insert pending bookings" ON public.bookings;

CREATE POLICY "Requesters can insert pending bookings"
ON public.bookings FOR INSERT TO authenticated
WITH CHECK (
  requester_id = (select auth.uid())
  AND status = 'PENDING_APPROVAL'
  AND COALESCE(is_demo, false) = false
);

-- Training records: prevent self-verification on INSERT
DROP POLICY IF EXISTS "Users can insert own training records" ON public.training_records;
CREATE POLICY "Users can insert own training records"
ON public.training_records FOR INSERT TO authenticated
WITH CHECK (
  user_id = (select auth.uid())
  AND verification_status = 'PENDING'
  AND reviewer_id IS NULL
  AND expires_at IS NULL
  AND COALESCE(is_demo, false) = false
);

-- =====================================================================
-- 5. NOTIFICATIONS & INCIDENT UPDATES HARDENING
-- =====================================================================
DROP POLICY IF EXISTS "Authenticated users can insert notifications" ON public.notifications;
REVOKE INSERT ON public.notifications FROM authenticated, anon;

-- Incident updates: require caller is reporter, assignee, resource manager, or admin
DROP POLICY IF EXISTS "Participants can add incident updates" ON public.incident_updates;
CREATE POLICY "Participants can add incident updates"
ON public.incident_updates FOR INSERT TO authenticated
WITH CHECK (
  author_id = (select auth.uid())
  AND EXISTS (
    SELECT 1 FROM public.incidents inc
    WHERE inc.id = incident_id AND (
      inc.reporter_id = (select auth.uid())
      OR inc.assignee_id = (select auth.uid())
      OR public.is_resource_manager(inc.resource_id)
      OR public.has_role('ADMIN')
    )
  )
);

-- Server-side trigger for incident status change notifications
CREATE OR REPLACE FUNCTION public.notify_on_incident_status_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_resource_title text;
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    SELECT title INTO v_resource_title FROM public.resources WHERE id = NEW.resource_id;
    INSERT INTO public.notifications (
      recipient_id,
      title,
      message,
      type,
      entity_type,
      entity_id
    ) VALUES (
      NEW.reporter_id,
      'Incident ' || NEW.status,
      'Your incident for ' || COALESCE(v_resource_title, 'campus resource') || ' has been updated to ' || NEW.status || '.',
      'INCIDENT_UPDATED',
      'incident',
      NEW.id
    );
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_notify_incident_status ON public.incidents;
CREATE TRIGGER trg_notify_incident_status
AFTER UPDATE ON public.incidents
FOR EACH ROW EXECUTE FUNCTION public.notify_on_incident_status_change();

-- =====================================================================
-- 6. AUTHORITATIVE SECURITY DEFINER RPCs
-- =====================================================================

-- 6a. check_eligibility(p_user_id, p_resource_id, p_requested_hours)
DROP FUNCTION IF EXISTS public.check_eligibility(uuid, uuid);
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

  SELECT COALESCE(SUM(duration_hours), 0) INTO total_hours
  FROM public.usage_records
  WHERE user_id = p_user_id
    AND recorded_at >= (now() - interval '30 days')
    AND COALESCE(is_cancelled, false) = false;

  IF r_rec.max_rolling_hours_30d IS NOT NULL THEN
    IF (COALESCE(p_requested_hours, 0) > 0 AND (total_hours + p_requested_hours) > r_rec.max_rolling_hours_30d)
       OR (COALESCE(p_requested_hours, 0) <= 0 AND total_hours >= r_rec.max_rolling_hours_30d) THEN
      is_eligible := false;
      all_missing := all_missing || jsonb_build_object(
        'type', 'USAGE_CAP',
        'title', '30-Day Rolling Usage Limit Reached (' || total_hours || '/' || r_rec.max_rolling_hours_30d || ' hrs)'
      );
      all_next_steps := all_next_steps || 'Wait for previous bookings to roll off the 30-day window or request an administrative waiver';
    END IF;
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

-- 6b. create_booking(...) RPC with full server-side validation & notification
CREATE OR REPLACE FUNCTION public.create_booking(
  p_resource_id uuid,
  p_start_time timestamptz,
  p_end_time timestamptz,
  p_purpose text,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller uuid := auth.uid();
  r_rec RECORD;
  v_profile RECORD;
  v_duration_minutes numeric;
  v_requested_hours numeric;
  v_eligibility jsonb;
  v_tz text := 'Asia/Kolkata';
  v_local_start timestamp;
  v_local_end timestamp;
  v_dow int;
  v_op_start time;
  v_op_end time;
  v_booking public.bookings%ROWTYPE;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT * INTO r_rec FROM public.resources WHERE id = p_resource_id;
  IF r_rec IS NULL OR NOT r_rec.is_published THEN
    RAISE EXCEPTION 'Resource not found or not published';
  END IF;

  IF r_rec.status != 'AVAILABLE' THEN
    RAISE EXCEPTION 'Resource is currently % and cannot be booked', r_rec.status;
  END IF;

  IF length(trim(COALESCE(p_purpose, ''))) < 3 THEN
    RAISE EXCEPTION 'Please specify a valid booking purpose';
  END IF;

  IF p_start_time IS NULL OR p_end_time IS NULL OR p_end_time <= p_start_time THEN
    RAISE EXCEPTION 'Booking end time must be strictly after start time';
  END IF;

  IF p_start_time < (now() + make_interval(hours => COALESCE(r_rec.min_notice_hours, 0))) THEN
    RAISE EXCEPTION 'Resource requires at least % hours advance notice', r_rec.min_notice_hours;
  END IF;

  IF p_start_time > (now() + make_interval(days => COALESCE(r_rec.max_advance_days, 14))) THEN
    RAISE EXCEPTION 'Cannot book more than % days in advance', r_rec.max_advance_days;
  END IF;

  v_duration_minutes := EXTRACT(EPOCH FROM (p_end_time - p_start_time)) / 60.0;
  IF v_duration_minutes < r_rec.min_duration_minutes THEN
    RAISE EXCEPTION 'Minimum booking duration is % minutes', r_rec.min_duration_minutes;
  END IF;

  IF v_duration_minutes > r_rec.max_duration_minutes THEN
    RAISE EXCEPTION 'Maximum booking duration is % minutes', r_rec.max_duration_minutes;
  END IF;

  -- Operating hours check in campus timezone
  IF r_rec.operating_hours IS NOT NULL AND jsonb_typeof(r_rec.operating_hours) = 'object' THEN
    v_local_start := p_start_time AT TIME ZONE v_tz;
    v_local_end := p_end_time AT TIME ZONE v_tz;
    v_dow := EXTRACT(DOW FROM v_local_start)::int;

    IF r_rec.operating_hours ? 'days' AND jsonb_typeof(r_rec.operating_hours->'days') = 'array' THEN
      IF NOT ((r_rec.operating_hours->'days') @> to_jsonb(v_dow)) THEN
        RAISE EXCEPTION 'Resource is not available on this day of the week';
      END IF;
    END IF;

    IF (r_rec.operating_hours ? 'start') AND (r_rec.operating_hours ? 'end') THEN
      v_op_start := (r_rec.operating_hours->>'start')::time;
      v_op_end := (r_rec.operating_hours->>'end')::time;

      IF v_local_start::date != v_local_end::date
         OR v_local_start::time < v_op_start
         OR v_local_end::time > v_op_end THEN
        RAISE EXCEPTION 'Requested times fall outside operating hours (% to %)', v_op_start, v_op_end;
      END IF;
    END IF;
  END IF;

  -- Blackout / maintenance check
  IF EXISTS (
    SELECT 1 FROM public.resource_blackout_periods bp
    WHERE bp.resource_id = p_resource_id
      AND tstzrange(bp.start_time, bp.end_time, '[)') && tstzrange(p_start_time, p_end_time, '[)')
  ) THEN
    RAISE EXCEPTION 'Requested slot overlaps a scheduled maintenance or blackout period';
  END IF;

  -- Eligibility + 30-day rolling usage cap check (existing + requested <= max)
  v_requested_hours := ROUND((v_duration_minutes / 60.0)::numeric, 2);
  v_eligibility := public.check_eligibility(v_caller, p_resource_id, v_requested_hours);
  IF COALESCE((v_eligibility->>'eligible')::boolean, false) = false THEN
    RAISE EXCEPTION 'Requester is not eligible for this booking: %', COALESCE(v_eligibility->>'missing', '[]');
  END IF;

  INSERT INTO public.bookings (
    resource_id,
    requester_id,
    start_time,
    end_time,
    buffer_minutes,
    purpose,
    notes,
    status,
    is_demo
  ) VALUES (
    p_resource_id,
    v_caller,
    p_start_time,
    p_end_time,
    COALESCE(r_rec.buffer_minutes, 15),
    trim(p_purpose),
    p_notes,
    'PENDING_APPROVAL',
    false
  )
  RETURNING * INTO v_booking;

  SELECT * INTO v_profile FROM public.profiles WHERE id = v_caller;

  -- Server-side notifications (owner and assigned manager if distinct)
  INSERT INTO public.notifications (
    recipient_id,
    title,
    message,
    type,
    entity_type,
    entity_id
  ) VALUES (
    r_rec.owner_id,
    'New Booking Request',
    COALESCE(v_profile.full_name, 'A user') || ' requested to book ' || r_rec.title || '.',
    'BOOKING_REQUESTED',
    'booking',
    v_booking.id
  );

  IF r_rec.manager_id IS NOT NULL AND r_rec.manager_id != r_rec.owner_id THEN
    INSERT INTO public.notifications (
      recipient_id,
      title,
      message,
      type,
      entity_type,
      entity_id
    ) VALUES (
      r_rec.manager_id,
      'New Booking Request',
      COALESCE(v_profile.full_name, 'A user') || ' requested to book ' || r_rec.title || '.',
      'BOOKING_REQUESTED',
      'booking',
      v_booking.id
    );
  END IF;

  INSERT INTO public.audit_logs (
    actor_id,
    action,
    entity_type,
    entity_id,
    explanation,
    after_state
  ) VALUES (
    v_caller,
    'CREATE_BOOKING',
    'booking',
    v_booking.id,
    'Booking request submitted via server validation',
    jsonb_build_object('status', v_booking.status, 'resource_id', v_booking.resource_id)
  );

  RETURN to_jsonb(v_booking);
END;
$$;

REVOKE ALL ON FUNCTION public.create_booking(uuid, timestamptz, timestamptz, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_booking(uuid, timestamptz, timestamptz, text, text) TO authenticated;

-- 6c. submit_training_record(...) & review_training_record(...)
CREATE OR REPLACE FUNCTION public.submit_training_record(
  p_course_name text,
  p_course_code text,
  p_certificate_url text,
  p_notes text DEFAULT NULL,
  p_resource_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller uuid := auth.uid();
  v_profile RECORD;
  v_resource RECORD;
  v_record public.training_records%ROWTYPE;
  v_mgr RECORD;
  v_notified uuid[] := ARRAY[]::uuid[];
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF length(trim(COALESCE(p_course_name, ''))) = 0 OR length(trim(COALESCE(p_course_code, ''))) = 0 THEN
    RAISE EXCEPTION 'Course name and course code are required';
  END IF;

  INSERT INTO public.training_records (
    user_id,
    course_name,
    course_code,
    certificate_url,
    verification_status,
    reviewer_notes,
    reviewer_id,
    expires_at,
    is_demo
  ) VALUES (
    v_caller,
    trim(p_course_name),
    upper(trim(p_course_code)),
    NULLIF(trim(COALESCE(p_certificate_url, '')), ''),
    'PENDING',
    p_notes,
    NULL,
    NULL,
    false
  )
  RETURNING * INTO v_record;

  SELECT * INTO v_profile FROM public.profiles WHERE id = v_caller;

  IF p_resource_id IS NOT NULL THEN
    SELECT * INTO v_resource FROM public.resources WHERE id = p_resource_id;
    IF v_resource.owner_id IS NOT NULL THEN
      INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
      VALUES (
        v_resource.owner_id,
        'New Training Verification Request',
        COALESCE(v_profile.full_name, 'Requester') || ' submitted training evidence for ' || v_record.course_name,
        'VERIFICATION_REQUESTED',
        'verification',
        v_record.id
      );
      v_notified := array_append(v_notified, v_resource.owner_id);
    END IF;
    IF v_resource.manager_id IS NOT NULL AND NOT (v_resource.manager_id = ANY(v_notified)) THEN
      INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
      VALUES (
        v_resource.manager_id,
        'New Training Verification Request',
        COALESCE(v_profile.full_name, 'Requester') || ' submitted training evidence for ' || v_record.course_name,
        'VERIFICATION_REQUESTED',
        'verification',
        v_record.id
      );
      v_notified := array_append(v_notified, v_resource.manager_id);
    END IF;
  END IF;

  -- Also notify active facility managers so verification queue alerts arrive
  FOR v_mgr IN SELECT DISTINCT user_id FROM public.user_roles WHERE role = 'MANAGER' LOOP
    IF NOT (v_mgr.user_id = ANY(v_notified)) THEN
      INSERT INTO public.notifications (recipient_id, title, message, type, entity_type, entity_id)
      VALUES (
        v_mgr.user_id,
        'New Training Verification Request',
        COALESCE(v_profile.full_name, 'Requester') || ' submitted training evidence for ' || v_record.course_name,
        'VERIFICATION_REQUESTED',
        'verification',
        v_record.id
      );
      v_notified := array_append(v_notified, v_mgr.user_id);
    END IF;
  END LOOP;

  RETURN to_jsonb(v_record);
END;
$$;

REVOKE ALL ON FUNCTION public.submit_training_record(text, text, text, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_training_record(text, text, text, text, uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.review_training_record(
  p_record_id uuid,
  p_decision text,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller uuid := auth.uid();
  v_profile RECORD;
  v_record public.training_records%ROWTYPE;
BEGIN
  IF v_caller IS NULL OR NOT (public.has_role('MANAGER') OR public.has_role('ADMIN')) THEN
    RAISE EXCEPTION 'Unauthorized: only managers or admins can review training qualifications';
  END IF;

  IF p_decision NOT IN ('VERIFIED', 'REJECTED') THEN
    RAISE EXCEPTION 'Invalid decision: must be VERIFIED or REJECTED';
  END IF;

  UPDATE public.training_records
  SET
    verification_status = p_decision,
    reviewer_notes = p_notes,
    reviewer_id = v_caller,
    expires_at = CASE WHEN p_decision = 'VERIFIED' THEN now() + interval '365 days' ELSE NULL END,
    updated_at = now()
  WHERE id = p_record_id
  RETURNING * INTO v_record;

  IF v_record IS NULL THEN
    RAISE EXCEPTION 'Training record not found';
  END IF;

  INSERT INTO public.eligibility_reviews (
    user_id,
    reviewer_id,
    training_record_id,
    decision,
    notes
  ) VALUES (
    v_record.user_id,
    v_caller,
    v_record.id,
    CASE WHEN p_decision = 'VERIFIED' THEN 'APPROVED' ELSE 'REJECTED' END,
    p_notes
  );

  INSERT INTO public.notifications (
    recipient_id,
    title,
    message,
    type,
    entity_type,
    entity_id
  ) VALUES (
    v_record.user_id,
    'Training Qualification ' || CASE WHEN p_decision = 'VERIFIED' THEN 'Approved' ELSE 'Rejected' END,
    'Your training certificate for ' || v_record.course_name || ' (' || v_record.course_code || ') was ' || lower(p_decision) || ' by lab management.',
    'VERIFICATION_RESULT',
    'verification',
    v_record.id
  );

  SELECT * INTO v_profile FROM public.profiles WHERE id = v_caller;

  INSERT INTO public.audit_logs (
    actor_id,
    action,
    entity_type,
    entity_id,
    explanation
  ) VALUES (
    v_caller,
    'VERIFY_TRAINING',
    'training_record',
    v_record.id,
    'Manager ' || COALESCE(v_profile.full_name, 'Staff') || ' set ' || v_record.course_code || ' status to ' || p_decision
  );

  RETURN to_jsonb(v_record);
END;
$$;

REVOKE ALL ON FUNCTION public.review_training_record(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_training_record(uuid, text, text) TO authenticated;

-- 6d. get_access_instructions(p_booking_id)
CREATE OR REPLACE FUNCTION public.get_access_instructions(p_booking_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_caller uuid := auth.uid();
  v_booking RECORD;
  v_resource RECORD;
  v_details text;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT * INTO v_booking FROM public.bookings WHERE id = p_booking_id;
  IF v_booking IS NULL THEN
    RAISE EXCEPTION 'Booking not found';
  END IF;

  SELECT * INTO v_resource FROM public.resources WHERE id = v_booking.resource_id;

  IF NOT (
    (v_caller = v_booking.requester_id AND v_booking.status = 'CHECKED_IN')
    OR v_caller = v_resource.owner_id
    OR v_caller = v_resource.manager_id
    OR public.has_role('MANAGER')
    OR public.has_role('ADMIN')
  ) THEN
    RAISE EXCEPTION 'Access instructions are only available after check-in or to resource staff';
  END IF;

  SELECT location_details INTO v_details
  FROM public.resource_access_details
  WHERE resource_id = v_booking.resource_id;

  RETURN v_details;
END;
$$;

REVOKE ALL ON FUNCTION public.get_access_instructions(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_access_instructions(uuid) TO authenticated;

-- 6e. approve_booking(...) with search_path & requested duration check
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

-- 6f. transition_booking(...) with exhaustive CASE authorization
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
BEGIN
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT * INTO b_rec FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF b_rec IS NULL THEN
    RAISE EXCEPTION 'Booking not found';
  END IF;

  SELECT * INTO r_rec FROM public.resources WHERE id = b_rec.resource_id;

  -- State machine validation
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

  -- Exhaustive fail-closed authorization check for EVERY target status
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

-- 6g. promote_waitlist(...) restricted to owner, manager, admin, or service_role
CREATE OR REPLACE FUNCTION public.promote_waitlist(p_resource_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  w_rec RECORD;
  r_rec RECORD;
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

  eligibility_res := public.check_eligibility(w_rec.requester_id, p_resource_id, 0);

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
-- 7. STORAGE BUCKET POLICIES (Path-scoped)
-- =====================================================================
DROP POLICY IF EXISTS "Resource images are public" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated users can upload resource images" ON storage.objects;
DROP POLICY IF EXISTS "Users can update/delete their own resource images" ON storage.objects;
DROP POLICY IF EXISTS "Users can read condition photos for bookings they participate in" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated users can upload condition photos" ON storage.objects;
DROP POLICY IF EXISTS "Users can read own verification docs; managers can read all" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated users can upload verification docs" ON storage.objects;

-- 1. resource-images: {resource_id}/{filename}
CREATE POLICY "Resource images are public"
ON storage.objects FOR SELECT TO authenticated, anon
USING (bucket_id = 'resource-images');

CREATE POLICY "Resource staff can upload resource images"
ON storage.objects FOR INSERT TO authenticated
WITH CHECK (
  bucket_id = 'resource-images'
  AND (
    public.has_role('ADMIN')
    OR EXISTS (
      SELECT 1 FROM public.resources r
      WHERE r.id::text = (storage.foldername(name))[1]
        AND (
          r.owner_id = (select auth.uid())
          OR r.manager_id = (select auth.uid())
          OR public.has_role('MANAGER')
        )
    )
  )
);

CREATE POLICY "Resource staff can update resource images"
ON storage.objects FOR UPDATE TO authenticated
USING (
  bucket_id = 'resource-images'
  AND (
    public.has_role('ADMIN')
    OR EXISTS (
      SELECT 1 FROM public.resources r
      WHERE r.id::text = (storage.foldername(name))[1]
        AND (
          r.owner_id = (select auth.uid())
          OR r.manager_id = (select auth.uid())
          OR public.has_role('MANAGER')
        )
    )
  )
);

CREATE POLICY "Resource staff can delete resource images"
ON storage.objects FOR DELETE TO authenticated
USING (
  bucket_id = 'resource-images'
  AND (
    public.has_role('ADMIN')
    OR EXISTS (
      SELECT 1 FROM public.resources r
      WHERE r.id::text = (storage.foldername(name))[1]
        AND (
          r.owner_id = (select auth.uid())
          OR r.manager_id = (select auth.uid())
          OR public.has_role('MANAGER')
        )
    )
  )
);

-- 2. condition-photos: {booking_id}/{filename}
CREATE POLICY "Booking participants and managers can read condition photos"
ON storage.objects FOR SELECT TO authenticated
USING (
  bucket_id = 'condition-photos'
  AND (
    public.has_role('ADMIN')
    OR public.has_role('MANAGER')
    OR EXISTS (
      SELECT 1 FROM public.bookings b
      JOIN public.resources r ON r.id = b.resource_id
      WHERE b.id::text = (storage.foldername(name))[1]
        AND (
          b.requester_id = (select auth.uid())
          OR r.owner_id = (select auth.uid())
          OR r.manager_id = (select auth.uid())
        )
    )
  )
);

CREATE POLICY "Booking participants and managers can upload condition photos"
ON storage.objects FOR INSERT TO authenticated
WITH CHECK (
  bucket_id = 'condition-photos'
  AND (
    public.has_role('ADMIN')
    OR public.has_role('MANAGER')
    OR EXISTS (
      SELECT 1 FROM public.bookings b
      JOIN public.resources r ON r.id = b.resource_id
      WHERE b.id::text = (storage.foldername(name))[1]
        AND (
          b.requester_id = (select auth.uid())
          OR r.owner_id = (select auth.uid())
          OR r.manager_id = (select auth.uid())
        )
    )
  )
);

-- 3. verification-docs: {user_id}/{filename}
CREATE POLICY "Owners and managers can read verification docs"
ON storage.objects FOR SELECT TO authenticated
USING (
  bucket_id = 'verification-docs'
  AND (
    (storage.foldername(name))[1] = (select auth.uid())::text
    OR public.has_role('MANAGER')
    OR public.has_role('ADMIN')
  )
);

CREATE POLICY "Users can upload verification docs into own folder"
ON storage.objects FOR INSERT TO authenticated
WITH CHECK (
  bucket_id = 'verification-docs'
  AND (storage.foldername(name))[1] = (select auth.uid())::text
);
