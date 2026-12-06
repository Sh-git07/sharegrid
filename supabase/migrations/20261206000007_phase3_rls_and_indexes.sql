-- Phase 3: RLS InitPlan Optimization, SQL STABLE Helpers, and Foreign-Key Indexes

-- =====================================================================
-- 1. Convert helper functions to LANGUAGE sql STABLE with (select auth.uid())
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
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT
    public.has_role('ADMIN')
    OR public.has_role('MANAGER')
    OR EXISTS (
      SELECT 1 FROM public.resources
      WHERE id = r_id
        AND (owner_id = (select auth.uid()) OR manager_id = (select auth.uid()))
    );
$$;

REVOKE ALL ON FUNCTION public.is_resource_manager(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_resource_manager(uuid) TO authenticated;

-- =====================================================================
-- 2. Wrap auth.uid() as (select auth.uid()) across existing RLS policies
-- =====================================================================

-- PROFILES
DROP POLICY IF EXISTS "Users can update own profile" ON public.profiles;
CREATE POLICY "Users can update own profile"
ON public.profiles FOR UPDATE TO authenticated
USING (id = (select auth.uid()))
WITH CHECK (id = (select auth.uid()));

-- USER ROLES
DROP POLICY IF EXISTS "Users can view own roles" ON public.user_roles;
CREATE POLICY "Users can view own roles"
ON public.user_roles FOR SELECT TO authenticated
USING (user_id = (select auth.uid()) OR public.has_role('ADMIN') OR public.has_role('MANAGER'));

-- RESOURCES
DROP POLICY IF EXISTS "Owners can insert resources" ON public.resources;
CREATE POLICY "Owners can insert resources"
ON public.resources FOR INSERT TO authenticated
WITH CHECK (
  owner_id = (select auth.uid())
  AND (public.has_role('RESOURCE_OWNER') OR public.has_role('ADMIN'))
);

DROP POLICY IF EXISTS "Owners and Managers can update their resources" ON public.resources;
CREATE POLICY "Owners and Managers can update their resources"
ON public.resources FOR UPDATE TO authenticated
USING (owner_id = (select auth.uid()) OR manager_id = (select auth.uid()) OR public.has_role('ADMIN'))
WITH CHECK (owner_id = (select auth.uid()) OR manager_id = (select auth.uid()) OR public.has_role('ADMIN'));

DROP POLICY IF EXISTS "Owners and Admins can delete their resources" ON public.resources;
CREATE POLICY "Owners and Admins can delete their resources"
ON public.resources FOR DELETE TO authenticated
USING (owner_id = (select auth.uid()) OR public.has_role('ADMIN'));

-- RESOURCE IMAGES
DROP POLICY IF EXISTS "Resource images manageable by resource owner/manager" ON public.resource_images;
CREATE POLICY "Resource images manageable by resource owner/manager"
ON public.resource_images FOR ALL TO authenticated
USING (
  EXISTS (
    SELECT 1 FROM public.resources r
    WHERE r.id = resource_id
      AND (r.owner_id = (select auth.uid()) OR r.manager_id = (select auth.uid()) OR public.has_role('ADMIN'))
  )
)
WITH CHECK (
  EXISTS (
    SELECT 1 FROM public.resources r
    WHERE r.id = resource_id
      AND (r.owner_id = (select auth.uid()) OR r.manager_id = (select auth.uid()) OR public.has_role('ADMIN'))
  )
);

-- TRAINING RECORDS
DROP POLICY IF EXISTS "Users can view own training records" ON public.training_records;
CREATE POLICY "Users can view own training records"
ON public.training_records FOR SELECT TO authenticated
USING (user_id = (select auth.uid()) OR public.has_role('MANAGER') OR public.has_role('ADMIN'));

-- ELIGIBILITY REVIEWS
DROP POLICY IF EXISTS "Eligibility reviews viewable by user and managers" ON public.eligibility_reviews;
CREATE POLICY "Eligibility reviews viewable by user and managers"
ON public.eligibility_reviews FOR SELECT TO authenticated
USING (user_id = (select auth.uid()) OR public.has_role('MANAGER') OR public.has_role('ADMIN'));

-- BOOKINGS
DROP POLICY IF EXISTS "Users view own bookings or managed resource bookings" ON public.bookings;
CREATE POLICY "Users view own bookings or managed resource bookings"
ON public.bookings FOR SELECT TO authenticated
USING (
  requester_id = (select auth.uid())
  OR public.is_resource_manager(resource_id)
  OR public.has_role('ADMIN')
);

-- BOOKING DECISIONS
DROP POLICY IF EXISTS "Booking decisions viewable by booking requester and managers" ON public.booking_decisions;
CREATE POLICY "Booking decisions viewable by booking requester and managers"
ON public.booking_decisions FOR SELECT TO authenticated
USING (
  reviewer_id = (select auth.uid())
  OR public.has_role('ADMIN')
  OR EXISTS (
    SELECT 1 FROM public.bookings b
    WHERE b.id = booking_id
      AND (b.requester_id = (select auth.uid()) OR public.is_resource_manager(b.resource_id))
  )
);

-- WAITLIST ENTRIES
DROP POLICY IF EXISTS "Users see own waitlist entries or resource manager sees all" ON public.waitlist_entries;
CREATE POLICY "Users see own waitlist entries or resource manager sees all"
ON public.waitlist_entries FOR SELECT TO authenticated
USING (
  requester_id = (select auth.uid())
  OR public.is_resource_manager(resource_id)
  OR public.has_role('ADMIN')
);

DROP POLICY IF EXISTS "Requesters can insert waitlist entries" ON public.waitlist_entries;
CREATE POLICY "Requesters can insert waitlist entries"
ON public.waitlist_entries FOR INSERT TO authenticated
WITH CHECK (requester_id = (select auth.uid()));

-- CONDITION REPORTS
DROP POLICY IF EXISTS "Condition reports viewable by booking requester and managers" ON public.condition_reports;
CREATE POLICY "Condition reports viewable by booking requester and managers"
ON public.condition_reports FOR SELECT TO authenticated
USING (
  reporter_id = (select auth.uid())
  OR public.has_role('ADMIN')
  OR EXISTS (
    SELECT 1 FROM public.bookings b
    WHERE b.id = booking_id
      AND (b.requester_id = (select auth.uid()) OR public.is_resource_manager(b.resource_id))
  )
);

DROP POLICY IF EXISTS "Booking participants can create condition reports" ON public.condition_reports;
CREATE POLICY "Booking participants can create condition reports"
ON public.condition_reports FOR INSERT TO authenticated
WITH CHECK (
  reporter_id = (select auth.uid())
  AND COALESCE(is_demo, false) = false
  AND EXISTS (
    SELECT 1 FROM public.bookings b
    WHERE b.id = booking_id
      AND (b.requester_id = (select auth.uid()) OR public.is_resource_manager(b.resource_id))
  )
);

-- CONDITION REPORT IMAGES
DROP POLICY IF EXISTS "Condition report images viewable by booking participants" ON public.condition_report_images;
CREATE POLICY "Condition report images viewable by booking participants"
ON public.condition_report_images FOR SELECT TO authenticated
USING (
  EXISTS (
    SELECT 1 FROM public.condition_reports cr
    JOIN public.bookings b ON cr.booking_id = b.id
    WHERE cr.id = report_id
      AND (b.requester_id = (select auth.uid()) OR public.is_resource_manager(b.resource_id) OR public.has_role('ADMIN'))
  )
);

DROP POLICY IF EXISTS "Condition report images insertable by reporter" ON public.condition_report_images;
CREATE POLICY "Condition report images insertable by reporter"
ON public.condition_report_images FOR INSERT TO authenticated
WITH CHECK (
  EXISTS (
    SELECT 1 FROM public.condition_reports cr
    WHERE cr.id = report_id
      AND (cr.reporter_id = (select auth.uid()) OR public.has_role('ADMIN'))
  )
);

-- INCIDENTS
DROP POLICY IF EXISTS "Incidents viewable by reporter, assignee, resource manager, admin" ON public.incidents;
CREATE POLICY "Incidents viewable by reporter, assignee, resource manager, admin"
ON public.incidents FOR SELECT TO authenticated
USING (
  reporter_id = (select auth.uid())
  OR assignee_id = (select auth.uid())
  OR public.is_resource_manager(resource_id)
  OR public.has_role('ADMIN')
);

DROP POLICY IF EXISTS "Users can report incidents" ON public.incidents;
CREATE POLICY "Users can report incidents"
ON public.incidents FOR INSERT TO authenticated
WITH CHECK (reporter_id = (select auth.uid()) AND COALESCE(is_demo, false) = false);

DROP POLICY IF EXISTS "Managers and Admins can update incidents" ON public.incidents;
CREATE POLICY "Managers and Admins can update incidents"
ON public.incidents FOR UPDATE TO authenticated
USING (public.is_resource_manager(resource_id) OR public.has_role('ADMIN') OR assignee_id = (select auth.uid()))
WITH CHECK (public.is_resource_manager(resource_id) OR public.has_role('ADMIN') OR assignee_id = (select auth.uid()));

-- INCIDENT UPDATES
DROP POLICY IF EXISTS "Incident updates viewable by incident participants" ON public.incident_updates;
CREATE POLICY "Incident updates viewable by incident participants"
ON public.incident_updates FOR SELECT TO authenticated
USING (
  EXISTS (
    SELECT 1 FROM public.incidents inc
    WHERE inc.id = incident_id
      AND (
        inc.reporter_id = (select auth.uid())
        OR inc.assignee_id = (select auth.uid())
        OR public.is_resource_manager(inc.resource_id)
        OR public.has_role('ADMIN')
      )
  )
);

-- NOTIFICATIONS
DROP POLICY IF EXISTS "Users view own notifications" ON public.notifications;
CREATE POLICY "Users view own notifications"
ON public.notifications FOR SELECT TO authenticated
USING (recipient_id = (select auth.uid()));

DROP POLICY IF EXISTS "Users update own notifications" ON public.notifications;
CREATE POLICY "Users update own notifications"
ON public.notifications FOR UPDATE TO authenticated
USING (recipient_id = (select auth.uid()))
WITH CHECK (recipient_id = (select auth.uid()));

DROP POLICY IF EXISTS "Users delete own notifications" ON public.notifications;
CREATE POLICY "Users delete own notifications"
ON public.notifications FOR DELETE TO authenticated
USING (recipient_id = (select auth.uid()));

-- AUDIT LOGS
DROP POLICY IF EXISTS "Audit logs readable by ADMIN or RESOURCE_MANAGER" ON public.audit_logs;
CREATE POLICY "Audit logs readable by ADMIN or RESOURCE_MANAGER"
ON public.audit_logs FOR SELECT TO authenticated
USING (
  public.has_role('ADMIN')
  OR EXISTS (
    SELECT 1 FROM public.resources r
    WHERE r.id = entity_id
      AND (r.owner_id = (select auth.uid()) OR r.manager_id = (select auth.uid()))
  )
  OR EXISTS (
    SELECT 1 FROM public.bookings b
    JOIN public.resources r ON b.resource_id = r.id
    WHERE b.id = entity_id
      AND (b.requester_id = (select auth.uid()) OR r.owner_id = (select auth.uid()) OR r.manager_id = (select auth.uid()))
  )
);

-- USAGE RECORDS
DROP POLICY IF EXISTS "Users view own usage records; managers view all" ON public.usage_records;
CREATE POLICY "Users view own usage records; managers view all"
ON public.usage_records FOR SELECT TO authenticated
USING (user_id = (select auth.uid()) OR public.has_role('MANAGER') OR public.has_role('ADMIN'));

-- =====================================================================
-- 3. Indexes on foreign keys used in RLS policies and filters
-- =====================================================================
CREATE INDEX IF NOT EXISTS idx_user_roles_user_id ON public.user_roles(user_id);
CREATE INDEX IF NOT EXISTS idx_resources_manager_id ON public.resources(manager_id);
CREATE INDEX IF NOT EXISTS idx_bookings_requester ON public.bookings(requester_id);
CREATE INDEX IF NOT EXISTS idx_bookings_resource ON public.bookings(resource_id);
CREATE INDEX IF NOT EXISTS idx_incidents_reporter_id ON public.incidents(reporter_id);
CREATE INDEX IF NOT EXISTS idx_incidents_assignee_id ON public.incidents(assignee_id);
CREATE INDEX IF NOT EXISTS idx_incidents_resource_id ON public.incidents(resource_id);
CREATE INDEX IF NOT EXISTS idx_incidents_booking_id ON public.incidents(booking_id);
CREATE INDEX IF NOT EXISTS idx_incident_updates_incident_id ON public.incident_updates(incident_id);
CREATE INDEX IF NOT EXISTS idx_incident_updates_author_id ON public.incident_updates(author_id);
CREATE INDEX IF NOT EXISTS idx_condition_reports_booking_id ON public.condition_reports(booking_id);
CREATE INDEX IF NOT EXISTS idx_condition_reports_reporter_id ON public.condition_reports(reporter_id);
CREATE INDEX IF NOT EXISTS idx_condition_report_images_report_id ON public.condition_report_images(report_id);
CREATE INDEX IF NOT EXISTS idx_usage_records_booking_id ON public.usage_records(booking_id);
CREATE INDEX IF NOT EXISTS idx_usage_records_resource_id ON public.usage_records(resource_id);
CREATE INDEX IF NOT EXISTS idx_booking_decisions_booking_id ON public.booking_decisions(booking_id);
CREATE INDEX IF NOT EXISTS idx_waitlist_entries_booking_id ON public.waitlist_entries(booking_id);
CREATE INDEX IF NOT EXISTS idx_waitlist_entries_requester_id ON public.waitlist_entries(requester_id);
CREATE INDEX IF NOT EXISTS idx_training_records_user_id ON public.training_records(user_id);
CREATE INDEX IF NOT EXISTS idx_eligibility_reviews_user_id ON public.eligibility_reviews(user_id);
CREATE INDEX IF NOT EXISTS idx_resource_images_resource_id ON public.resource_images(resource_id);
CREATE INDEX IF NOT EXISTS idx_resource_requirements_resource_id ON public.resource_requirements(resource_id);
CREATE INDEX IF NOT EXISTS idx_resource_blackout_periods_resource_id ON public.resource_blackout_periods(resource_id);
