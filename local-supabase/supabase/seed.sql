

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE SCHEMA IF NOT EXISTS "public";


ALTER SCHEMA "public" OWNER TO "pg_database_owner";


COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE TYPE "public"."app_role" AS ENUM (
    'admin',
    'moderator',
    'user',
    'teacher',
    'student',
    'super_admin',
    'accountant',
    'rider'
);


ALTER TYPE "public"."app_role" OWNER TO "postgres";


CREATE TYPE "public"."dispute_status" AS ENUM (
    'open',
    'under_review',
    'resolved',
    'rejected'
);


ALTER TYPE "public"."dispute_status" OWNER TO "postgres";


CREATE TYPE "public"."job_status" AS ENUM (
    'requested',
    'pickup_scheduled',
    'picked_up',
    'in_repair',
    'repair_completed',
    'ready_for_return',
    'returned',
    'completed',
    'cancelled',
    'quote_requested',
    'quote_pending_review',
    'quote_accepted',
    'quote_rejected',
    'quote_negotiating',
    'quote_expired',
    'cost_adjustment_pending',
    'diagnostics_requested',
    'diagnostics_completed'
);


ALTER TYPE "public"."job_status" OWNER TO "postgres";


CREATE TYPE "public"."payment_status" AS ENUM (
    'pending',
    'processing',
    'completed',
    'failed',
    'refunded'
);


ALTER TYPE "public"."payment_status" OWNER TO "postgres";


CREATE TYPE "public"."payment_type" AS ENUM (
    'repair_service',
    'app_commission'
);


ALTER TYPE "public"."payment_type" OWNER TO "postgres";


CREATE TYPE "public"."ticket_priority" AS ENUM (
    'low',
    'medium',
    'high',
    'urgent'
);


ALTER TYPE "public"."ticket_priority" OWNER TO "postgres";


CREATE TYPE "public"."ticket_status" AS ENUM (
    'open',
    'in_progress',
    'resolved',
    'closed'
);


ALTER TYPE "public"."ticket_status" OWNER TO "postgres";


CREATE TYPE "public"."warranty_type" AS ENUM (
    'standard',
    'extended',
    'premium'
);


ALTER TYPE "public"."warranty_type" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."assign_student_role"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF NEW.user_id IS NOT NULL AND (OLD.user_id IS NULL OR OLD.user_id IS DISTINCT FROM NEW.user_id) THEN
    INSERT INTO public.user_roles (user_id, role) VALUES (NEW.user_id, 'student'::app_role) ON CONFLICT (user_id, role) DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."assign_student_role"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."assign_student_to_batch"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  current_batch_id UUID;
  current_batch_number INTEGER;
  current_batch_count INTEGER;
  v_matriculation TEXT;
BEGIN
  -- Only process if payment_status changed to 'paid' and has a location
  IF NEW.payment_status = 'paid' 
     AND (OLD.payment_status IS NULL OR OLD.payment_status != 'paid')
     AND NEW.preferred_location_id IS NOT NULL
     AND NEW.program_id IS NOT NULL THEN
    
    -- Find or create the current open batch for this program at this location
    SELECT id, batch_number, current_count INTO current_batch_id, current_batch_number, current_batch_count
    FROM course_batches
    WHERE program_id = NEW.program_id
      AND location_id = NEW.preferred_location_id
      AND status = 'open'
    ORDER BY batch_number DESC
    LIMIT 1;
    
    -- If no open batch exists or current batch is full, create a new one
    IF current_batch_id IS NULL OR current_batch_count >= 15 THEN
      -- Mark current batch as full if it exists and is full
      IF current_batch_id IS NOT NULL AND current_batch_count >= 15 THEN
        UPDATE course_batches SET status = 'full', updated_at = now() WHERE id = current_batch_id;
        current_batch_number := current_batch_number + 1;
      ELSE
        current_batch_number := COALESCE(current_batch_number, 0) + 1;
      END IF;
      
      -- Create new batch
      INSERT INTO course_batches (program_id, location_id, batch_number, current_count, status)
      VALUES (NEW.program_id, NEW.preferred_location_id, current_batch_number, 1, 'open')
      RETURNING id INTO current_batch_id;
    ELSE
      -- Increment current batch count
      UPDATE course_batches 
      SET current_count = current_count + 1, updated_at = now()
      WHERE id = current_batch_id;
      
      -- Check if batch is now full
      IF current_batch_count + 1 >= 15 THEN
        UPDATE course_batches SET status = 'full', updated_at = now() WHERE id = current_batch_id;
      END IF;
    END IF;
    
    -- Assign student to batch
    NEW.batch_id := current_batch_id;
    
    -- Generate matriculation number
    v_matriculation := generate_matriculation_number(
      NEW.preferred_location_id,
      NEW.program_id,
      current_batch_number,
      current_batch_id
    );
    NEW.matriculation_number := v_matriculation;
  END IF;
  
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."assign_student_to_batch"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."calculate_and_store_delivery_commission"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  -- Calculate 5% commission on actual cost
  IF NEW.actual_cost IS NOT NULL AND NEW.actual_cost > 0 THEN
    NEW.app_delivery_commission = NEW.actual_cost * 0.05;
    
    -- Insert or update commission record
    INSERT INTO delivery_commissions (
      delivery_request_id,
      repair_job_id,
      delivery_cost,
      commission_amount,
      commission_rate,
      status
    ) VALUES (
      NEW.id,
      NEW.repair_job_id,
      NEW.actual_cost,
      NEW.app_delivery_commission,
      0.05,
      CASE WHEN NEW.cash_payment_status = 'confirmed' THEN 'collected' ELSE 'pending' END
    )
    ON CONFLICT (delivery_request_id) DO UPDATE
    SET delivery_cost = EXCLUDED.delivery_cost,
        commission_amount = EXCLUDED.commission_amount,
        status = EXCLUDED.status,
        updated_at = NOW();
  END IF;
  
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."calculate_and_store_delivery_commission"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."calculate_app_commission"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
    -- Calculate 7.5% commission when final_cost is set
    IF NEW.final_cost IS NOT NULL AND (OLD.final_cost IS NULL OR OLD.final_cost != NEW.final_cost) THEN
        NEW.app_commission = NEW.final_cost * 0.075;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."calculate_app_commission"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_warranty_on_payment"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  -- Only create warranty when payment is completed and it's for repair service
  IF NEW.payment_status = 'completed' AND NEW.payment_type = 'repair_service' THEN
    -- Check if warranty doesn't already exist
    IF NOT EXISTS (SELECT 1 FROM repair_warranties WHERE repair_job_id = NEW.repair_job_id) THEN
      INSERT INTO repair_warranties (
        repair_job_id,
        warranty_type,
        warranty_period_days,
        warranty_start_date,
        warranty_end_date,
        terms_text,
        covered_issues
      ) VALUES (
        NEW.repair_job_id,
        'standard',
        30,
        NOW(),
        NOW() + INTERVAL '30 days',
        'This warranty covers the same issue that was repaired. If the problem recurs within the warranty period, FixBudi will coordinate a free re-repair with the repair center.',
        ARRAY['Same issue recurrence', 'Parts failure from repair', 'Workmanship defects']
      );
    END IF;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."create_warranty_on_payment"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."dispatch_push_for_notification"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_secret text;
BEGIN
  SELECT decrypted_secret INTO v_secret
  FROM vault.decrypted_secrets WHERE name = 'push_dispatch_secret' LIMIT 1;

  IF v_secret IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM net.http_post(
    url := 'https://esbqtuljvejvrzawsqgk.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', v_secret),
    body := jsonb_build_object('notification_id', NEW.id)
  );
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RETURN NEW;
END $$;


ALTER FUNCTION "public"."dispatch_push_for_notification"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."dispatch_searching_ovapass_trips"() RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_trip record;
  v_rider record;
  v_pricing record;
  v_attempt integer;
  v_offer_id uuid;
  v_assigned integer := 0;
BEGIN
  UPDATE public.trip_offers
  SET status = 'expired', responded_at = now()
  WHERE status = 'offered' AND expires_at < now();

  SELECT coalesce(max_search_radius_km, 58) AS max_search_radius_km, offer_timeout_seconds
  INTO v_pricing
  FROM public.overpass_pricing
  WHERE active = true
  ORDER BY updated_at DESC
  LIMIT 1;

  IF v_pricing IS NULL THEN RETURN 0; END IF;

  FOR v_trip IN
    SELECT t.*
    FROM public.overpass_trips t
    WHERE t.status IN ('pending', 'searching')
      AND t.rider_id IS NULL
      AND NOT EXISTS (
        SELECT 1 FROM public.trip_offers o
        WHERE o.trip_id = t.id AND o.status = 'offered' AND o.expires_at > now()
      )
    ORDER BY t.created_at
    LIMIT 5
    FOR UPDATE SKIP LOCKED
  LOOP
    SELECT candidate.* INTO v_rider
    FROM (
      SELECT r.*,
        CASE
          WHEN v_trip.pickup_lat IS NOT NULL AND v_trip.pickup_lng IS NOT NULL
            AND r.last_lat IS NOT NULL AND r.last_lng IS NOT NULL
          THEN 6371 * 2 * asin(sqrt(
            power(sin(radians((v_trip.pickup_lat - r.last_lat)::double precision) / 2), 2) +
            cos(radians(r.last_lat::double precision)) * cos(radians(v_trip.pickup_lat::double precision)) *
            power(sin(radians((v_trip.pickup_lng - r.last_lng)::double precision) / 2), 2)
          ))
          ELSE NULL
        END AS distance_km,
        CASE WHEN v_trip.required_capability <> 'bulky' AND r.fleet_type = 'company' THEN 0 ELSE 1 END AS fleet_rank
      FROM public.riders r
      WHERE r.settlement_blocked = false
        AND r.is_online = true
        AND r.is_available = true
        AND r.kyc_status = 'approved'
        AND r.carry_capability IN (
          CASE WHEN v_trip.required_capability = 'bulky' THEN 'bulky' ELSE 'gadget' END,
          'both'
        )
        AND NOT EXISTS (
          SELECT 1 FROM public.trip_offers prior
          WHERE prior.trip_id = v_trip.id
            AND prior.rider_id = r.id
            AND (
              prior.status = 'declined'
              OR (prior.status = 'expired' AND coalesce(prior.responded_at, prior.expires_at) > now() - interval '90 seconds')
            )
        )
    ) candidate
    WHERE (candidate.distance_km IS NOT NULL AND candidate.distance_km <= v_pricing.max_search_radius_km)
       OR (candidate.distance_km IS NULL AND v_trip.zone_id IS NOT NULL AND candidate.home_zone_id = v_trip.zone_id)
    ORDER BY candidate.fleet_rank, candidate.distance_km NULLS LAST, candidate.average_rating DESC NULLS LAST
    LIMIT 1;

    IF v_rider.id IS NULL THEN
      UPDATE public.overpass_trips SET status = 'searching' WHERE id = v_trip.id;
      CONTINUE;
    END IF;

    v_attempt := coalesce(v_trip.assignment_attempts, 0) + 1;
    INSERT INTO public.trip_offers (
      trip_id, rider_id, attempt_number, status, distance_to_pickup_km, expires_at
    ) VALUES (
      v_trip.id, v_rider.id, v_attempt, 'offered', v_rider.distance_km,
      now() + make_interval(secs => v_pricing.offer_timeout_seconds)
    )
    ON CONFLICT (trip_id) WHERE status = 'offered' DO NOTHING
    RETURNING id INTO v_offer_id;

    IF v_offer_id IS NULL THEN CONTINUE; END IF;

    UPDATE public.overpass_trips
    SET status = 'searching', assignment_attempts = v_attempt, assigned_at = now()
    WHERE id = v_trip.id;

    IF v_rider.user_id IS NOT NULL THEN
      INSERT INTO public.notifications (
        user_id, title, message, type, related_entity_type, related_entity_id
      ) VALUES (
        v_rider.user_id,
        'New Ovapass ' || CASE WHEN v_trip.trip_type = 'return' THEN 'return' ELSE 'pickup' END || ' request',
        'New ' || CASE WHEN v_trip.trip_type = 'return' THEN 'return' ELSE 'pickup' END || ' request' ||
          CASE WHEN coalesce(v_trip.rider_earning, 0) > 0 THEN ' — you earn ₦' || trim(to_char(v_trip.rider_earning, 'FM999G999G990D00')) ELSE '' END ||
          '. Open Ovapass to accept.',
        'alert', 'ovapass_trip', v_trip.id
      );
    END IF;

    v_assigned := v_assigned + 1;
  END LOOP;

  RETURN v_assigned;
END;
$$;


ALTER FUNCTION "public"."dispatch_searching_ovapass_trips"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."generate_matriculation_number"("p_location_id" "uuid", "p_program_id" "uuid", "p_batch_number" integer, "p_batch_id" "uuid") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_location_code INTEGER;
  v_program_code INTEGER;
  v_student_sequence INTEGER;
  v_matriculation TEXT;
BEGIN
  -- Get location code
  SELECT location_code INTO v_location_code
  FROM training_locations WHERE id = p_location_id;
  
  -- Get program code
  SELECT program_code INTO v_program_code
  FROM programs WHERE id = p_program_id;
  
  -- Count existing students in this batch + 1 for the new student
  SELECT COALESCE(COUNT(*), 0) + 1 INTO v_student_sequence
  FROM student_registrations
  WHERE batch_id = p_batch_id
  AND matriculation_number IS NOT NULL;
  
  -- Format: LPBBSSS (7 digits)
  -- L = location (1 digit, mod 10 to keep single digit)
  -- P = program (1 digit, mod 10 to keep single digit)
  -- BB = batch (2 digits, mod 100)
  -- SSS = student sequence (3 digits)
  v_matriculation := LPAD((v_location_code % 10)::TEXT, 1, '0') ||
                     LPAD((v_program_code % 10)::TEXT, 1, '0') ||
                     LPAD((p_batch_number % 100)::TEXT, 2, '0') ||
                     LPAD((v_student_sequence % 1000)::TEXT, 3, '0');
  
  RETURN v_matriculation;
END;
$$;


ALTER FUNCTION "public"."generate_matriculation_number"("p_location_id" "uuid", "p_program_id" "uuid", "p_batch_number" integer, "p_batch_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_public_repair_centers"() RETURNS TABLE("id" bigint, "name" "text", "general_location" "text", "hours" "text", "specialties" "text", "number_of_staff" integer, "years_of_experience" integer)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT 
    rc.id,
    rc.name,
    CASE
      WHEN rc.address IS NOT NULL AND rc.address <> '' THEN
        CASE
          WHEN POSITION(',' IN rc.address) > 0 THEN 
            TRIM(SUBSTRING(rc.address FROM POSITION(',' IN rc.address) + 1))
          ELSE 'Location Available'
        END
      ELSE 'Location Available'
    END AS general_location,
    rc.hours,
    rc.specialties,
    rc.number_of_staff,
    rc.years_of_experience
  FROM public."Repair Center" rc
  WHERE rc.status = 'active' 
  AND rc.deleted_at IS NULL;
$$;


ALTER FUNCTION "public"."get_public_repair_centers"() OWNER TO "postgres";


COMMENT ON FUNCTION "public"."get_public_repair_centers"() IS 'SECURITY: Secure public function that provides directory information for active repair centers without exposing sensitive business data like tax_id, cac_number, phone, email, or full address';



CREATE OR REPLACE FUNCTION "public"."get_repair_center_address"("_center_id" bigint) RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT address FROM "Repair Center" WHERE id = _center_id;
$$;


ALTER FUNCTION "public"."get_repair_center_address"("_center_id" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_repair_center_contact_for_customer"("_repair_center_id" bigint, "_user_id" "uuid") RETURNS TABLE("id" bigint, "name" "text", "phone" "text", "email" "text", "address" "text", "hours" "text", "specialties" "text")
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT 
    rc.id,
    rc.name,
    rc.phone,
    rc.email,
    rc.address,
    rc.hours,
    rc.specialties
  FROM public."Repair Center" rc
  WHERE rc.id = _repair_center_id
  AND rc.status = 'active'
  AND EXISTS (
    SELECT 1 FROM public.repair_jobs rj
    WHERE rj.repair_center_id = rc.id 
    AND rj.user_id = _user_id
    AND rj.job_status IN ('requested', 'pickup_scheduled', 'picked_up', 'in_repair', 'repair_completed', 'ready_for_return', 'returned', 'completed')
  );
$$;


ALTER FUNCTION "public"."get_repair_center_contact_for_customer"("_repair_center_id" bigint, "_user_id" "uuid") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."get_repair_center_contact_for_customer"("_repair_center_id" bigint, "_user_id" "uuid") IS 'Security function to safely provide repair center contact information to customers with active jobs';



CREATE OR REPLACE FUNCTION "public"."get_rider_id"("_user_id" "uuid") RETURNS "uuid"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT id FROM public.riders WHERE user_id = _user_id LIMIT 1 $$;


ALTER FUNCTION "public"."get_rider_id"("_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_settlement_period"("date_input" timestamp with time zone) RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO 'public'
    AS $$
  SELECT TO_CHAR(date_input, 'IYYY-"W"IW');
$$;


ALTER FUNCTION "public"."get_settlement_period"("date_input" timestamp with time zone) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_trip_rider_position"("_trip_id" "uuid") RETURNS TABLE("trip_id" "uuid", "status" "text", "rider_name" "text", "bike_make" "text", "plate_number" "text", "rider_phone" "text", "lat" numeric, "lng" numeric, "updated_at" timestamp with time zone)
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_allowed boolean;
BEGIN
  SELECT EXISTS (
    SELECT 1
    FROM public.overpass_trips t
    LEFT JOIN public.repair_jobs rj ON rj.id = t.repair_job_id
    WHERE t.id = _trip_id
      AND (
        has_role(auth.uid(), 'admin'::app_role)
        OR t.rider_id = get_rider_id(auth.uid())
        OR rj.user_id = auth.uid()
        OR is_staff_at_center(auth.uid(), rj.repair_center_id)
      )
  ) INTO v_allowed;

  IF NOT v_allowed THEN
    RETURN;
  END IF;

  RETURN QUERY
  SELECT
    t.id,
    t.status,
    split_part(COALESCE(r.full_name, 'Rider'), ' ', 1),
    r.bike_make,
    r.plate_number,
    CASE WHEN t.status IN ('accepted','en_route_to_pickup','picked_up') THEN r.phone ELSE NULL END,
    r.last_lat,
    r.last_lng,
    r.last_ping_at
  FROM public.overpass_trips t
  JOIN public.riders r ON r.id = t.rider_id
  WHERE t.id = _trip_id
    AND t.status IN ('accepted','en_route_to_pickup','picked_up');
END;
$$;


ALTER FUNCTION "public"."get_trip_rider_position"("_trip_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_user_repair_center"("_user_id" "uuid") RETURNS bigint
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT repair_center_id FROM public.repair_center_staff 
  WHERE user_id = _user_id AND is_active = true 
  LIMIT 1;
$$;


ALTER FUNCTION "public"."get_user_repair_center"("_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_user_role"("_user_id" "uuid") RETURNS "public"."app_role"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT role
  FROM public.user_roles
  WHERE user_id = _user_id
  LIMIT 1
$$;


ALTER FUNCTION "public"."get_user_role"("_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_new_user"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  INSERT INTO public.profiles (id, full_name, email)
  VALUES (
    new.id,
    new.raw_user_meta_data->>'full_name',
    new.email
  );
  RETURN new;
END;
$$;


ALTER FUNCTION "public"."handle_new_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.user_roles
    WHERE user_id = _user_id
      AND (role = _role OR role = 'super_admin')
  );
$$;


ALTER FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."increment_blog_view"("_slug" "text") RETURNS "void"
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  UPDATE public.blog_posts
  SET view_count = view_count + 1
  WHERE slug = _slug AND status = 'published';
$$;


ALTER FUNCTION "public"."increment_blog_view"("_slug" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_repair_center_admin"("_user_id" "uuid", "_repair_center_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.repair_center_staff rcs
    WHERE rcs.user_id = _user_id 
    AND rcs.repair_center_id = _repair_center_id 
    AND rcs.role = 'admin'
    AND rcs.is_active = true
  );
$$;


ALTER FUNCTION "public"."is_repair_center_admin"("_user_id" "uuid", "_repair_center_id" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_staff_at_center"("_user_id" "uuid", "_center_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select exists (
    select 1
    from public.repair_center_staff
    where user_id = _user_id
      and repair_center_id = _center_id
      and is_active = true
  )
$$;


ALTER FUNCTION "public"."is_staff_at_center"("_user_id" "uuid", "_center_id" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_super_admin"("_user_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = 'super_admin'::app_role) $$;


ALTER FUNCTION "public"."is_super_admin"("_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_conversation_message"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_conv record;
  v_center_name text;
  v_customer_name text;
  v_staff record;
BEGIN
  IF coalesce(NEW.is_auto_reply, false) THEN
    RETURN NEW;
  END IF;

  SELECT * INTO v_conv FROM public.conversations WHERE id = NEW.conversation_id;
  IF v_conv IS NULL THEN RETURN NEW; END IF;

  SELECT name INTO v_center_name FROM public."Repair Center" WHERE id = v_conv.repair_center_id;

  IF NEW.sender_type = 'customer' OR NEW.sender_id = v_conv.customer_id THEN
    SELECT coalesce(full_name, 'Customer') INTO v_customer_name FROM public.profiles WHERE id = v_conv.customer_id;
    FOR v_staff IN
      SELECT user_id FROM public.repair_center_staff
      WHERE repair_center_id = v_conv.repair_center_id AND is_active = true AND user_id IS NOT NULL
    LOOP
      IF v_staff.user_id <> NEW.sender_id THEN
        INSERT INTO public.notifications (user_id, title, message, type, related_entity_type, related_entity_id)
        VALUES (
          v_staff.user_id,
          'New message from ' || coalesce(v_customer_name, 'a customer'),
          left(NEW.content, 140),
          'info', 'conversation', v_conv.id
        );
      END IF;
    END LOOP;
  ELSE
    IF v_conv.customer_id IS NOT NULL AND v_conv.customer_id <> coalesce(NEW.sender_id, '00000000-0000-0000-0000-000000000000'::uuid) THEN
      INSERT INTO public.notifications (user_id, title, message, type, related_entity_type, related_entity_id)
      VALUES (
        v_conv.customer_id,
        'New message from ' || coalesce(v_center_name, 'your repair center'),
        left(NEW.content, 140),
        'info', 'conversation', v_conv.id
      );
    END IF;
  END IF;

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RETURN NEW;
END $$;


ALTER FUNCTION "public"."notify_conversation_message"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_repair_job_change"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_center_name text;
  v_staff record;
  v_title text;
  v_body text;
BEGIN
  SELECT name INTO v_center_name FROM public."Repair Center" WHERE id = NEW.repair_center_id;

  IF NEW.quoted_cost IS NOT NULL
     AND (OLD.quoted_cost IS NULL OR OLD.quoted_cost IS DISTINCT FROM NEW.quoted_cost)
     AND NEW.user_id IS NOT NULL THEN
    INSERT INTO public.notifications (user_id, title, message, type, related_entity_type, related_entity_id)
    VALUES (
      NEW.user_id,
      'Repair quote ready',
      coalesce(v_center_name, 'Your repair center') || ' quoted ₦' ||
        trim(to_char(NEW.quoted_cost, 'FM999G999G990D00')) || '. Review, negotiate or accept it now.',
      'alert', 'repair_job', NEW.id
    );
  END IF;

  IF OLD.job_status IS DISTINCT FROM NEW.job_status THEN
    IF NEW.job_status IN ('quote_accepted', 'quote_rejected', 'quote_negotiating') THEN
      FOR v_staff IN
        SELECT user_id FROM public.repair_center_staff
        WHERE repair_center_id = NEW.repair_center_id AND is_active = true AND user_id IS NOT NULL
      LOOP
        INSERT INTO public.notifications (user_id, title, message, type, related_entity_type, related_entity_id)
        VALUES (
          v_staff.user_id,
          CASE NEW.job_status
            WHEN 'quote_accepted' THEN 'Quote accepted'
            WHEN 'quote_rejected' THEN 'Quote declined'
            ELSE 'Customer wants to negotiate'
          END,
          'Job #' || left(NEW.id::text, 8) || ' — open it to continue.',
          'alert', 'repair_job', NEW.id
        );
      END LOOP;
    END IF;

    IF NEW.user_id IS NOT NULL THEN
      v_title := CASE NEW.job_status
        WHEN 'pickup_scheduled' THEN 'Pickup scheduled'
        WHEN 'picked_up' THEN 'Device picked up'
        WHEN 'in_repair' THEN 'Repair in progress'
        WHEN 'repair_completed' THEN 'Repair completed'
        WHEN 'ready_for_return' THEN 'Ready for return'
        WHEN 'returned' THEN 'Device returned'
        WHEN 'completed' THEN 'Job completed'
        WHEN 'cancelled' THEN 'Job cancelled'
        ELSE NULL
      END;
      IF v_title IS NOT NULL THEN
        v_body := coalesce(v_center_name, 'Your repair center') || ' updated job #' || left(NEW.id::text, 8) || '.';
        INSERT INTO public.notifications (user_id, title, message, type, related_entity_type, related_entity_id)
        VALUES (NEW.user_id, v_title, v_body, 'info', 'repair_job', NEW.id);
      END IF;
    END IF;
  END IF;

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RETURN NEW;
END $$;


ALTER FUNCTION "public"."notify_repair_job_change"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_support_ticket_message"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_ticket record;
  v_admin record;
BEGIN
  SELECT * INTO v_ticket FROM public.support_tickets WHERE id = NEW.ticket_id;
  IF v_ticket IS NULL THEN RETURN NEW; END IF;

  IF coalesce(NEW.is_staff_response, false) THEN
    IF v_ticket.user_id IS NOT NULL AND v_ticket.user_id <> coalesce(NEW.user_id, '00000000-0000-0000-0000-000000000000'::uuid) THEN
      INSERT INTO public.notifications (user_id, title, message, type, related_entity_type, related_entity_id)
      VALUES (v_ticket.user_id, 'Support replied', left(NEW.message, 140), 'alert', 'support_ticket', v_ticket.id);
    END IF;
  ELSE
    FOR v_admin IN
      SELECT DISTINCT user_id FROM public.user_roles WHERE role IN ('admin', 'super_admin')
    LOOP
      IF v_admin.user_id <> coalesce(NEW.user_id, '00000000-0000-0000-0000-000000000000'::uuid) THEN
        INSERT INTO public.notifications (user_id, title, message, type, related_entity_type, related_entity_id)
        VALUES (v_admin.user_id, 'New support ticket reply', left(NEW.message, 140), 'alert', 'support_ticket', v_ticket.id);
      END IF;
    END LOOP;
  END IF;

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RETURN NEW;
END $$;


ALTER FUNCTION "public"."notify_support_ticket_message"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."prevent_self_privilege_escalation"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  -- Prevent non-owners from setting themselves as owners
  IF NEW.is_owner = true AND (OLD.is_owner IS NULL OR OLD.is_owner = false) THEN
    -- Only allow if the user is an admin or an existing owner of the same center
    IF NOT (
      has_role(auth.uid(), 'admin'::app_role) OR
      EXISTS (
        SELECT 1 FROM repair_center_staff rcs
        WHERE rcs.repair_center_id = NEW.repair_center_id
        AND rcs.user_id = auth.uid()
        AND rcs.is_owner = true
        AND rcs.is_active = true
      )
    ) THEN
      RAISE EXCEPTION 'Access denied: Cannot promote self to owner without proper authorization';
    END IF;
  END IF;
  
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."prevent_self_privilege_escalation"() OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."push_subscriptions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "token" "text" NOT NULL,
    "platform" "text" DEFAULT 'web'::"text" NOT NULL,
    "device_label" "text",
    "last_seen_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."push_subscriptions" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."register_push_subscription"("_token" "text", "_platform" "text" DEFAULT 'web'::"text", "_device_label" "text" DEFAULT NULL::"text") RETURNS "public"."push_subscriptions"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_subscription public.push_subscriptions;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF NULLIF(btrim(_token), '') IS NULL THEN
    RAISE EXCEPTION 'Push token is required';
  END IF;

  DELETE FROM public.push_subscriptions
  WHERE token = _token
    AND user_id <> v_user_id;

  INSERT INTO public.push_subscriptions (user_id, token, platform, device_label, last_seen_at)
  VALUES (
    v_user_id,
    _token,
    COALESCE(NULLIF(btrim(_platform), ''), 'web'),
    NULLIF(btrim(_device_label), ''),
    now()
  )
  ON CONFLICT (token) DO UPDATE
  SET user_id = EXCLUDED.user_id,
      platform = EXCLUDED.platform,
      device_label = EXCLUDED.device_label,
      last_seen_at = now(),
      updated_at = now()
  RETURNING * INTO v_subscription;

  RETURN v_subscription;
END;
$$;


ALTER FUNCTION "public"."register_push_subscription"("_token" "text", "_platform" "text", "_device_label" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_payment_deadline"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  -- When status changes to repair_completed, set payment deadline to 7 days from now
  IF NEW.job_status = 'repair_completed' AND OLD.job_status IS DISTINCT FROM 'repair_completed' THEN
    NEW.payment_deadline = NOW() + INTERVAL '7 days';
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_payment_deadline"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_quote_deadline"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  -- Set 48-hour response deadline when quote is provided
  IF NEW.quoted_cost IS NOT NULL AND (OLD.quoted_cost IS NULL OR OLD.quoted_cost IS DISTINCT FROM NEW.quoted_cost) THEN
    NEW.quote_response_deadline = NOW() + INTERVAL '48 hours';
    NEW.quote_expires_at = NOW() + INTERVAL '7 days';
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_quote_deadline"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."toggle_user_suspension"("target_user_id" "uuid", "suspend" boolean) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF NOT has_role(auth.uid(), 'super_admin'::app_role) THEN
    RAISE EXCEPTION 'Only super admins can suspend/unsuspend users';
  END IF;

  UPDATE public.profiles
  SET 
    is_suspended = suspend,
    suspended_at = CASE WHEN suspend THEN now() ELSE NULL END,
    suspended_by = CASE WHEN suspend THEN auth.uid() ELSE NULL END,
    updated_at = now()
  WHERE id = target_user_id;
END;
$$;


ALTER FUNCTION "public"."toggle_user_suspension"("target_user_id" "uuid", "suspend" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."touch_center_activity"("_center_id" bigint, "_context" "text" DEFAULT NULL::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF NOT is_staff_at_center(auth.uid(), _center_id) THEN
    RETURN;
  END IF;

  INSERT INTO public.center_activity (user_id, repair_center_id, context, last_seen_at)
  VALUES (auth.uid(), _center_id, _context, now())
  ON CONFLICT (user_id, repair_center_id) DO UPDATE
  SET last_seen_at = now(),
      context = COALESCE(EXCLUDED.context, public.center_activity.context),
      updated_at = now();
END;
$$;


ALTER FUNCTION "public"."touch_center_activity"("_center_id" bigint, "_context" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."touch_conversation_on_message"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  UPDATE public.conversations
  SET updated_at = NEW.created_at
  WHERE id = NEW.conversation_id;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."touch_conversation_on_message"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."track_job_status_change"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
    -- Only insert if status actually changed
    IF OLD.job_status IS DISTINCT FROM NEW.job_status THEN
        INSERT INTO public.job_status_history (repair_job_id, status, changed_by, notes)
        VALUES (NEW.id, NEW.job_status, auth.uid(), 'Status updated automatically');
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."track_job_status_change"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_delivery_commission_status"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF NEW.cash_payment_status = 'confirmed' AND OLD.cash_payment_status != 'confirmed' THEN
    UPDATE delivery_commissions
    SET status = 'collected',
        updated_at = NOW()
    WHERE delivery_request_id = NEW.id;
  ELSIF NEW.cash_payment_status = 'disputed' THEN
    UPDATE delivery_commissions
    SET status = 'disputed',
        notes = 'Payment disputed by customer or driver',
        updated_at = NOW()
    WHERE delivery_request_id = NEW.id;
  END IF;
  
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."update_delivery_commission_status"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_repair_center_branding"("_center_id" bigint, "_logo_url" "text" DEFAULT NULL::"text", "_cover_url" "text" DEFAULT NULL::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  -- Check if user is staff at this center
  IF NOT is_staff_at_center(auth.uid(), _center_id) THEN
    RAISE EXCEPTION 'Access denied: Not authorized for this repair center';
  END IF;

  -- Update only the provided fields
  IF _logo_url IS NOT NULL THEN
    UPDATE "Repair Center"
    SET logo_url = _logo_url, logo_updated_at = NOW()
    WHERE id = _center_id;
  END IF;

  IF _cover_url IS NOT NULL THEN
    UPDATE "Repair Center"
    SET cover_image_url = _cover_url, cover_image_updated_at = NOW()
    WHERE id = _center_id;
  END IF;
END;
$$;


ALTER FUNCTION "public"."update_repair_center_branding"("_center_id" bigint, "_logo_url" "text", "_cover_url" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_repair_center_rating"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  UPDATE "Repair Center"
  SET 
    average_rating = (
      SELECT ROUND(AVG(rating)::numeric, 2)
      FROM repair_center_reviews
      WHERE repair_center_id = NEW.repair_center_id
    ),
    total_reviews = (
      SELECT COUNT(*)
      FROM repair_center_reviews
      WHERE repair_center_id = NEW.repair_center_id
    )
  WHERE id = NEW.repair_center_id;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."update_repair_center_rating"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_updated_at_column"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."update_updated_at_column"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."user_is_center_owner"("_user_id" "uuid", "_center_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.repair_center_staff
    WHERE user_id = _user_id 
    AND repair_center_id = _center_id
    AND is_owner = true
    AND is_active = true
  );
$$;


ALTER FUNCTION "public"."user_is_center_owner"("_user_id" "uuid", "_center_id" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."verify_blog_secret"("_secret" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM vault.decrypted_secrets
    WHERE name = 'blog_cron_secret' AND decrypted_secret = _secret
  );
$$;


ALTER FUNCTION "public"."verify_blog_secret"("_secret" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."verify_push_secret"("_secret" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM vault.decrypted_secrets
    WHERE name = 'push_dispatch_secret' AND decrypted_secret = _secret
  );
$$;


ALTER FUNCTION "public"."verify_push_secret"("_secret" "text") OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."Repair Center" (
    "id" bigint NOT NULL,
    "name" "text" DEFAULT 'Center name'::"text",
    "address" "text" DEFAULT 'Full address'::"text",
    "phone" "text" DEFAULT 'Phone number'::"text",
    "hours" "text" DEFAULT 'Operating hours'::"text",
    "specialties" "text" DEFAULT 'Comma-separated specialties'::"text",
    "email" "text" DEFAULT 'center@example.com'::"text",
    "number_of_staff" integer DEFAULT 0,
    "years_of_experience" integer DEFAULT 0,
    "cac_name" "text",
    "cac_number" "text",
    "tax_id" "text",
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "average_rating" numeric(3,2) DEFAULT 0,
    "total_reviews" integer DEFAULT 0,
    "terms_accepted_at" timestamp with time zone,
    "terms_version" "text" DEFAULT '1.0'::"text",
    "logo_url" "text",
    "cover_image_url" "text",
    "logo_updated_at" timestamp with time zone,
    "cover_image_updated_at" timestamp with time zone,
    "deleted_at" timestamp with time zone,
    "deleted_by" "uuid",
    "address_updated_at" timestamp with time zone,
    CONSTRAINT "Repair Center_status_check" CHECK (("status" = ANY (ARRAY['active'::"text", 'suspended'::"text", 'inactive'::"text"])))
);


ALTER TABLE "public"."Repair Center" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."admin_alert_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "enabled" boolean DEFAULT true NOT NULL,
    "message_wait_minutes" integer DEFAULT 15 NOT NULL,
    "quote_wait_minutes" integer DEFAULT 30 NOT NULL,
    "online_window_minutes" integer DEFAULT 10 NOT NULL,
    "working_hours_start" integer DEFAULT 8 NOT NULL,
    "working_hours_end" integer DEFAULT 20 NOT NULL,
    "max_per_center_per_hour" integer DEFAULT 1 NOT NULL,
    "max_per_center_per_day" integer DEFAULT 5 NOT NULL,
    "sms_template" "text" DEFAULT 'FixBudi: a customer is waiting on you ({reason}). Log in to your partner dashboard now: {link}'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "response_window_minutes" integer DEFAULT 60 NOT NULL
);


ALTER TABLE "public"."admin_alert_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."analytics_events" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "session_id" "text" NOT NULL,
    "user_id" "uuid",
    "event_name" "text" NOT NULL,
    "path" "text",
    "referrer" "text",
    "user_agent" "text",
    "metadata" "jsonb" DEFAULT '{}'::"jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."analytics_events" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."attendance" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "student_id" "uuid" NOT NULL,
    "program_id" "uuid" NOT NULL,
    "date" "date" DEFAULT CURRENT_DATE NOT NULL,
    "status" "text" NOT NULL,
    "marked_by" "uuid" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "attendance_status_check" CHECK (("status" = ANY (ARRAY['present'::"text", 'absent'::"text", 'late'::"text", 'excused'::"text"])))
);


ALTER TABLE "public"."attendance" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."blog_agent_runs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "status" "text" DEFAULT 'running'::"text" NOT NULL,
    "trigger_source" "text" DEFAULT 'cron'::"text" NOT NULL,
    "topic_id" "uuid",
    "post_id" "uuid",
    "notes" "text",
    "error" "text",
    "started_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "finished_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."blog_agent_runs" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."run_blog_agent_job"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_secret text;
BEGIN
  SELECT decrypted_secret INTO v_secret
  FROM vault.decrypted_secrets WHERE name = 'blog_cron_secret' LIMIT 1;

  IF v_secret IS NULL THEN RETURN; END IF;

  PERFORM net.http_post(
    url := 'https://esbqtuljvejvrzawsqgk.supabase.co/functions/v1/blog-agent',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-blog-secret', v_secret),
    body := '{}'::jsonb
  );
END $$;


ALTER FUNCTION "public"."run_blog_agent_job"() OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."blog_posts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "slug" "text" NOT NULL,
    "title" "text" NOT NULL,
    "excerpt" "text",
    "body" "text" NOT NULL,
    "meta_title" "text",
    "meta_description" "text",
    "hero_image_url" "text",
    "hero_image_alt" "text",
    "category" "text" DEFAULT 'Repair Guides'::"text" NOT NULL,
    "tags" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    "keywords" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    "status" "text" DEFAULT 'published'::"text" NOT NULL,
    "published_at" timestamp with time zone,
    "view_count" integer DEFAULT 0 NOT NULL,
    "reading_minutes" integer DEFAULT 5 NOT NULL,
    "generated_by" "text" DEFAULT 'agent'::"text" NOT NULL,
    "topic_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."blog_posts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."blog_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "automation_enabled" boolean DEFAULT true NOT NULL,
    "posts_per_week" integer DEFAULT 3 NOT NULL,
    "tone" "text" DEFAULT 'Warm, practical, plain Nigerian English. Helpful and specific, never hypey.'::"text" NOT NULL,
    "auto_publish" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."blog_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."blog_topics" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "keyword" "text" NOT NULL,
    "region" "text" DEFAULT 'Port Harcourt, Rivers State'::"text" NOT NULL,
    "category" "text" DEFAULT 'Repair Guides'::"text" NOT NULL,
    "priority" integer DEFAULT 5 NOT NULL,
    "active" boolean DEFAULT true NOT NULL,
    "times_used" integer DEFAULT 0 NOT NULL,
    "last_used_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."blog_topics" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."center_activity" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "context" "text",
    "last_seen_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."center_activity" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."center_nudges" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "repair_job_id" "uuid",
    "conversation_id" "uuid",
    "reason" "text" NOT NULL,
    "message" "text",
    "phone" "text",
    "provider" "text",
    "provider_ok" boolean DEFAULT false NOT NULL,
    "provider_error" "text",
    "outcome" "text" DEFAULT 'sent'::"text" NOT NULL,
    "sent_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."center_nudges" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."center_referral_rewards" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "referral_id" "uuid" NOT NULL,
    "center_id" bigint NOT NULL,
    "reward_type" "text" DEFAULT 'commission_bonus'::"text" NOT NULL,
    "amount" numeric DEFAULT 0 NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "paid_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "center_referral_rewards_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'paid'::"text"])))
);


ALTER TABLE "public"."center_referral_rewards" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."center_referrals" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "referring_center_id" bigint NOT NULL,
    "referred_center_id" bigint,
    "referred_email" "text" NOT NULL,
    "referred_business_name" "text" NOT NULL,
    "referral_code" "text" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "reward_type" "text" DEFAULT 'commission_bonus'::"text",
    "reward_amount" numeric,
    "reward_paid_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "center_referrals_reward_type_check" CHECK (("reward_type" = ANY (ARRAY['commission_bonus'::"text", 'credit'::"text", 'featured_listing'::"text"]))),
    CONSTRAINT "center_referrals_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'registered'::"text", 'active'::"text", 'rewarded'::"text"])))
);


ALTER TABLE "public"."center_referrals" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."center_response_clocks" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "request_key" "text" NOT NULL,
    "customer_id" "uuid" NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "conversation_id" "uuid",
    "repair_job_id" "uuid",
    "diagnostic_conversation_id" "uuid",
    "attempt_number" integer DEFAULT 1 NOT NULL,
    "status" "text" DEFAULT 'running'::"text" NOT NULL,
    "started_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "expires_at" timestamp with time zone NOT NULL,
    "answered_at" timestamp with time zone,
    "handed_off_to" bigint,
    "no_candidate_notified" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."center_response_clocks" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."certification_courses" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "certification_id" "uuid" NOT NULL,
    "program_id" "uuid" NOT NULL
);


ALTER TABLE "public"."certification_courses" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."certifications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "provider" "text",
    "description" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."certifications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."cleanup_logs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "records_deleted" integer DEFAULT 0 NOT NULL,
    "ran_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "details" "jsonb"
);


ALTER TABLE "public"."cleanup_logs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."completion_feedback_notifications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "notification_type" "text" NOT NULL,
    "sent_to" "text" NOT NULL,
    "recipient_id" "uuid",
    "sent_at" timestamp with time zone DEFAULT "now"(),
    "notification_data" "jsonb",
    CONSTRAINT "completion_feedback_notifications_notification_type_check" CHECK (("notification_type" = ANY (ARRAY['device_returned'::"text", 'satisfaction_confirmed'::"text"]))),
    CONSTRAINT "completion_feedback_notifications_sent_to_check" CHECK (("sent_to" = ANY (ARRAY['admin'::"text", 'repair_center'::"text"])))
);


ALTER TABLE "public"."completion_feedback_notifications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."conversations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid",
    "repair_center_id" bigint NOT NULL,
    "customer_id" "uuid" NOT NULL,
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "diagnostic_conversation_id" "uuid",
    "source" "text" DEFAULT 'direct'::"text",
    "diagnostic_summary" "text",
    "ai_brief" "text",
    "ai_transcript" "jsonb",
    "response_clock_id" "uuid",
    "handoff_reason" "text",
    CONSTRAINT "conversations_source_check" CHECK (("source" = ANY (ARRAY['direct'::"text", 'diagnostic'::"text"])))
);


ALTER TABLE "public"."conversations" OWNER TO "postgres";


COMMENT ON COLUMN "public"."conversations"."diagnostic_conversation_id" IS 'Links conversation to diagnostic session for context';



COMMENT ON COLUMN "public"."conversations"."source" IS 'Origin of conversation: direct contact or from diagnostic flow';



COMMENT ON COLUMN "public"."conversations"."diagnostic_summary" IS 'AI diagnosis summary for repair center context';



CREATE TABLE IF NOT EXISTS "public"."course_batches" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "program_id" "uuid" NOT NULL,
    "location_id" "uuid" NOT NULL,
    "batch_number" integer DEFAULT 1 NOT NULL,
    "max_students" integer DEFAULT 15 NOT NULL,
    "current_count" integer DEFAULT 0 NOT NULL,
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "start_date" "date",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "course_batches_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'full'::"text", 'in_progress'::"text", 'completed'::"text"])))
);


ALTER TABLE "public"."course_batches" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."course_progress" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "student_id" "uuid" NOT NULL,
    "program_id" "uuid" NOT NULL,
    "total_sessions" integer DEFAULT 0,
    "attended_sessions" integer DEFAULT 0,
    "completion_percentage" numeric(5,2) DEFAULT 0,
    "status" "text" DEFAULT 'in_progress'::"text" NOT NULL,
    "started_at" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    CONSTRAINT "course_progress_status_check" CHECK (("status" = ANY (ARRAY['not_started'::"text", 'in_progress'::"text", 'completed'::"text", 'dropped'::"text"])))
);


ALTER TABLE "public"."course_progress" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."delivery_commissions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "delivery_request_id" "uuid" NOT NULL,
    "repair_job_id" "uuid",
    "delivery_cost" numeric(10,2) NOT NULL,
    "commission_amount" numeric(10,2) NOT NULL,
    "commission_rate" numeric(5,4) DEFAULT 0.05 NOT NULL,
    "status" "text" DEFAULT 'pending'::"text",
    "settlement_date" timestamp with time zone,
    "settlement_reference" "text",
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    CONSTRAINT "delivery_commissions_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'collected'::"text", 'settled'::"text", 'disputed'::"text"])))
);


ALTER TABLE "public"."delivery_commissions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."delivery_condition_photos" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "delivery_request_id" "uuid" NOT NULL,
    "repair_job_id" "uuid",
    "phase" "text" NOT NULL,
    "photo_url" "text" NOT NULL,
    "uploaded_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "delivery_condition_photos_phase_check" CHECK (("phase" = ANY (ARRAY['pre_pickup'::"text", 'pre_return'::"text"])))
);


ALTER TABLE "public"."delivery_condition_photos" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."delivery_requests" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid",
    "delivery_type" "text" NOT NULL,
    "provider" "text" DEFAULT 'kwik'::"text" NOT NULL,
    "customer_name" "text" NOT NULL,
    "customer_phone" "text" NOT NULL,
    "pickup_address" "text" NOT NULL,
    "delivery_address" "text" NOT NULL,
    "estimated_cost" numeric DEFAULT 0 NOT NULL,
    "actual_cost" numeric,
    "delivery_status" "text" DEFAULT 'pending'::"text",
    "provider_order_id" "text",
    "tracking_url" "text",
    "driver_name" "text",
    "driver_phone" "text",
    "vehicle_details" "text",
    "scheduled_pickup_time" timestamp with time zone,
    "actual_pickup_time" timestamp with time zone,
    "estimated_delivery_time" timestamp with time zone,
    "actual_delivery_time" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "provider_response" "jsonb",
    "notes" "text",
    "cash_payment_status" "text" DEFAULT 'pending'::"text",
    "cash_payment_confirmed_at" timestamp with time zone,
    "cash_payment_confirmed_by" "text",
    "app_delivery_commission" numeric(10,2),
    "currency" "text" DEFAULT 'NGN'::"text",
    "pickup_otp" "text",
    "pickup_otp_verified_at" timestamp with time zone,
    "return_otp" "text",
    "return_otp_verified_at" timestamp with time zone,
    "provider_name" "text",
    "failover_from" "text",
    "rider_name" "text",
    "rider_phone" "text",
    "rider_vehicle" "text",
    CONSTRAINT "delivery_requests_cash_payment_status_check" CHECK (("cash_payment_status" = ANY (ARRAY['pending'::"text", 'paid'::"text", 'confirmed'::"text", 'disputed'::"text"]))),
    CONSTRAINT "delivery_requests_delivery_status_check" CHECK (("delivery_status" = ANY (ARRAY['pending'::"text", 'assigned'::"text", 'driver_on_way'::"text", 'picked_up'::"text", 'in_transit'::"text", 'driver_arrived'::"text", 'delivered'::"text", 'failed'::"text", 'cancelled'::"text"]))),
    CONSTRAINT "delivery_requests_delivery_type_check" CHECK (("delivery_type" = ANY (ARRAY['pickup'::"text", 'return'::"text"]))),
    CONSTRAINT "delivery_requests_provider_check" CHECK ((("provider" IS NULL) OR ("provider" = ANY (ARRAY['terminal_africa'::"text", 'fez'::"text", 'kwik'::"text", 'bolt'::"text", 'manual'::"text", 'overpass'::"text", 'ovapass'::"text"])))),
    CONSTRAINT "delivery_requests_provider_name_check" CHECK ((("provider_name" IS NULL) OR ("length"(TRIM(BOTH FROM "provider_name")) > 0)))
);


ALTER TABLE "public"."delivery_requests" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."delivery_status_history" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "delivery_request_id" "uuid",
    "status" "text" NOT NULL,
    "location" "jsonb",
    "notes" "text",
    "changed_at" timestamp with time zone DEFAULT "now"()
);

ALTER TABLE ONLY "public"."delivery_status_history" REPLICA IDENTITY FULL;


ALTER TABLE "public"."delivery_status_history" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."diagnostic_conversations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid",
    "appliance_type" "text" NOT NULL,
    "appliance_brand" "text",
    "appliance_model" "text",
    "initial_diagnosis" "text" NOT NULL,
    "final_diagnosis" "text",
    "confidence_score" numeric(3,2),
    "language" "text" DEFAULT 'en'::"text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."diagnostic_conversations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."diagnostic_messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "conversation_id" "uuid" NOT NULL,
    "role" "text" NOT NULL,
    "content" "text" NOT NULL,
    "attachments" "jsonb",
    "metadata" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"(),
    CONSTRAINT "diagnostic_messages_role_check" CHECK (("role" = ANY (ARRAY['user'::"text", 'assistant'::"text", 'system'::"text"])))
);


ALTER TABLE "public"."diagnostic_messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."diagnostic_reports" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "conversation_id" "uuid" NOT NULL,
    "user_id" "uuid",
    "report_data" "jsonb" NOT NULL,
    "estimated_cost_min" numeric(10,2),
    "estimated_cost_max" numeric(10,2),
    "recommended_parts" "jsonb",
    "repair_urgency" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    CONSTRAINT "diagnostic_reports_repair_urgency_check" CHECK (("repair_urgency" = ANY (ARRAY['low'::"text", 'medium'::"text", 'high'::"text", 'critical'::"text"])))
);


ALTER TABLE "public"."diagnostic_reports" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."email_logs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "email_type" "text" NOT NULL,
    "recipient_email" "text" NOT NULL,
    "recipient_name" "text",
    "subject" "text" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "resend_id" "text",
    "error_message" "text",
    "metadata" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."email_logs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."email_notifications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "email_type" "text" NOT NULL,
    "recipient_email" "text" NOT NULL,
    "sent_at" timestamp with time zone DEFAULT "now"(),
    "status" "text" DEFAULT 'sent'::"text",
    "error_message" "text",
    "metadata" "jsonb"
);


ALTER TABLE "public"."email_notifications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."enrollment_payments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "registration_id" "uuid" NOT NULL,
    "payment_reference" "text",
    "payment_provider" "text",
    "amount" numeric NOT NULL,
    "currency" "text" DEFAULT 'NGN'::"text" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "metadata" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "completed_at" timestamp with time zone
);


ALTER TABLE "public"."enrollment_payments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."geolocation_checkins" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "session_id" "uuid" NOT NULL,
    "student_id" "uuid" NOT NULL,
    "check_in_time" timestamp with time zone DEFAULT "now"(),
    "latitude" numeric(10,8) NOT NULL,
    "longitude" numeric(11,8) NOT NULL,
    "distance_from_center_meters" numeric(10,2),
    "is_within_geofence" boolean DEFAULT false NOT NULL,
    "device_info" "jsonb",
    "ip_address" "text",
    "user_agent" "text",
    "verification_status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "verified_by" "uuid",
    "verified_at" timestamp with time zone,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    CONSTRAINT "geolocation_checkins_verification_status_check" CHECK (("verification_status" = ANY (ARRAY['pending'::"text", 'verified'::"text", 'rejected'::"text", 'manual_override'::"text"])))
);


ALTER TABLE "public"."geolocation_checkins" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."job_status_history" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "status" "public"."job_status" NOT NULL,
    "changed_by" "uuid",
    "notes" "text",
    "timestamp" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."job_status_history" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."location_programs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "location_id" "uuid" NOT NULL,
    "program_id" "uuid" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."location_programs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."logistics_provider_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_center_id" bigint,
    "provider" "text" NOT NULL,
    "is_active" boolean DEFAULT true,
    "auto_assign" boolean DEFAULT false,
    "preferred_vehicle_type" "text" DEFAULT 'bike'::"text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    CONSTRAINT "logistics_provider_settings_preferred_vehicle_type_check" CHECK (("preferred_vehicle_type" = ANY (ARRAY['bike'::"text", 'car'::"text", 'van'::"text"]))),
    CONSTRAINT "logistics_provider_settings_provider_check" CHECK (("provider" = ANY (ARRAY['kwik'::"text", 'sendstack'::"text", 'manual'::"text"])))
);


ALTER TABLE "public"."logistics_provider_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."logistics_service_zones" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "zone_name" "text" NOT NULL,
    "city" "text" NOT NULL,
    "polygon_geojson" "jsonb",
    "center_lat" numeric,
    "center_lng" numeric,
    "radius_km" numeric DEFAULT 5,
    "active" boolean DEFAULT true NOT NULL,
    "provider_priority" "text"[] DEFAULT ARRAY['kwik'::"text", 'bolt'::"text", 'sendstack'::"text"] NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."logistics_service_zones" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "conversation_id" "uuid" NOT NULL,
    "sender_id" "uuid" NOT NULL,
    "sender_type" "text" NOT NULL,
    "content" "text" NOT NULL,
    "attachment_url" "text",
    "is_read" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "priority" "text" DEFAULT 'normal'::"text",
    "is_auto_reply" boolean DEFAULT false,
    CONSTRAINT "messages_priority_check" CHECK (("priority" = ANY (ARRAY['normal'::"text", 'high'::"text", 'urgent'::"text"]))),
    CONSTRAINT "messages_sender_type_check" CHECK (("sender_type" = ANY (ARRAY['customer'::"text", 'repair_center'::"text"])))
);


ALTER TABLE "public"."messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."notifications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "title" "text" NOT NULL,
    "message" "text" NOT NULL,
    "type" "text" DEFAULT 'info'::"text" NOT NULL,
    "related_entity_type" "text",
    "related_entity_id" "uuid",
    "is_read" boolean DEFAULT false,
    "read_at" timestamp with time zone,
    "scheduled_for" timestamp with time zone,
    "sent_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"(),
    CONSTRAINT "notifications_type_check" CHECK (("type" = ANY (ARRAY['info'::"text", 'reminder'::"text", 'alert'::"text", 'success'::"text", 'warning'::"text"])))
);


ALTER TABLE "public"."notifications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."overpass_pricing" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "city" "text" NOT NULL,
    "currency" "text" DEFAULT 'NGN'::"text" NOT NULL,
    "base_fare" numeric DEFAULT 800 NOT NULL,
    "per_km" numeric DEFAULT 150 NOT NULL,
    "min_fare" numeric DEFAULT 1000 NOT NULL,
    "bulky_surcharge" numeric DEFAULT 0 NOT NULL,
    "after_hours_surcharge" numeric DEFAULT 300 NOT NULL,
    "after_hours_start" integer DEFAULT 19 NOT NULL,
    "after_hours_end" integer DEFAULT 7 NOT NULL,
    "commission_rate_partner" numeric DEFAULT 0.20 NOT NULL,
    "commission_rate_company" numeric DEFAULT 1.00 NOT NULL,
    "max_radius_km" numeric DEFAULT 7 NOT NULL,
    "offer_timeout_seconds" integer DEFAULT 60 NOT NULL,
    "max_assignment_attempts" integer DEFAULT 4 NOT NULL,
    "active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "rider_share_company" numeric DEFAULT 0.50 NOT NULL,
    "max_unsettled_trips" integer DEFAULT 5 NOT NULL,
    "max_unsettled_amount" numeric DEFAULT 20000 NOT NULL,
    "payout_day" integer DEFAULT 1 NOT NULL,
    "min_withdrawal" numeric DEFAULT 2000 NOT NULL,
    "max_search_radius_km" numeric DEFAULT 58 NOT NULL,
    "preferred_radius_km" numeric DEFAULT 7 NOT NULL
);


ALTER TABLE "public"."overpass_pricing" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."overpass_trips" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "delivery_request_id" "uuid",
    "rider_id" "uuid",
    "trip_type" "text" DEFAULT 'pickup'::"text" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "zone_id" "uuid",
    "pickup_address" "text" NOT NULL,
    "pickup_lat" numeric,
    "pickup_lng" numeric,
    "dropoff_address" "text" NOT NULL,
    "dropoff_lat" numeric,
    "dropoff_lng" numeric,
    "customer_name" "text",
    "customer_phone" "text",
    "distance_km" numeric,
    "fee" numeric,
    "currency" "text" DEFAULT 'NGN'::"text" NOT NULL,
    "commission_rate" numeric,
    "commission_amount" numeric,
    "rider_earning" numeric,
    "pickup_otp" "text",
    "pickup_otp_verified_at" timestamp with time zone,
    "dropoff_otp" "text",
    "dropoff_otp_verified_at" timestamp with time zone,
    "assignment_attempts" integer DEFAULT 0 NOT NULL,
    "assigned_at" timestamp with time zone,
    "accepted_at" timestamp with time zone,
    "picked_up_at" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "cancelled_at" timestamp with time zone,
    "cancel_reason" "text",
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "required_capability" "text" DEFAULT 'gadget'::"text" NOT NULL,
    "quoted_fee" numeric,
    "rate_vehicle_class" "text",
    CONSTRAINT "overpass_trips_required_capability_check" CHECK (("required_capability" = ANY (ARRAY['gadget'::"text", 'bulky'::"text"])))
);


ALTER TABLE "public"."overpass_trips" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."overpass_vehicle_rates" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "city" "text" DEFAULT 'Port Harcourt'::"text" NOT NULL,
    "vehicle_class" "text" NOT NULL,
    "per_km" numeric DEFAULT 150 NOT NULL,
    "base_fare" numeric DEFAULT 800 NOT NULL,
    "min_fare" numeric DEFAULT 1000 NOT NULL,
    "active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "overpass_vehicle_rates_class_check" CHECK (("vehicle_class" = ANY (ARRAY['bike'::"text", 'e_bike'::"text", 'car'::"text", 'suv'::"text", 'van'::"text", 'truck'::"text"]))),
    CONSTRAINT "overpass_vehicle_rates_positive" CHECK ((("per_km" > (0)::numeric) AND ("base_fare" >= (0)::numeric) AND ("min_fare" >= (0)::numeric)))
);


ALTER TABLE "public"."overpass_vehicle_rates" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."partner_agreement_acceptances" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "agreement_version" "text" NOT NULL,
    "accepted_by" "uuid" NOT NULL,
    "accepted_full_name" "text" NOT NULL,
    "accepted_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "ip_address" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."partner_agreement_acceptances" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."password_reset_tokens" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "token" "text" NOT NULL,
    "email" "text" NOT NULL,
    "expires_at" timestamp with time zone NOT NULL,
    "used" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."password_reset_tokens" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."payments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "payment_transaction_id" "text",
    "payment_reference" "text",
    "amount" numeric(10,2) NOT NULL,
    "currency" "text" DEFAULT 'usd'::"text" NOT NULL,
    "payment_type" "public"."payment_type" NOT NULL,
    "payment_status" "public"."payment_status" DEFAULT 'pending'::"public"."payment_status" NOT NULL,
    "app_owner_id" "uuid",
    "commission_rate" numeric(5,4) DEFAULT 0.05,
    "stripe_fee" numeric(10,2),
    "net_amount" numeric(10,2),
    "payment_date" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "webhook_received_at" timestamp with time zone,
    "payment_provider" "text" DEFAULT 'paystack'::"text"
);


ALTER TABLE "public"."payments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."payout_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "key" "text" NOT NULL,
    "value" "jsonb" NOT NULL,
    "updated_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."payout_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."phone_verifications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "phone" "text" NOT NULL,
    "code_hash" "text" NOT NULL,
    "user_id" "uuid",
    "attempts" integer DEFAULT 0 NOT NULL,
    "consumed_at" timestamp with time zone,
    "expires_at" timestamp with time zone NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."phone_verifications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."profiles" (
    "id" "uuid" NOT NULL,
    "full_name" "text",
    "phone" "text",
    "email" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "avatar_url" "text",
    "bio" "text",
    "specialization" "text",
    "is_suspended" boolean DEFAULT false NOT NULL,
    "suspended_at" timestamp with time zone,
    "suspended_by" "uuid",
    "phone_verified_at" timestamp with time zone
);


ALTER TABLE "public"."profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."program_categories" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "slug" "text" NOT NULL,
    "description" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."program_categories" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."programs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "description" "text",
    "category" "text" NOT NULL,
    "duration" "text" NOT NULL,
    "duration_unit" "text" DEFAULT 'months'::"text" NOT NULL,
    "tuition_fee" numeric DEFAULT 0 NOT NULL,
    "registration_fee" numeric DEFAULT 0,
    "is_active" boolean DEFAULT true,
    "max_students" integer,
    "start_date" "date",
    "requirements" "text"[],
    "curriculum" "jsonb",
    "image_url" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "program_code" integer,
    CONSTRAINT "programs_category_check" CHECK (("category" = ANY (ARRAY['software'::"text", 'hardware'::"text"]))),
    CONSTRAINT "programs_duration_unit_check" CHECK (("duration_unit" = ANY (ARRAY['weeks'::"text", 'months'::"text", 'years'::"text"])))
);


ALTER TABLE "public"."programs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."protection_claims" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "plan_id" "uuid" NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "repair_center_id" bigint,
    "reported_fault" "text" NOT NULL,
    "description" "text",
    "evidence_urls" "text"[] DEFAULT '{}'::"text"[],
    "status" "text" DEFAULT 'submitted'::"text" NOT NULL,
    "center_response_notes" "text",
    "center_responded_at" timestamp with time zone,
    "admin_notes" "text",
    "pickup_delivery_id" "uuid",
    "return_delivery_id" "uuid",
    "logistics_cost_paid" numeric DEFAULT 0 NOT NULL,
    "resolved_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."protection_claims" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."protection_ledger" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "plan_id" "uuid",
    "claim_id" "uuid",
    "entry_type" "text" NOT NULL,
    "amount" numeric NOT NULL,
    "period" "text",
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."protection_ledger" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."protection_pricing_tiers" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "min_repair_cost" numeric NOT NULL,
    "max_repair_cost" numeric,
    "flat_fee" numeric,
    "percentage_rate" numeric,
    "fee_cap" numeric,
    "is_active" boolean DEFAULT true NOT NULL,
    "sort_order" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."protection_pricing_tiers" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_center_applications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "email" "text" NOT NULL,
    "full_name" "text" NOT NULL,
    "business_name" "text" NOT NULL,
    "phone" "text" NOT NULL,
    "address" "text" NOT NULL,
    "city" "text" NOT NULL,
    "state" "text" NOT NULL,
    "zip_code" "text" NOT NULL,
    "operating_hours" "text" NOT NULL,
    "specialties" "text" NOT NULL,
    "number_of_staff" integer DEFAULT 0 NOT NULL,
    "years_in_business" integer DEFAULT 0 NOT NULL,
    "cac_name" "text" NOT NULL,
    "cac_number" "text" NOT NULL,
    "tax_id" "text",
    "website" "text",
    "certifications" "text",
    "description" "text",
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "referral_code" "text"
);


ALTER TABLE "public"."repair_center_applications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_center_bank_accounts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "bank_name" "text" NOT NULL,
    "account_number" "text" NOT NULL,
    "account_name" "text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "whitelisted_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "last_updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."repair_center_bank_accounts" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."repair_center_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."repair_center_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."repair_center_id_seq" OWNED BY "public"."Repair Center"."id";



CREATE TABLE IF NOT EXISTS "public"."repair_center_payouts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "payment_id" "uuid" NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "gross_amount" numeric(10,2) NOT NULL,
    "commission_amount" numeric(10,2) NOT NULL,
    "net_amount" numeric(10,2) NOT NULL,
    "currency" "text" DEFAULT 'NGN'::"text" NOT NULL,
    "payout_status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "payout_method" "text",
    "payout_reference" "text",
    "payout_date" timestamp with time zone,
    "settlement_period" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "notes" "text",
    "dispute_status" "public"."dispute_status",
    "dispute_reason" "text",
    "dispute_notes" "text",
    "disputed_at" timestamp with time zone,
    "disputed_by" "uuid",
    "resolved_at" timestamp with time zone,
    "resolved_by" "uuid",
    "resolution_notes" "text"
);


ALTER TABLE "public"."repair_center_payouts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_center_purge_log" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "center_id" bigint NOT NULL,
    "center_name" "text",
    "center_email" "text",
    "purged_by" "uuid",
    "deleted_counts" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."repair_center_purge_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_center_recommendations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "recommended_by_user_id" "uuid",
    "center_name" "text" NOT NULL,
    "location" "text" NOT NULL,
    "contact_info" "text",
    "notes" "text",
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "reviewed_at" timestamp with time zone,
    "reviewed_by" "uuid",
    CONSTRAINT "repair_center_recommendations_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'contacted'::"text", 'converted'::"text", 'declined'::"text"])))
);


ALTER TABLE "public"."repair_center_recommendations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_center_reviews" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "customer_id" "uuid" NOT NULL,
    "rating" integer NOT NULL,
    "review_text" "text",
    "response_text" "text",
    "response_date" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "is_verified" boolean DEFAULT true,
    CONSTRAINT "repair_center_reviews_rating_check" CHECK ((("rating" >= 1) AND ("rating" <= 5)))
);


ALTER TABLE "public"."repair_center_reviews" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_center_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "auto_reply_enabled" boolean DEFAULT true,
    "auto_reply_message" "text" DEFAULT 'Thank you for your message. We are currently unavailable. We will respond as soon as possible during our business hours.'::"text",
    "is_online" boolean DEFAULT false,
    "business_hours" "jsonb" DEFAULT '{"friday": "9:00-18:00", "monday": "9:00-18:00", "sunday": "closed", "tuesday": "9:00-18:00", "saturday": "10:00-16:00", "thursday": "9:00-18:00", "wednesday": "9:00-18:00"}'::"jsonb",
    "last_activity_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."repair_center_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_center_staff" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "role" "text" DEFAULT 'staff'::"text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_by" "uuid",
    "is_owner" boolean DEFAULT false
);


ALTER TABLE "public"."repair_center_staff" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."repair_centers_public" WITH ("security_invoker"='false') AS
 SELECT "id",
    "name",
        CASE
            WHEN (("address" IS NOT NULL) AND ("address" <> ''::"text")) THEN
            CASE
                WHEN (POSITION((','::"text") IN ("address")) > 0) THEN TRIM(BOTH FROM SUBSTRING("address" FROM (POSITION((','::"text") IN ("address")) + 1)))
                ELSE 'Location Available'::"text"
            END
            ELSE 'Location Available'::"text"
        END AS "general_location",
    "hours",
    "specialties",
    "number_of_staff",
    "years_of_experience"
   FROM "public"."Repair Center";


ALTER VIEW "public"."repair_centers_public" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_jobs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "repair_center_id" bigint NOT NULL,
    "customer_name" "text" NOT NULL,
    "customer_email" "text" NOT NULL,
    "customer_phone" "text" NOT NULL,
    "pickup_address" "text" NOT NULL,
    "appliance_type" "text" NOT NULL,
    "appliance_brand" "text",
    "appliance_model" "text",
    "issue_description" "text" NOT NULL,
    "estimated_cost" numeric(10,2),
    "final_cost" numeric(10,2),
    "app_commission" numeric(10,2),
    "job_status" "public"."job_status" DEFAULT 'requested'::"public"."job_status" NOT NULL,
    "pickup_date" timestamp with time zone,
    "completion_date" timestamp with time zone,
    "customer_confirmed" boolean DEFAULT false,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "payment_deadline" timestamp with time zone,
    "deposit_required" boolean DEFAULT false,
    "deposit_amount" numeric(10,2),
    "quoted_cost" numeric,
    "quote_provided_at" timestamp with time zone,
    "quote_notes" "text",
    "quote_response_deadline" timestamp with time zone,
    "quote_expires_at" timestamp with time zone,
    "cost_adjustment_reason" "text",
    "cost_adjustment_approved" boolean,
    "diagnostic_conversation_id" "uuid",
    "ai_diagnosis_summary" "text",
    "ai_confidence_score" numeric,
    "ai_estimated_cost_min" numeric,
    "ai_estimated_cost_max" numeric,
    "diagnostic_attachments" "jsonb",
    "quote_accepted_at" timestamp with time zone,
    "device_returned_confirmed" boolean DEFAULT false,
    "device_returned_confirmed_at" timestamp with time zone,
    "repair_satisfaction_confirmed" boolean DEFAULT false,
    "repair_satisfaction_confirmed_at" timestamp with time zone,
    "satisfaction_rating" integer,
    "satisfaction_feedback" "text",
    "logistics_category" "text",
    "conversation_id" "uuid",
    "inspection_only" boolean DEFAULT false NOT NULL,
    "inspection_findings" "text",
    CONSTRAINT "repair_jobs_logistics_category_check" CHECK (("logistics_category" = ANY (ARRAY['gadget'::"text", 'bulky'::"text"]))),
    CONSTRAINT "repair_jobs_satisfaction_rating_check" CHECK ((("satisfaction_rating" >= 1) AND ("satisfaction_rating" <= 5)))
);


ALTER TABLE "public"."repair_jobs" OWNER TO "postgres";


COMMENT ON COLUMN "public"."repair_jobs"."customer_confirmed" IS 'Legacy field - kept for backward compatibility. True when both device_returned_confirmed and repair_satisfaction_confirmed are true.';



CREATE TABLE IF NOT EXISTS "public"."repair_protection_plans" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "repair_center_id" bigint,
    "device_category" "text" NOT NULL,
    "repair_cost_at_purchase" numeric NOT NULL,
    "fee_amount" numeric NOT NULL,
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "starts_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "expires_at" timestamp with time zone DEFAULT ("now"() + '90 days'::interval) NOT NULL,
    "claims_used" integer DEFAULT 0 NOT NULL,
    "max_claims" integer DEFAULT 2 NOT NULL,
    "accepted_terms_version" "text" DEFAULT 'v1.0'::"text" NOT NULL,
    "payment_reference" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."repair_protection_plans" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."repair_warranties" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "warranty_type" "public"."warranty_type" DEFAULT 'standard'::"public"."warranty_type" NOT NULL,
    "warranty_period_days" integer DEFAULT 30 NOT NULL,
    "warranty_start_date" timestamp with time zone NOT NULL,
    "warranty_end_date" timestamp with time zone NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "claim_count" integer DEFAULT 0 NOT NULL,
    "max_claims" integer DEFAULT 1 NOT NULL,
    "terms_text" "text",
    "covered_issues" "text"[],
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."repair_warranties" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."rider_ledger" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "rider_id" "uuid" NOT NULL,
    "trip_id" "uuid",
    "entry_type" "text" NOT NULL,
    "amount" numeric NOT NULL,
    "currency" "text" DEFAULT 'NGN'::"text" NOT NULL,
    "description" "text",
    "settled" boolean DEFAULT false NOT NULL,
    "settled_at" timestamp with time zone,
    "settled_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "settlement_period" "text"
);


ALTER TABLE "public"."rider_ledger" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."rider_locations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "rider_id" "uuid" NOT NULL,
    "lat" numeric NOT NULL,
    "lng" numeric NOT NULL,
    "accuracy_m" numeric,
    "recorded_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."rider_locations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."rider_payouts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "rider_id" "uuid" NOT NULL,
    "settlement_period" "text" NOT NULL,
    "amount" numeric NOT NULL,
    "currency" "text" DEFAULT 'NGN'::"text" NOT NULL,
    "status" "text" DEFAULT 'requested'::"text" NOT NULL,
    "bank_details" "text",
    "notes" "text",
    "approved_by" "uuid",
    "approved_at" timestamp with time zone,
    "paid_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."rider_payouts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."rider_ratings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "delivery_request_id" "uuid" NOT NULL,
    "repair_job_id" "uuid",
    "provider_name" "text",
    "rating" integer NOT NULL,
    "professionalism" integer,
    "punctuality" integer,
    "comment" "text",
    "created_by" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "rider_ratings_professionalism_check" CHECK ((("professionalism" >= 1) AND ("professionalism" <= 5))),
    CONSTRAINT "rider_ratings_punctuality_check" CHECK ((("punctuality" >= 1) AND ("punctuality" <= 5))),
    CONSTRAINT "rider_ratings_rating_check" CHECK ((("rating" >= 1) AND ("rating" <= 5)))
);


ALTER TABLE "public"."rider_ratings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."riders" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "full_name" "text" NOT NULL,
    "phone" "text" NOT NULL,
    "email" "text",
    "fleet_type" "text" DEFAULT 'partner'::"text" NOT NULL,
    "kyc_status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "kyc_notes" "text",
    "bike_make" "text",
    "plate_number" "text",
    "id_doc_url" "text",
    "bike_photo_url" "text",
    "selfie_url" "text",
    "guarantor_name" "text",
    "guarantor_phone" "text",
    "home_zone_id" "uuid",
    "is_online" boolean DEFAULT false NOT NULL,
    "is_available" boolean DEFAULT true NOT NULL,
    "last_lat" numeric,
    "last_lng" numeric,
    "last_ping_at" timestamp with time zone,
    "average_rating" numeric DEFAULT 0,
    "total_trips" integer DEFAULT 0 NOT NULL,
    "approved_at" timestamp with time zone,
    "approved_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "phone_verified_at" timestamp with time zone,
    "settlement_blocked" boolean DEFAULT false NOT NULL,
    "vehicle_class" "text" DEFAULT 'bike'::"text" NOT NULL,
    "carry_capability" "text" DEFAULT 'gadget'::"text" NOT NULL,
    CONSTRAINT "riders_carry_capability_check" CHECK (("carry_capability" = ANY (ARRAY['gadget'::"text", 'bulky'::"text", 'both'::"text"]))),
    CONSTRAINT "riders_vehicle_class_check" CHECK (("vehicle_class" = ANY (ARRAY['bike'::"text", 'car'::"text", 'suv'::"text", 'van'::"text", 'truck'::"text"])))
);


ALTER TABLE "public"."riders" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."saved_addresses" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "label" "text",
    "address_line" "text" NOT NULL,
    "city" "text" NOT NULL,
    "state" "text" NOT NULL,
    "zip_code" "text" NOT NULL,
    "is_default" boolean DEFAULT false,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."saved_addresses" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."session_enrollments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "session_id" "uuid" NOT NULL,
    "student_id" "uuid" NOT NULL,
    "enrolled_at" timestamp with time zone DEFAULT "now"(),
    "status" "text" DEFAULT 'enrolled'::"text" NOT NULL,
    CONSTRAINT "session_enrollments_status_check" CHECK (("status" = ANY (ARRAY['enrolled'::"text", 'attended'::"text", 'absent'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."session_enrollments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."settings" (
    "key" "text" DEFAULT 'Setting key (e.g. ''global_email'')'::"text" NOT NULL,
    "value" "jsonb" DEFAULT '""'::"jsonb" NOT NULL
);


ALTER TABLE "public"."settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."student_payments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "student_id" "uuid" NOT NULL,
    "program_id" "uuid" NOT NULL,
    "amount" numeric NOT NULL,
    "payment_type" "text" DEFAULT 'tuition'::"text" NOT NULL,
    "payment_method" "text" DEFAULT 'cash'::"text" NOT NULL,
    "payment_reference" "text",
    "notes" "text",
    "payment_date" "date" DEFAULT CURRENT_DATE NOT NULL,
    "recorded_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."student_payments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."student_registrations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "first_name" "text" NOT NULL,
    "last_name" "text" NOT NULL,
    "email" "text" NOT NULL,
    "phone" "text" NOT NULL,
    "date_of_birth" "date",
    "gender" "text",
    "address" "text",
    "city" "text",
    "state" "text",
    "country" "text" DEFAULT 'Nigeria'::"text",
    "program_id" "uuid",
    "education_level" "text",
    "previous_experience" "text",
    "how_heard_about_us" "text",
    "emergency_contact_name" "text",
    "emergency_contact_phone" "text",
    "status" "text" DEFAULT 'pending'::"text",
    "notes" "text",
    "reviewed_by" "uuid",
    "reviewed_at" timestamp with time zone,
    "user_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "preferred_location_id" "uuid",
    "middle_name" "text",
    "is_pwd" "text",
    "alternative_phone" "text",
    "lga" "text",
    "current_income" "text",
    "payment_status" "text" DEFAULT 'unpaid'::"text" NOT NULL,
    "account_created" boolean DEFAULT false NOT NULL,
    "batch_id" "uuid",
    "projected_batch_number" integer,
    "can_attend_weekly" "text",
    "guarantor_full_name" "text",
    "guarantor_address" "text",
    "guarantor_phone" "text",
    "guarantor_email" "text",
    "terms_accepted" boolean DEFAULT false,
    "matriculation_number" "text",
    "payment_plan" "text" DEFAULT 'full'::"text" NOT NULL,
    CONSTRAINT "student_registrations_gender_check" CHECK (("gender" = ANY (ARRAY['male'::"text", 'female'::"text", 'other'::"text"]))),
    CONSTRAINT "student_registrations_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'reviewing'::"text", 'approved'::"text", 'rejected'::"text", 'enrolled'::"text"])))
);


ALTER TABLE "public"."student_registrations" OWNER TO "postgres";


COMMENT ON COLUMN "public"."student_registrations"."payment_plan" IS 'Payment plan: full, 2_installments, 3_installments, office_pay';



CREATE TABLE IF NOT EXISTS "public"."support_ticket_messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "ticket_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "message" "text" NOT NULL,
    "is_staff_response" boolean DEFAULT false NOT NULL,
    "attachments" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."support_ticket_messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."support_tickets" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "subject" "text" NOT NULL,
    "description" "text" NOT NULL,
    "status" "public"."ticket_status" DEFAULT 'open'::"public"."ticket_status" NOT NULL,
    "priority" "public"."ticket_priority" DEFAULT 'medium'::"public"."ticket_priority" NOT NULL,
    "category" "text" NOT NULL,
    "assigned_to" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "resolved_at" timestamp with time zone,
    "closed_at" timestamp with time zone
);


ALTER TABLE "public"."support_tickets" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."teachers" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid",
    "first_name" "text" NOT NULL,
    "last_name" "text" NOT NULL,
    "email" "text" NOT NULL,
    "phone" "text" NOT NULL,
    "specialization" "text" NOT NULL,
    "qualification" "text",
    "experience_years" integer DEFAULT 0,
    "bio" "text",
    "is_active" boolean DEFAULT true,
    "hire_date" "date" DEFAULT CURRENT_DATE,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."teachers" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."training_locations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "code" "text" NOT NULL,
    "address" "text" NOT NULL,
    "city" "text" NOT NULL,
    "state" "text" NOT NULL,
    "latitude" numeric(10,8) NOT NULL,
    "longitude" numeric(11,8) NOT NULL,
    "geofence_radius_meters" integer DEFAULT 100 NOT NULL,
    "phone" "text",
    "email" "text",
    "is_active" boolean DEFAULT true,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "location_code" integer
);


ALTER TABLE "public"."training_locations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."training_sessions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "program_id" "uuid" NOT NULL,
    "location_id" "uuid" NOT NULL,
    "title" "text" NOT NULL,
    "description" "text",
    "session_date" "date" NOT NULL,
    "start_time" time without time zone NOT NULL,
    "end_time" time without time zone NOT NULL,
    "max_attendees" integer DEFAULT 30 NOT NULL,
    "instructor_id" "uuid",
    "is_cancelled" boolean DEFAULT false,
    "cancellation_reason" "text",
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."training_sessions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."trip_offers" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "trip_id" "uuid" NOT NULL,
    "rider_id" "uuid" NOT NULL,
    "attempt_number" integer DEFAULT 1 NOT NULL,
    "status" "text" DEFAULT 'offered'::"text" NOT NULL,
    "distance_to_pickup_km" numeric,
    "offered_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "expires_at" timestamp with time zone DEFAULT ("now"() + '00:01:00'::interval) NOT NULL,
    "responded_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."trip_offers" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_onboarding" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "tour_key" "text" NOT NULL,
    "completed_at" timestamp with time zone,
    "skipped" boolean DEFAULT false NOT NULL,
    "last_step" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."user_onboarding" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."user_roles" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "role" "public"."app_role" NOT NULL
);


ALTER TABLE "public"."user_roles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."warranty_claims" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "warranty_id" "uuid" NOT NULL,
    "repair_job_id" "uuid" NOT NULL,
    "claim_reason" "text" NOT NULL,
    "claim_description" "text",
    "claim_status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "resolution_notes" "text",
    "resolved_at" timestamp with time zone,
    "resolved_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."warranty_claims" OWNER TO "postgres";


ALTER TABLE ONLY "public"."Repair Center" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."repair_center_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."Repair Center"
    ADD CONSTRAINT "Repair Center_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."admin_alert_settings"
    ADD CONSTRAINT "admin_alert_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."analytics_events"
    ADD CONSTRAINT "analytics_events_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."attendance"
    ADD CONSTRAINT "attendance_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."attendance"
    ADD CONSTRAINT "attendance_student_id_program_id_date_key" UNIQUE ("student_id", "program_id", "date");



ALTER TABLE ONLY "public"."blog_agent_runs"
    ADD CONSTRAINT "blog_agent_runs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."blog_posts"
    ADD CONSTRAINT "blog_posts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."blog_posts"
    ADD CONSTRAINT "blog_posts_slug_key" UNIQUE ("slug");



ALTER TABLE ONLY "public"."blog_settings"
    ADD CONSTRAINT "blog_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."blog_topics"
    ADD CONSTRAINT "blog_topics_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."center_activity"
    ADD CONSTRAINT "center_activity_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."center_activity"
    ADD CONSTRAINT "center_activity_user_id_repair_center_id_key" UNIQUE ("user_id", "repair_center_id");



ALTER TABLE ONLY "public"."center_nudges"
    ADD CONSTRAINT "center_nudges_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."center_referral_rewards"
    ADD CONSTRAINT "center_referral_rewards_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."center_referrals"
    ADD CONSTRAINT "center_referrals_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."center_referrals"
    ADD CONSTRAINT "center_referrals_referral_code_key" UNIQUE ("referral_code");



ALTER TABLE ONLY "public"."center_response_clocks"
    ADD CONSTRAINT "center_response_clocks_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."certification_courses"
    ADD CONSTRAINT "certification_courses_certification_id_program_id_key" UNIQUE ("certification_id", "program_id");



ALTER TABLE ONLY "public"."certification_courses"
    ADD CONSTRAINT "certification_courses_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."certifications"
    ADD CONSTRAINT "certifications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."cleanup_logs"
    ADD CONSTRAINT "cleanup_logs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."completion_feedback_notifications"
    ADD CONSTRAINT "completion_feedback_notifications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."course_batches"
    ADD CONSTRAINT "course_batches_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."course_batches"
    ADD CONSTRAINT "course_batches_program_id_location_id_batch_number_key" UNIQUE ("program_id", "location_id", "batch_number");



ALTER TABLE ONLY "public"."course_progress"
    ADD CONSTRAINT "course_progress_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."course_progress"
    ADD CONSTRAINT "course_progress_student_id_program_id_key" UNIQUE ("student_id", "program_id");



ALTER TABLE ONLY "public"."delivery_commissions"
    ADD CONSTRAINT "delivery_commissions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."delivery_condition_photos"
    ADD CONSTRAINT "delivery_condition_photos_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."delivery_requests"
    ADD CONSTRAINT "delivery_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."delivery_status_history"
    ADD CONSTRAINT "delivery_status_history_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."diagnostic_conversations"
    ADD CONSTRAINT "diagnostic_conversations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."diagnostic_messages"
    ADD CONSTRAINT "diagnostic_messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."diagnostic_reports"
    ADD CONSTRAINT "diagnostic_reports_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."email_logs"
    ADD CONSTRAINT "email_logs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."email_notifications"
    ADD CONSTRAINT "email_notifications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."enrollment_payments"
    ADD CONSTRAINT "enrollment_payments_payment_reference_key" UNIQUE ("payment_reference");



ALTER TABLE ONLY "public"."enrollment_payments"
    ADD CONSTRAINT "enrollment_payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."geolocation_checkins"
    ADD CONSTRAINT "geolocation_checkins_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."job_status_history"
    ADD CONSTRAINT "job_status_history_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."location_programs"
    ADD CONSTRAINT "location_programs_location_id_program_id_key" UNIQUE ("location_id", "program_id");



ALTER TABLE ONLY "public"."location_programs"
    ADD CONSTRAINT "location_programs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."logistics_provider_settings"
    ADD CONSTRAINT "logistics_provider_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."logistics_provider_settings"
    ADD CONSTRAINT "logistics_provider_settings_repair_center_id_provider_key" UNIQUE ("repair_center_id", "provider");



ALTER TABLE ONLY "public"."logistics_service_zones"
    ADD CONSTRAINT "logistics_service_zones_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."notifications"
    ADD CONSTRAINT "notifications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."overpass_pricing"
    ADD CONSTRAINT "overpass_pricing_city_key" UNIQUE ("city");



ALTER TABLE ONLY "public"."overpass_pricing"
    ADD CONSTRAINT "overpass_pricing_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."overpass_trips"
    ADD CONSTRAINT "overpass_trips_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."overpass_vehicle_rates"
    ADD CONSTRAINT "overpass_vehicle_rates_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."overpass_vehicle_rates"
    ADD CONSTRAINT "overpass_vehicle_rates_unique" UNIQUE ("city", "vehicle_class");



ALTER TABLE ONLY "public"."partner_agreement_acceptances"
    ADD CONSTRAINT "partner_agreement_acceptances_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."partner_agreement_acceptances"
    ADD CONSTRAINT "partner_agreement_acceptances_repair_center_id_agreement_ve_key" UNIQUE ("repair_center_id", "agreement_version");



ALTER TABLE ONLY "public"."password_reset_tokens"
    ADD CONSTRAINT "password_reset_tokens_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."password_reset_tokens"
    ADD CONSTRAINT "password_reset_tokens_token_key" UNIQUE ("token");



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payout_settings"
    ADD CONSTRAINT "payout_settings_key_key" UNIQUE ("key");



ALTER TABLE ONLY "public"."payout_settings"
    ADD CONSTRAINT "payout_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."phone_verifications"
    ADD CONSTRAINT "phone_verifications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."program_categories"
    ADD CONSTRAINT "program_categories_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."program_categories"
    ADD CONSTRAINT "program_categories_slug_key" UNIQUE ("slug");



ALTER TABLE ONLY "public"."programs"
    ADD CONSTRAINT "programs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."protection_claims"
    ADD CONSTRAINT "protection_claims_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."protection_ledger"
    ADD CONSTRAINT "protection_ledger_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."protection_pricing_tiers"
    ADD CONSTRAINT "protection_pricing_tiers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."push_subscriptions"
    ADD CONSTRAINT "push_subscriptions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."push_subscriptions"
    ADD CONSTRAINT "push_subscriptions_token_key" UNIQUE ("token");



ALTER TABLE ONLY "public"."repair_center_applications"
    ADD CONSTRAINT "repair_center_applications_email_unique" UNIQUE ("email");



ALTER TABLE ONLY "public"."repair_center_applications"
    ADD CONSTRAINT "repair_center_applications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_center_bank_accounts"
    ADD CONSTRAINT "repair_center_bank_accounts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_center_bank_accounts"
    ADD CONSTRAINT "repair_center_bank_accounts_repair_center_id_is_active_key" UNIQUE ("repair_center_id", "is_active");



ALTER TABLE ONLY "public"."Repair Center"
    ADD CONSTRAINT "repair_center_email_unique" UNIQUE ("email");



ALTER TABLE ONLY "public"."repair_center_payouts"
    ADD CONSTRAINT "repair_center_payouts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."Repair Center"
    ADD CONSTRAINT "repair_center_phone_unique" UNIQUE ("phone");



ALTER TABLE ONLY "public"."repair_center_purge_log"
    ADD CONSTRAINT "repair_center_purge_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_center_recommendations"
    ADD CONSTRAINT "repair_center_recommendations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_center_reviews"
    ADD CONSTRAINT "repair_center_reviews_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_center_reviews"
    ADD CONSTRAINT "repair_center_reviews_repair_job_id_customer_id_key" UNIQUE ("repair_job_id", "customer_id");



ALTER TABLE ONLY "public"."repair_center_settings"
    ADD CONSTRAINT "repair_center_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_center_settings"
    ADD CONSTRAINT "repair_center_settings_repair_center_id_key" UNIQUE ("repair_center_id");



ALTER TABLE ONLY "public"."repair_center_staff"
    ADD CONSTRAINT "repair_center_staff_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_center_staff"
    ADD CONSTRAINT "repair_center_staff_user_id_repair_center_id_key" UNIQUE ("user_id", "repair_center_id");



ALTER TABLE ONLY "public"."repair_jobs"
    ADD CONSTRAINT "repair_jobs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_protection_plans"
    ADD CONSTRAINT "repair_protection_plans_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_protection_plans"
    ADD CONSTRAINT "repair_protection_plans_repair_job_id_key" UNIQUE ("repair_job_id");



ALTER TABLE ONLY "public"."repair_warranties"
    ADD CONSTRAINT "repair_warranties_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."repair_warranties"
    ADD CONSTRAINT "repair_warranties_repair_job_id_key" UNIQUE ("repair_job_id");



ALTER TABLE ONLY "public"."rider_ledger"
    ADD CONSTRAINT "rider_ledger_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."rider_locations"
    ADD CONSTRAINT "rider_locations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."rider_payouts"
    ADD CONSTRAINT "rider_payouts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."rider_payouts"
    ADD CONSTRAINT "rider_payouts_rider_id_settlement_period_key" UNIQUE ("rider_id", "settlement_period");



ALTER TABLE ONLY "public"."rider_ratings"
    ADD CONSTRAINT "rider_ratings_delivery_request_id_created_by_key" UNIQUE ("delivery_request_id", "created_by");



ALTER TABLE ONLY "public"."rider_ratings"
    ADD CONSTRAINT "rider_ratings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."riders"
    ADD CONSTRAINT "riders_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."riders"
    ADD CONSTRAINT "riders_user_id_key" UNIQUE ("user_id");



ALTER TABLE ONLY "public"."saved_addresses"
    ADD CONSTRAINT "saved_addresses_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."session_enrollments"
    ADD CONSTRAINT "session_enrollments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."session_enrollments"
    ADD CONSTRAINT "session_enrollments_session_id_student_id_key" UNIQUE ("session_id", "student_id");



ALTER TABLE ONLY "public"."settings"
    ADD CONSTRAINT "settings_key_unique" UNIQUE ("key");



ALTER TABLE ONLY "public"."settings"
    ADD CONSTRAINT "settings_pkey" PRIMARY KEY ("key", "value");



ALTER TABLE ONLY "public"."student_payments"
    ADD CONSTRAINT "student_payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."student_registrations"
    ADD CONSTRAINT "student_registrations_matriculation_number_key" UNIQUE ("matriculation_number");



ALTER TABLE ONLY "public"."student_registrations"
    ADD CONSTRAINT "student_registrations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."support_ticket_messages"
    ADD CONSTRAINT "support_ticket_messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."support_tickets"
    ADD CONSTRAINT "support_tickets_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."teachers"
    ADD CONSTRAINT "teachers_email_key" UNIQUE ("email");



ALTER TABLE ONLY "public"."teachers"
    ADD CONSTRAINT "teachers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."training_locations"
    ADD CONSTRAINT "training_locations_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."training_locations"
    ADD CONSTRAINT "training_locations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."training_sessions"
    ADD CONSTRAINT "training_sessions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."trip_offers"
    ADD CONSTRAINT "trip_offers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."delivery_commissions"
    ADD CONSTRAINT "unique_delivery_commission" UNIQUE ("delivery_request_id");



ALTER TABLE ONLY "public"."user_onboarding"
    ADD CONSTRAINT "user_onboarding_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."user_onboarding"
    ADD CONSTRAINT "user_onboarding_user_id_tour_key_key" UNIQUE ("user_id", "tour_key");



ALTER TABLE ONLY "public"."user_roles"
    ADD CONSTRAINT "user_roles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."user_roles"
    ADD CONSTRAINT "user_roles_user_id_role_key" UNIQUE ("user_id", "role");



ALTER TABLE ONLY "public"."warranty_claims"
    ADD CONSTRAINT "warranty_claims_pkey" PRIMARY KEY ("id");



CREATE INDEX "blog_posts_category_idx" ON "public"."blog_posts" USING "btree" ("category");



CREATE INDEX "blog_posts_status_published_idx" ON "public"."blog_posts" USING "btree" ("status", "published_at" DESC);



CREATE UNIQUE INDEX "center_response_clocks_one_running" ON "public"."center_response_clocks" USING "btree" ("request_key") WHERE ("status" = 'running'::"text");



CREATE INDEX "idx_analytics_events_created_at" ON "public"."analytics_events" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_analytics_events_name" ON "public"."analytics_events" USING "btree" ("event_name");



CREATE INDEX "idx_analytics_events_name_created" ON "public"."analytics_events" USING "btree" ("event_name", "created_at" DESC);



CREATE INDEX "idx_analytics_events_path" ON "public"."analytics_events" USING "btree" ("path");



CREATE INDEX "idx_analytics_events_session" ON "public"."analytics_events" USING "btree" ("session_id");



CREATE INDEX "idx_analytics_events_user" ON "public"."analytics_events" USING "btree" ("user_id", "created_at" DESC);



CREATE INDEX "idx_bank_accounts_active" ON "public"."repair_center_bank_accounts" USING "btree" ("repair_center_id", "is_active") WHERE ("is_active" = true);



CREATE INDEX "idx_bank_accounts_repair_center" ON "public"."repair_center_bank_accounts" USING "btree" ("repair_center_id");



CREATE INDEX "idx_center_activity_center" ON "public"."center_activity" USING "btree" ("repair_center_id", "last_seen_at" DESC);



CREATE INDEX "idx_center_nudges_center_sent" ON "public"."center_nudges" USING "btree" ("repair_center_id", "sent_at" DESC);



CREATE INDEX "idx_center_nudges_job" ON "public"."center_nudges" USING "btree" ("repair_job_id", "reason");



CREATE INDEX "idx_center_response_clocks_conversation" ON "public"."center_response_clocks" USING "btree" ("conversation_id");



CREATE INDEX "idx_center_response_clocks_expiry" ON "public"."center_response_clocks" USING "btree" ("expires_at") WHERE ("status" = 'running'::"text");



CREATE INDEX "idx_conversations_customer" ON "public"."conversations" USING "btree" ("customer_id");



CREATE INDEX "idx_conversations_customer_id" ON "public"."conversations" USING "btree" ("customer_id");



CREATE INDEX "idx_conversations_diagnostic_id" ON "public"."conversations" USING "btree" ("diagnostic_conversation_id");



CREATE INDEX "idx_conversations_repair_center" ON "public"."conversations" USING "btree" ("repair_center_id");



CREATE INDEX "idx_conversations_repair_center_id" ON "public"."conversations" USING "btree" ("repair_center_id");



CREATE INDEX "idx_conversations_repair_job" ON "public"."conversations" USING "btree" ("repair_job_id");



CREATE INDEX "idx_delivery_commissions_repair_job" ON "public"."delivery_commissions" USING "btree" ("repair_job_id");



CREATE INDEX "idx_delivery_commissions_status" ON "public"."delivery_commissions" USING "btree" ("status");



CREATE INDEX "idx_delivery_requests_payment_status" ON "public"."delivery_requests" USING "btree" ("cash_payment_status");



CREATE INDEX "idx_delivery_requests_provider_order" ON "public"."delivery_requests" USING "btree" ("provider_order_id");



CREATE INDEX "idx_delivery_requests_repair_job" ON "public"."delivery_requests" USING "btree" ("repair_job_id");



CREATE INDEX "idx_delivery_requests_status" ON "public"."delivery_requests" USING "btree" ("delivery_status");



CREATE INDEX "idx_delivery_status_history_request" ON "public"."delivery_status_history" USING "btree" ("delivery_request_id");



CREATE INDEX "idx_diagnostic_conversations_user_id" ON "public"."diagnostic_conversations" USING "btree" ("user_id");



CREATE INDEX "idx_diagnostic_messages_conversation_id" ON "public"."diagnostic_messages" USING "btree" ("conversation_id");



CREATE INDEX "idx_diagnostic_reports_conversation_id" ON "public"."diagnostic_reports" USING "btree" ("conversation_id");



CREATE INDEX "idx_diagnostic_reports_user_id" ON "public"."diagnostic_reports" USING "btree" ("user_id");



CREATE INDEX "idx_email_logs_created_at" ON "public"."email_logs" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_email_logs_recipient" ON "public"."email_logs" USING "btree" ("recipient_email");



CREATE INDEX "idx_email_logs_status" ON "public"."email_logs" USING "btree" ("status");



CREATE INDEX "idx_enrollment_payments_registration_id" ON "public"."enrollment_payments" USING "btree" ("registration_id");



CREATE INDEX "idx_enrollment_payments_status" ON "public"."enrollment_payments" USING "btree" ("status");



CREATE INDEX "idx_location_programs_location" ON "public"."location_programs" USING "btree" ("location_id");



CREATE INDEX "idx_location_programs_program" ON "public"."location_programs" USING "btree" ("program_id");



CREATE INDEX "idx_logistics_provider_center" ON "public"."logistics_provider_settings" USING "btree" ("repair_center_id");



CREATE INDEX "idx_messages_conversation" ON "public"."messages" USING "btree" ("conversation_id");



CREATE INDEX "idx_messages_conversation_id" ON "public"."messages" USING "btree" ("conversation_id");



CREATE INDEX "idx_messages_created_at" ON "public"."messages" USING "btree" ("created_at");



CREATE INDEX "idx_messages_is_read" ON "public"."messages" USING "btree" ("is_read");



CREATE INDEX "idx_overpass_trips_dispatch_queue" ON "public"."overpass_trips" USING "btree" ("status", "rider_id", "created_at") WHERE (("rider_id" IS NULL) AND ("status" = ANY (ARRAY['pending'::"text", 'searching'::"text"])));



CREATE INDEX "idx_overpass_trips_job" ON "public"."overpass_trips" USING "btree" ("repair_job_id");



CREATE INDEX "idx_overpass_trips_live_job_type" ON "public"."overpass_trips" USING "btree" ("repair_job_id", "trip_type", "created_at" DESC) WHERE ("status" <> ALL (ARRAY['completed'::"text", 'cancelled'::"text"]));



CREATE INDEX "idx_overpass_trips_rider" ON "public"."overpass_trips" USING "btree" ("rider_id");



CREATE INDEX "idx_overpass_trips_status" ON "public"."overpass_trips" USING "btree" ("status");



CREATE INDEX "idx_password_reset_tokens_token" ON "public"."password_reset_tokens" USING "btree" ("token");



CREATE INDEX "idx_password_reset_tokens_user_id" ON "public"."password_reset_tokens" USING "btree" ("user_id");



CREATE INDEX "idx_payments_reference" ON "public"."payments" USING "btree" ("payment_reference");



CREATE INDEX "idx_payments_transaction" ON "public"."payments" USING "btree" ("payment_transaction_id");



CREATE INDEX "idx_payouts_payment_id" ON "public"."repair_center_payouts" USING "btree" ("payment_id");



CREATE INDEX "idx_payouts_repair_center" ON "public"."repair_center_payouts" USING "btree" ("repair_center_id");



CREATE INDEX "idx_payouts_settlement_period" ON "public"."repair_center_payouts" USING "btree" ("settlement_period");



CREATE INDEX "idx_payouts_status" ON "public"."repair_center_payouts" USING "btree" ("payout_status");



CREATE INDEX "idx_phone_verifications_phone" ON "public"."phone_verifications" USING "btree" ("phone", "created_at" DESC);



CREATE INDEX "idx_push_subscriptions_user" ON "public"."push_subscriptions" USING "btree" ("user_id");



CREATE INDEX "idx_recommendations_status" ON "public"."repair_center_recommendations" USING "btree" ("status");



CREATE INDEX "idx_recommendations_user" ON "public"."repair_center_recommendations" USING "btree" ("recommended_by_user_id");



CREATE INDEX "idx_repair_center_applications_email" ON "public"."repair_center_applications" USING "btree" ("email");



CREATE INDEX "idx_repair_center_applications_status" ON "public"."repair_center_applications" USING "btree" ("status");



CREATE INDEX "idx_repair_center_deleted_at" ON "public"."Repair Center" USING "btree" ("deleted_at") WHERE ("deleted_at" IS NOT NULL);



CREATE INDEX "idx_repair_center_purge_log_center" ON "public"."repair_center_purge_log" USING "btree" ("center_id");



CREATE INDEX "idx_repair_center_staff_user_center" ON "public"."repair_center_staff" USING "btree" ("user_id", "repair_center_id", "is_active");



CREATE INDEX "idx_repair_center_status" ON "public"."Repair Center" USING "btree" ("status");



CREATE INDEX "idx_repair_jobs_center_status" ON "public"."repair_jobs" USING "btree" ("repair_center_id", "job_status");



CREATE INDEX "idx_repair_jobs_conversation_id" ON "public"."repair_jobs" USING "btree" ("conversation_id");



CREATE INDEX "idx_repair_jobs_diagnostic_conversation" ON "public"."repair_jobs" USING "btree" ("diagnostic_conversation_id") WHERE ("diagnostic_conversation_id" IS NOT NULL);



CREATE INDEX "idx_repair_jobs_payment_deadline" ON "public"."repair_jobs" USING "btree" ("payment_deadline");



CREATE INDEX "idx_repair_jobs_user_center" ON "public"."repair_jobs" USING "btree" ("user_id", "repair_center_id", "job_status");



CREATE INDEX "idx_repair_jobs_user_status" ON "public"."repair_jobs" USING "btree" ("user_id", "job_status");



CREATE INDEX "idx_reviews_center" ON "public"."repair_center_reviews" USING "btree" ("repair_center_id", "created_at");



CREATE INDEX "idx_reviews_job" ON "public"."repair_center_reviews" USING "btree" ("repair_job_id");



CREATE INDEX "idx_rider_ledger_rider" ON "public"."rider_ledger" USING "btree" ("rider_id", "settled");



CREATE INDEX "idx_rider_locations_rider" ON "public"."rider_locations" USING "btree" ("rider_id", "recorded_at" DESC);



CREATE INDEX "idx_riders_online" ON "public"."riders" USING "btree" ("is_online", "is_available", "kyc_status");



CREATE INDEX "idx_riders_zone" ON "public"."riders" USING "btree" ("home_zone_id");



CREATE INDEX "idx_saved_addresses_is_default" ON "public"."saved_addresses" USING "btree" ("user_id", "is_default") WHERE ("is_default" = true);



CREATE INDEX "idx_saved_addresses_user_id" ON "public"."saved_addresses" USING "btree" ("user_id");



CREATE INDEX "idx_student_registrations_matriculation" ON "public"."student_registrations" USING "btree" ("matriculation_number");



CREATE INDEX "idx_student_registrations_payment_status" ON "public"."student_registrations" USING "btree" ("payment_status");



CREATE INDEX "idx_student_registrations_user_id" ON "public"."student_registrations" USING "btree" ("user_id");



CREATE INDEX "idx_support_ticket_messages_ticket_id" ON "public"."support_ticket_messages" USING "btree" ("ticket_id");



CREATE INDEX "idx_support_tickets_status" ON "public"."support_tickets" USING "btree" ("status");



CREATE INDEX "idx_support_tickets_user_id" ON "public"."support_tickets" USING "btree" ("user_id");



CREATE INDEX "idx_trip_offers_rider_status" ON "public"."trip_offers" USING "btree" ("rider_id", "status");



CREATE INDEX "idx_trip_offers_trip" ON "public"."trip_offers" USING "btree" ("trip_id");



CREATE UNIQUE INDEX "repair_center_applications_email_pending_unique" ON "public"."repair_center_applications" USING "btree" ("email") WHERE ("status" = 'pending'::"text");



CREATE UNIQUE INDEX "trip_offers_one_live_offer_per_trip" ON "public"."trip_offers" USING "btree" ("trip_id") WHERE ("status" = 'offered'::"text");



CREATE OR REPLACE TRIGGER "calculate_delivery_commission_trigger" AFTER INSERT OR UPDATE OF "actual_cost" ON "public"."delivery_requests" FOR EACH ROW WHEN ((("new"."actual_cost" IS NOT NULL) AND ("new"."actual_cost" > (0)::numeric))) EXECUTE FUNCTION "public"."calculate_and_store_delivery_commission"();



CREATE OR REPLACE TRIGGER "calculate_repair_job_commission" BEFORE UPDATE ON "public"."repair_jobs" FOR EACH ROW EXECUTE FUNCTION "public"."calculate_app_commission"();



CREATE OR REPLACE TRIGGER "create_warranty_after_payment" AFTER UPDATE ON "public"."payments" FOR EACH ROW WHEN (("old"."payment_status" IS DISTINCT FROM "new"."payment_status")) EXECUTE FUNCTION "public"."create_warranty_on_payment"();



CREATE OR REPLACE TRIGGER "notify_on_conversation_message" AFTER INSERT ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "public"."notify_conversation_message"();



CREATE OR REPLACE TRIGGER "notify_on_repair_job_change" AFTER UPDATE ON "public"."repair_jobs" FOR EACH ROW EXECUTE FUNCTION "public"."notify_repair_job_change"();



CREATE OR REPLACE TRIGGER "notify_on_support_ticket_message" AFTER INSERT ON "public"."support_ticket_messages" FOR EACH ROW EXECUTE FUNCTION "public"."notify_support_ticket_message"();



CREATE OR REPLACE TRIGGER "prevent_self_privilege_escalation_trigger" BEFORE UPDATE ON "public"."repair_center_staff" FOR EACH ROW EXECUTE FUNCTION "public"."prevent_self_privilege_escalation"();



CREATE OR REPLACE TRIGGER "push_on_notification_insert" AFTER INSERT ON "public"."notifications" FOR EACH ROW EXECUTE FUNCTION "public"."dispatch_push_for_notification"();



CREATE OR REPLACE TRIGGER "touch_conversation_on_message_insert" AFTER INSERT ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "public"."touch_conversation_on_message"();



CREATE OR REPLACE TRIGGER "track_repair_job_status_changes" AFTER UPDATE ON "public"."repair_jobs" FOR EACH ROW EXECUTE FUNCTION "public"."track_job_status_change"();



CREATE OR REPLACE TRIGGER "trg_assign_student_role" AFTER UPDATE OF "user_id" ON "public"."student_registrations" FOR EACH ROW EXECUTE FUNCTION "public"."assign_student_role"();



CREATE OR REPLACE TRIGGER "trigger_assign_student_to_batch" BEFORE UPDATE ON "public"."student_registrations" FOR EACH ROW EXECUTE FUNCTION "public"."assign_student_to_batch"();



CREATE OR REPLACE TRIGGER "trigger_set_payment_deadline" BEFORE UPDATE ON "public"."repair_jobs" FOR EACH ROW EXECUTE FUNCTION "public"."set_payment_deadline"();



CREATE OR REPLACE TRIGGER "update_admin_alert_settings_updated_at" BEFORE UPDATE ON "public"."admin_alert_settings" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_attendance_updated_at" BEFORE UPDATE ON "public"."attendance" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_bank_accounts_updated_at" BEFORE UPDATE ON "public"."repair_center_bank_accounts" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_blog_agent_runs_updated_at" BEFORE UPDATE ON "public"."blog_agent_runs" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_blog_posts_updated_at" BEFORE UPDATE ON "public"."blog_posts" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_blog_settings_updated_at" BEFORE UPDATE ON "public"."blog_settings" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_blog_topics_updated_at" BEFORE UPDATE ON "public"."blog_topics" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_center_activity_updated_at" BEFORE UPDATE ON "public"."center_activity" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_center_nudges_updated_at" BEFORE UPDATE ON "public"."center_nudges" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_center_response_clocks_updated_at" BEFORE UPDATE ON "public"."center_response_clocks" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_commission_status_trigger" AFTER UPDATE OF "cash_payment_status" ON "public"."delivery_requests" FOR EACH ROW WHEN (("new"."cash_payment_status" IS DISTINCT FROM "old"."cash_payment_status")) EXECUTE FUNCTION "public"."update_delivery_commission_status"();



CREATE OR REPLACE TRIGGER "update_conversations_updated_at" BEFORE UPDATE ON "public"."conversations" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_course_batches_updated_at" BEFORE UPDATE ON "public"."course_batches" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_course_progress_updated_at" BEFORE UPDATE ON "public"."course_progress" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_delivery_commissions_updated_at" BEFORE UPDATE ON "public"."delivery_commissions" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_delivery_requests_updated_at" BEFORE UPDATE ON "public"."delivery_requests" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_diagnostic_conversations_updated_at" BEFORE UPDATE ON "public"."diagnostic_conversations" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_email_logs_updated_at" BEFORE UPDATE ON "public"."email_logs" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_logistics_provider_settings_updated_at" BEFORE UPDATE ON "public"."logistics_provider_settings" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_logistics_service_zones_updated_at" BEFORE UPDATE ON "public"."logistics_service_zones" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_overpass_pricing_updated_at" BEFORE UPDATE ON "public"."overpass_pricing" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_overpass_trips_updated_at" BEFORE UPDATE ON "public"."overpass_trips" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_overpass_vehicle_rates_updated_at" BEFORE UPDATE ON "public"."overpass_vehicle_rates" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_payments_updated_at" BEFORE UPDATE ON "public"."payments" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_payout_settings_updated_at" BEFORE UPDATE ON "public"."payout_settings" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_phone_verifications_updated_at" BEFORE UPDATE ON "public"."phone_verifications" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_profiles_updated_at" BEFORE UPDATE ON "public"."profiles" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_programs_updated_at" BEFORE UPDATE ON "public"."programs" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_protection_claims_updated_at" BEFORE UPDATE ON "public"."protection_claims" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_protection_pricing_tiers_updated_at" BEFORE UPDATE ON "public"."protection_pricing_tiers" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_push_subscriptions_updated_at" BEFORE UPDATE ON "public"."push_subscriptions" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_quote_deadline" BEFORE UPDATE ON "public"."repair_jobs" FOR EACH ROW EXECUTE FUNCTION "public"."set_quote_deadline"();



CREATE OR REPLACE TRIGGER "update_rating_trigger" AFTER INSERT OR DELETE OR UPDATE ON "public"."repair_center_reviews" FOR EACH ROW EXECUTE FUNCTION "public"."update_repair_center_rating"();



CREATE OR REPLACE TRIGGER "update_repair_center_applications_updated_at" BEFORE UPDATE ON "public"."repair_center_applications" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_repair_center_payouts_updated_at" BEFORE UPDATE ON "public"."repair_center_payouts" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_repair_center_settings_updated_at" BEFORE UPDATE ON "public"."repair_center_settings" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_repair_center_staff_updated_at" BEFORE UPDATE ON "public"."repair_center_staff" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_repair_jobs_updated_at" BEFORE UPDATE ON "public"."repair_jobs" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_repair_protection_plans_updated_at" BEFORE UPDATE ON "public"."repair_protection_plans" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_repair_warranties_updated_at" BEFORE UPDATE ON "public"."repair_warranties" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_rider_ledger_updated_at" BEFORE UPDATE ON "public"."rider_ledger" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_rider_payouts_updated_at" BEFORE UPDATE ON "public"."rider_payouts" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_riders_updated_at" BEFORE UPDATE ON "public"."riders" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_saved_addresses_updated_at" BEFORE UPDATE ON "public"."saved_addresses" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_student_payments_updated_at" BEFORE UPDATE ON "public"."student_payments" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_student_registrations_updated_at" BEFORE UPDATE ON "public"."student_registrations" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_support_tickets_updated_at" BEFORE UPDATE ON "public"."support_tickets" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_teachers_updated_at" BEFORE UPDATE ON "public"."teachers" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_training_locations_updated_at" BEFORE UPDATE ON "public"."training_locations" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_training_sessions_updated_at" BEFORE UPDATE ON "public"."training_sessions" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_trip_offers_updated_at" BEFORE UPDATE ON "public"."trip_offers" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_user_onboarding_updated_at" BEFORE UPDATE ON "public"."user_onboarding" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



CREATE OR REPLACE TRIGGER "update_warranty_claims_updated_at" BEFORE UPDATE ON "public"."warranty_claims" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at_column"();



ALTER TABLE ONLY "public"."Repair Center"
    ADD CONSTRAINT "Repair Center_deleted_by_fkey" FOREIGN KEY ("deleted_by") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."attendance"
    ADD CONSTRAINT "attendance_program_id_fkey" FOREIGN KEY ("program_id") REFERENCES "public"."programs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."attendance"
    ADD CONSTRAINT "attendance_student_id_fkey" FOREIGN KEY ("student_id") REFERENCES "public"."student_registrations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."center_referral_rewards"
    ADD CONSTRAINT "center_referral_rewards_center_id_fkey" FOREIGN KEY ("center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."center_referral_rewards"
    ADD CONSTRAINT "center_referral_rewards_referral_id_fkey" FOREIGN KEY ("referral_id") REFERENCES "public"."center_referrals"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."center_referrals"
    ADD CONSTRAINT "center_referrals_referred_center_id_fkey" FOREIGN KEY ("referred_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."center_referrals"
    ADD CONSTRAINT "center_referrals_referring_center_id_fkey" FOREIGN KEY ("referring_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."certification_courses"
    ADD CONSTRAINT "certification_courses_certification_id_fkey" FOREIGN KEY ("certification_id") REFERENCES "public"."certifications"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."certification_courses"
    ADD CONSTRAINT "certification_courses_program_id_fkey" FOREIGN KEY ("program_id") REFERENCES "public"."programs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."completion_feedback_notifications"
    ADD CONSTRAINT "completion_feedback_notifications_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_diagnostic_conversation_id_fkey" FOREIGN KEY ("diagnostic_conversation_id") REFERENCES "public"."diagnostic_conversations"("id");



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."course_batches"
    ADD CONSTRAINT "course_batches_location_id_fkey" FOREIGN KEY ("location_id") REFERENCES "public"."training_locations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."course_batches"
    ADD CONSTRAINT "course_batches_program_id_fkey" FOREIGN KEY ("program_id") REFERENCES "public"."programs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."course_progress"
    ADD CONSTRAINT "course_progress_program_id_fkey" FOREIGN KEY ("program_id") REFERENCES "public"."programs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."course_progress"
    ADD CONSTRAINT "course_progress_student_id_fkey" FOREIGN KEY ("student_id") REFERENCES "public"."student_registrations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."delivery_commissions"
    ADD CONSTRAINT "delivery_commissions_delivery_request_id_fkey" FOREIGN KEY ("delivery_request_id") REFERENCES "public"."delivery_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."delivery_commissions"
    ADD CONSTRAINT "delivery_commissions_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."delivery_condition_photos"
    ADD CONSTRAINT "delivery_condition_photos_delivery_request_id_fkey" FOREIGN KEY ("delivery_request_id") REFERENCES "public"."delivery_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."delivery_condition_photos"
    ADD CONSTRAINT "delivery_condition_photos_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."delivery_requests"
    ADD CONSTRAINT "delivery_requests_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."delivery_status_history"
    ADD CONSTRAINT "delivery_status_history_delivery_request_id_fkey" FOREIGN KEY ("delivery_request_id") REFERENCES "public"."delivery_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."diagnostic_conversations"
    ADD CONSTRAINT "diagnostic_conversations_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."diagnostic_messages"
    ADD CONSTRAINT "diagnostic_messages_conversation_id_fkey" FOREIGN KEY ("conversation_id") REFERENCES "public"."diagnostic_conversations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."diagnostic_reports"
    ADD CONSTRAINT "diagnostic_reports_conversation_id_fkey" FOREIGN KEY ("conversation_id") REFERENCES "public"."diagnostic_conversations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."diagnostic_reports"
    ADD CONSTRAINT "diagnostic_reports_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."email_notifications"
    ADD CONSTRAINT "email_notifications_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."enrollment_payments"
    ADD CONSTRAINT "enrollment_payments_registration_id_fkey" FOREIGN KEY ("registration_id") REFERENCES "public"."student_registrations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."geolocation_checkins"
    ADD CONSTRAINT "geolocation_checkins_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "public"."training_sessions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."geolocation_checkins"
    ADD CONSTRAINT "geolocation_checkins_student_id_fkey" FOREIGN KEY ("student_id") REFERENCES "public"."student_registrations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."job_status_history"
    ADD CONSTRAINT "job_status_history_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id");



ALTER TABLE ONLY "public"."location_programs"
    ADD CONSTRAINT "location_programs_location_id_fkey" FOREIGN KEY ("location_id") REFERENCES "public"."training_locations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."location_programs"
    ADD CONSTRAINT "location_programs_program_id_fkey" FOREIGN KEY ("program_id") REFERENCES "public"."programs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."logistics_provider_settings"
    ADD CONSTRAINT "logistics_provider_settings_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_conversation_id_fkey" FOREIGN KEY ("conversation_id") REFERENCES "public"."conversations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."overpass_trips"
    ADD CONSTRAINT "overpass_trips_delivery_request_id_fkey" FOREIGN KEY ("delivery_request_id") REFERENCES "public"."delivery_requests"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."overpass_trips"
    ADD CONSTRAINT "overpass_trips_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."overpass_trips"
    ADD CONSTRAINT "overpass_trips_rider_id_fkey" FOREIGN KEY ("rider_id") REFERENCES "public"."riders"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."overpass_trips"
    ADD CONSTRAINT "overpass_trips_zone_id_fkey" FOREIGN KEY ("zone_id") REFERENCES "public"."logistics_service_zones"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."partner_agreement_acceptances"
    ADD CONSTRAINT "partner_agreement_acceptances_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id");



ALTER TABLE ONLY "public"."payout_settings"
    ADD CONSTRAINT "payout_settings_updated_by_fkey" FOREIGN KEY ("updated_by") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."protection_claims"
    ADD CONSTRAINT "protection_claims_plan_id_fkey" FOREIGN KEY ("plan_id") REFERENCES "public"."repair_protection_plans"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."protection_claims"
    ADD CONSTRAINT "protection_claims_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id");



ALTER TABLE ONLY "public"."protection_claims"
    ADD CONSTRAINT "protection_claims_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."protection_ledger"
    ADD CONSTRAINT "protection_ledger_claim_id_fkey" FOREIGN KEY ("claim_id") REFERENCES "public"."protection_claims"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."protection_ledger"
    ADD CONSTRAINT "protection_ledger_plan_id_fkey" FOREIGN KEY ("plan_id") REFERENCES "public"."repair_protection_plans"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."repair_center_bank_accounts"
    ADD CONSTRAINT "repair_center_bank_accounts_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_center_payouts"
    ADD CONSTRAINT "repair_center_payouts_disputed_by_fkey" FOREIGN KEY ("disputed_by") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."repair_center_payouts"
    ADD CONSTRAINT "repair_center_payouts_payment_id_fkey" FOREIGN KEY ("payment_id") REFERENCES "public"."payments"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_center_payouts"
    ADD CONSTRAINT "repair_center_payouts_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_center_payouts"
    ADD CONSTRAINT "repair_center_payouts_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_center_payouts"
    ADD CONSTRAINT "repair_center_payouts_resolved_by_fkey" FOREIGN KEY ("resolved_by") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."repair_center_recommendations"
    ADD CONSTRAINT "repair_center_recommendations_recommended_by_user_id_fkey" FOREIGN KEY ("recommended_by_user_id") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."repair_center_recommendations"
    ADD CONSTRAINT "repair_center_recommendations_reviewed_by_fkey" FOREIGN KEY ("reviewed_by") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."repair_center_reviews"
    ADD CONSTRAINT "repair_center_reviews_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_center_reviews"
    ADD CONSTRAINT "repair_center_reviews_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_center_settings"
    ADD CONSTRAINT "repair_center_settings_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_center_staff"
    ADD CONSTRAINT "repair_center_staff_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."repair_center_staff"
    ADD CONSTRAINT "repair_center_staff_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_jobs"
    ADD CONSTRAINT "repair_jobs_conversation_id_fkey" FOREIGN KEY ("conversation_id") REFERENCES "public"."conversations"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."repair_jobs"
    ADD CONSTRAINT "repair_jobs_diagnostic_conversation_id_fkey" FOREIGN KEY ("diagnostic_conversation_id") REFERENCES "public"."diagnostic_conversations"("id");



ALTER TABLE ONLY "public"."repair_jobs"
    ADD CONSTRAINT "repair_jobs_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id");



ALTER TABLE ONLY "public"."repair_protection_plans"
    ADD CONSTRAINT "repair_protection_plans_repair_center_id_fkey" FOREIGN KEY ("repair_center_id") REFERENCES "public"."Repair Center"("id");



ALTER TABLE ONLY "public"."repair_protection_plans"
    ADD CONSTRAINT "repair_protection_plans_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."repair_warranties"
    ADD CONSTRAINT "repair_warranties_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."rider_ledger"
    ADD CONSTRAINT "rider_ledger_rider_id_fkey" FOREIGN KEY ("rider_id") REFERENCES "public"."riders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."rider_ledger"
    ADD CONSTRAINT "rider_ledger_trip_id_fkey" FOREIGN KEY ("trip_id") REFERENCES "public"."overpass_trips"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."rider_locations"
    ADD CONSTRAINT "rider_locations_rider_id_fkey" FOREIGN KEY ("rider_id") REFERENCES "public"."riders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."rider_payouts"
    ADD CONSTRAINT "rider_payouts_rider_id_fkey" FOREIGN KEY ("rider_id") REFERENCES "public"."riders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."rider_ratings"
    ADD CONSTRAINT "rider_ratings_delivery_request_id_fkey" FOREIGN KEY ("delivery_request_id") REFERENCES "public"."delivery_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."rider_ratings"
    ADD CONSTRAINT "rider_ratings_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."riders"
    ADD CONSTRAINT "riders_home_zone_id_fkey" FOREIGN KEY ("home_zone_id") REFERENCES "public"."logistics_service_zones"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."saved_addresses"
    ADD CONSTRAINT "saved_addresses_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."session_enrollments"
    ADD CONSTRAINT "session_enrollments_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "public"."training_sessions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."session_enrollments"
    ADD CONSTRAINT "session_enrollments_student_id_fkey" FOREIGN KEY ("student_id") REFERENCES "public"."student_registrations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."student_payments"
    ADD CONSTRAINT "student_payments_program_id_fkey" FOREIGN KEY ("program_id") REFERENCES "public"."programs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."student_payments"
    ADD CONSTRAINT "student_payments_recorded_by_fkey" FOREIGN KEY ("recorded_by") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."student_payments"
    ADD CONSTRAINT "student_payments_student_id_fkey" FOREIGN KEY ("student_id") REFERENCES "public"."student_registrations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."student_registrations"
    ADD CONSTRAINT "student_registrations_batch_id_fkey" FOREIGN KEY ("batch_id") REFERENCES "public"."course_batches"("id");



ALTER TABLE ONLY "public"."student_registrations"
    ADD CONSTRAINT "student_registrations_preferred_location_id_fkey" FOREIGN KEY ("preferred_location_id") REFERENCES "public"."training_locations"("id");



ALTER TABLE ONLY "public"."student_registrations"
    ADD CONSTRAINT "student_registrations_program_id_fkey" FOREIGN KEY ("program_id") REFERENCES "public"."programs"("id");



ALTER TABLE ONLY "public"."support_ticket_messages"
    ADD CONSTRAINT "support_ticket_messages_ticket_id_fkey" FOREIGN KEY ("ticket_id") REFERENCES "public"."support_tickets"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."teachers"
    ADD CONSTRAINT "teachers_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."training_sessions"
    ADD CONSTRAINT "training_sessions_instructor_id_fkey" FOREIGN KEY ("instructor_id") REFERENCES "public"."teachers"("id");



ALTER TABLE ONLY "public"."training_sessions"
    ADD CONSTRAINT "training_sessions_location_id_fkey" FOREIGN KEY ("location_id") REFERENCES "public"."training_locations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."training_sessions"
    ADD CONSTRAINT "training_sessions_program_id_fkey" FOREIGN KEY ("program_id") REFERENCES "public"."programs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."trip_offers"
    ADD CONSTRAINT "trip_offers_rider_id_fkey" FOREIGN KEY ("rider_id") REFERENCES "public"."riders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."trip_offers"
    ADD CONSTRAINT "trip_offers_trip_id_fkey" FOREIGN KEY ("trip_id") REFERENCES "public"."overpass_trips"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."user_roles"
    ADD CONSTRAINT "user_roles_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."warranty_claims"
    ADD CONSTRAINT "warranty_claims_repair_job_id_fkey" FOREIGN KEY ("repair_job_id") REFERENCES "public"."repair_jobs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."warranty_claims"
    ADD CONSTRAINT "warranty_claims_warranty_id_fkey" FOREIGN KEY ("warranty_id") REFERENCES "public"."repair_warranties"("id") ON DELETE CASCADE;



CREATE POLICY "Accountants can record payments" ON "public"."student_payments" FOR INSERT WITH CHECK ("public"."has_role"("auth"."uid"(), 'accountant'::"public"."app_role"));



CREATE POLICY "Accountants can update enrollment payments" ON "public"."enrollment_payments" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'accountant'::"public"."app_role"));



CREATE POLICY "Accountants can update registration payment status" ON "public"."student_registrations" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'accountant'::"public"."app_role"));



CREATE POLICY "Accountants can view enrollment payments" ON "public"."enrollment_payments" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'accountant'::"public"."app_role"));



CREATE POLICY "Accountants can view locations" ON "public"."training_locations" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'accountant'::"public"."app_role"));



CREATE POLICY "Accountants can view programs" ON "public"."programs" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'accountant'::"public"."app_role"));



CREATE POLICY "Accountants can view student payments" ON "public"."student_payments" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'accountant'::"public"."app_role"));



CREATE POLICY "Accountants can view student registrations" ON "public"."student_registrations" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'accountant'::"public"."app_role"));



CREATE POLICY "Admins and teachers can manage checkins" ON "public"."geolocation_checkins" USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role")));



CREATE POLICY "Admins and teachers can manage sessions" ON "public"."training_sessions" USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role")));



CREATE POLICY "Admins can create messages" ON "public"."support_ticket_messages" FOR INSERT WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can create programs" ON "public"."programs" FOR INSERT WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can delete attendance" ON "public"."attendance" FOR DELETE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can delete categories" ON "public"."program_categories" FOR DELETE USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can delete certification courses" ON "public"."certification_courses" FOR DELETE USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can delete certifications" ON "public"."certifications" FOR DELETE USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can delete location_programs" ON "public"."location_programs" FOR DELETE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can delete payments" ON "public"."payments" FOR DELETE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can delete programs" ON "public"."programs" FOR DELETE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can delete repair centers" ON "public"."Repair Center" FOR DELETE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can delete settings" ON "public"."settings" FOR DELETE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can insert categories" ON "public"."program_categories" FOR INSERT WITH CHECK (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can insert certification courses" ON "public"."certification_courses" FOR INSERT WITH CHECK (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can insert certifications" ON "public"."certifications" FOR INSERT WITH CHECK (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can insert location_programs" ON "public"."location_programs" FOR INSERT WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can insert profiles" ON "public"."profiles" FOR INSERT WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can insert settings" ON "public"."settings" FOR INSERT TO "authenticated" WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can insert staff" ON "public"."repair_center_staff" FOR INSERT TO "authenticated" WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all deliveries" ON "public"."delivery_requests" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all delivery commissions" ON "public"."delivery_commissions" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all enrollment payments" ON "public"."enrollment_payments" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all enrollments" ON "public"."session_enrollments" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all notifications" ON "public"."notifications" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all payouts" ON "public"."repair_center_payouts" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all referrals" ON "public"."center_referrals" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all rewards" ON "public"."center_referral_rewards" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage all settings" ON "public"."logistics_provider_settings" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage batches" ON "public"."course_batches" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage claims" ON "public"."warranty_claims" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage delivery history" ON "public"."delivery_status_history" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage locations" ON "public"."training_locations" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage payments" ON "public"."student_payments" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage payout settings" ON "public"."payout_settings" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage progress" ON "public"."course_progress" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage repair centers" ON "public"."Repair Center" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage teachers" ON "public"."teachers" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can manage warranties" ON "public"."repair_warranties" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can read settings" ON "public"."settings" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can update all tickets" ON "public"."support_tickets" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can update categories" ON "public"."program_categories" FOR UPDATE USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can update certification courses" ON "public"."certification_courses" FOR UPDATE USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can update certifications" ON "public"."certifications" FOR UPDATE USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can update location_programs" ON "public"."location_programs" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can update payments" ON "public"."payments" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can update programs" ON "public"."programs" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can update recommendations" ON "public"."repair_center_recommendations" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can update registrations" ON "public"."student_registrations" FOR UPDATE USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can update repair center applications" ON "public"."repair_center_applications" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can update settings" ON "public"."settings" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all conversations" ON "public"."conversations" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all conversations" ON "public"."diagnostic_conversations" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all diagnostic messages" ON "public"."diagnostic_messages" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all messages" ON "public"."messages" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all messages" ON "public"."support_ticket_messages" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all notifications" ON "public"."completion_feedback_notifications" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all payments" ON "public"."payments" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all profiles" ON "public"."profiles" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all programs" ON "public"."programs" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all recommendations" ON "public"."repair_center_recommendations" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all registrations" ON "public"."student_registrations" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all repair center applications" ON "public"."repair_center_applications" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all repair center data including deleted" ON "public"."Repair Center" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all reports" ON "public"."diagnostic_reports" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view all tickets" ON "public"."support_tickets" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view cleanup logs" ON "public"."cleanup_logs" FOR SELECT USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins can view email logs" ON "public"."email_logs" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins can view purge log" ON "public"."repair_center_purge_log" FOR SELECT TO "authenticated" USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins delete posts" ON "public"."blog_posts" FOR DELETE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins delete riders" ON "public"."riders" FOR DELETE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage all accounts" ON "public"."repair_center_bank_accounts" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage all staff" ON "public"."repair_center_staff" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage claims" ON "public"."protection_claims" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage ledger" ON "public"."rider_ledger" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage payouts" ON "public"."rider_payouts" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage plans" ON "public"."repair_protection_plans" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage posts" ON "public"."blog_posts" FOR INSERT TO "authenticated" WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage pricing" ON "public"."overpass_pricing" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage roles" ON "public"."user_roles" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage tiers" ON "public"."protection_pricing_tiers" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage topics" ON "public"."blog_topics" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins manage vehicle rates" ON "public"."overpass_vehicle_rates" TO "authenticated" USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."is_super_admin"("auth"."uid"()))) WITH CHECK (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."is_super_admin"("auth"."uid"())));



CREATE POLICY "Admins read agent runs" ON "public"."blog_agent_runs" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins update alert settings" ON "public"."admin_alert_settings" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins update blog settings" ON "public"."blog_settings" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins update posts" ON "public"."blog_posts" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view alert settings" ON "public"."admin_alert_settings" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view all acceptances" ON "public"."partner_agreement_acceptances" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view all claims" ON "public"."protection_claims" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view all condition photos" ON "public"."delivery_condition_photos" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view all plans" ON "public"."repair_protection_plans" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view all ratings" ON "public"."rider_ratings" FOR SELECT TO "authenticated" USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Admins view all response clocks" ON "public"."center_response_clocks" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view center activity" ON "public"."center_activity" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view ledger" ON "public"."protection_ledger" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Admins view nudges" ON "public"."center_nudges" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Allow anonymous quick application submissions" ON "public"."Repair Center" FOR INSERT TO "anon" WITH CHECK (("status" = 'pending'::"text"));



CREATE POLICY "Allow anonymous quick application submissions" ON "public"."repair_center_applications" FOR INSERT TO "anon" WITH CHECK (("status" = 'pending'::"text"));



CREATE POLICY "Allow authenticated quick application submissions" ON "public"."Repair Center" FOR INSERT TO "authenticated" WITH CHECK (("status" = 'pending'::"text"));



CREATE POLICY "Allow authenticated quick application submissions" ON "public"."repair_center_applications" FOR INSERT TO "authenticated" WITH CHECK (("status" = 'pending'::"text"));



CREATE POLICY "Anyone can insert analytics events" ON "public"."analytics_events" FOR INSERT TO "authenticated", "anon" WITH CHECK (true);



CREATE POLICY "Anyone can read active vehicle rates" ON "public"."overpass_vehicle_rates" FOR SELECT USING ((("active" = true) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."is_super_admin"("auth"."uid"())));



CREATE POLICY "Anyone can read verified reviews" ON "public"."repair_center_reviews" FOR SELECT TO "authenticated" USING (("is_verified" IS TRUE));



CREATE POLICY "Anyone can submit pending recommendations" ON "public"."repair_center_recommendations" FOR INSERT TO "authenticated", "anon" WITH CHECK ((("status" = 'pending'::"text") AND ("reviewed_at" IS NULL) AND ("reviewed_by" IS NULL) AND (("recommended_by_user_id" IS NULL) OR ("recommended_by_user_id" = "auth"."uid"()))));



CREATE POLICY "Anyone can view active categories" ON "public"."program_categories" FOR SELECT USING (true);



CREATE POLICY "Anyone can view active certification courses" ON "public"."certification_courses" FOR SELECT TO "authenticated", "anon" USING ((EXISTS ( SELECT 1
   FROM "public"."certifications" "c"
  WHERE (("c"."id" = "certification_courses"."certification_id") AND ("c"."is_active" IS TRUE)))));



CREATE POLICY "Anyone can view active certifications" ON "public"."certifications" FOR SELECT TO "authenticated", "anon" USING (("is_active" IS TRUE));



CREATE POLICY "Anyone can view active location programs" ON "public"."location_programs" FOR SELECT TO "authenticated", "anon" USING (("is_active" IS TRUE));



CREATE POLICY "Anyone can view active locations" ON "public"."training_locations" FOR SELECT USING (("is_active" = true));



CREATE POLICY "Anyone can view active programs" ON "public"."programs" FOR SELECT USING (("is_active" = true));



CREATE POLICY "Anyone can view active zones" ON "public"."logistics_service_zones" FOR SELECT USING ((("active" = true) OR "public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")));



CREATE POLICY "Anyone can view open batches" ON "public"."course_batches" FOR SELECT TO "authenticated", "anon" USING (("status" = 'open'::"text"));



CREATE POLICY "Anyone signed in can read active tiers" ON "public"."protection_pricing_tiers" FOR SELECT TO "authenticated" USING (("is_active" IS TRUE));



CREATE POLICY "Anyone signed in can read blog settings" ON "public"."blog_settings" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "Assigned center staff can view condition photos" ON "public"."delivery_condition_photos" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "delivery_condition_photos"."repair_job_id") AND "public"."is_staff_at_center"("auth"."uid"(), "rj"."repair_center_id")))));



CREATE POLICY "Assigned center staff can view rating" ON "public"."rider_ratings" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "rider_ratings"."repair_job_id") AND "public"."is_staff_at_center"("auth"."uid"(), "rj"."repair_center_id")))));



CREATE POLICY "Assigned rider staff admin update trips" ON "public"."overpass_trips" FOR UPDATE TO "authenticated" USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR ("rider_id" = "public"."get_rider_id"("auth"."uid"())) OR (EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "overpass_trips"."repair_job_id") AND "public"."is_staff_at_center"("auth"."uid"(), "rj"."repair_center_id"))))));



CREATE POLICY "Authenticated admins can delete repair jobs" ON "public"."repair_jobs" FOR DELETE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Authenticated admins can update all repair jobs" ON "public"."repair_jobs" FOR UPDATE TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Authenticated admins can view all repair jobs" ON "public"."repair_jobs" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"));



CREATE POLICY "Authenticated can view active teachers" ON "public"."teachers" FOR SELECT TO "authenticated" USING (("is_active" = true));



CREATE POLICY "Authenticated repair center staff can update jobs for their cen" ON "public"."repair_jobs" FOR UPDATE USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id")) WITH CHECK ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Authenticated repair center staff can view jobs for their cente" ON "public"."repair_jobs" FOR SELECT USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Authenticated users can create their own repair jobs" ON "public"."repair_jobs" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Authenticated users can insert status history" ON "public"."job_status_history" FOR INSERT WITH CHECK (("auth"."uid"() IS NOT NULL));



CREATE POLICY "Authenticated users can update their own repair jobs" ON "public"."repair_jobs" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Authenticated users can view scheduled sessions" ON "public"."training_sessions" FOR SELECT TO "authenticated" USING (("is_cancelled" IS NOT TRUE));



CREATE POLICY "Authenticated users can view their own repair jobs" ON "public"."repair_jobs" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Block all public access to repair jobs" ON "public"."repair_jobs" AS RESTRICTIVE TO "anon" USING (false);



CREATE POLICY "Block public read of applications" ON "public"."repair_center_applications" FOR SELECT USING (false);



CREATE POLICY "Center owners can create bank account" ON "public"."repair_center_bank_accounts" FOR INSERT WITH CHECK ((("auth"."uid"() IS NOT NULL) AND "public"."user_is_center_owner"("auth"."uid"(), "repair_center_id") AND (NOT (EXISTS ( SELECT 1
   FROM "public"."repair_center_bank_accounts" "ba"
  WHERE (("ba"."repair_center_id" = "repair_center_bank_accounts"."repair_center_id") AND ("ba"."is_active" = true)))))));



CREATE POLICY "Center owners can update bank account" ON "public"."repair_center_bank_accounts" FOR UPDATE USING ((("auth"."uid"() IS NOT NULL) AND "public"."user_is_center_owner"("auth"."uid"(), "repair_center_id") AND (("last_updated_at" <= ("now"() - '14 days'::interval)) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")))) WITH CHECK ((("auth"."uid"() IS NOT NULL) AND "public"."user_is_center_owner"("auth"."uid"(), "repair_center_id")));



CREATE POLICY "Center owners can view bank accounts" ON "public"."repair_center_bank_accounts" FOR SELECT USING ((("auth"."uid"() IS NOT NULL) AND "public"."user_is_center_owner"("auth"."uid"(), "repair_center_id")));



CREATE POLICY "Center owners can view payment details" ON "public"."payments" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rcs"."repair_center_id" = "rj"."repair_center_id")))
  WHERE (("rj"."id" = "payments"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_owner" = true) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Center staff can insert condition photos" ON "public"."delivery_condition_photos" FOR INSERT TO "authenticated" WITH CHECK ((("uploaded_by" = "auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "delivery_condition_photos"."repair_job_id") AND "public"."is_staff_at_center"("auth"."uid"(), "rj"."repair_center_id"))))));



CREATE POLICY "Center staff record acceptance" ON "public"."partner_agreement_acceptances" FOR INSERT TO "authenticated" WITH CHECK (("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id") AND ("accepted_by" = "auth"."uid"())));



CREATE POLICY "Center staff respond to center claims" ON "public"."protection_claims" FOR UPDATE TO "authenticated" USING ((("repair_center_id" IS NOT NULL) AND "public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"))) WITH CHECK ((("repair_center_id" IS NOT NULL) AND "public"."is_staff_at_center"("auth"."uid"(), "repair_center_id")));



CREATE POLICY "Center staff view center claims" ON "public"."protection_claims" FOR SELECT TO "authenticated" USING ((("repair_center_id" IS NOT NULL) AND "public"."is_staff_at_center"("auth"."uid"(), "repair_center_id")));



CREATE POLICY "Center staff view center plans" ON "public"."repair_protection_plans" FOR SELECT TO "authenticated" USING ((("repair_center_id" IS NOT NULL) AND "public"."is_staff_at_center"("auth"."uid"(), "repair_center_id")));



CREATE POLICY "Center staff view own acceptances" ON "public"."partner_agreement_acceptances" FOR SELECT TO "authenticated" USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Centers can create referrals" ON "public"."center_referrals" FOR INSERT TO "authenticated" WITH CHECK ("public"."is_staff_at_center"("auth"."uid"(), "referring_center_id"));



CREATE POLICY "Centers can view own referrals" ON "public"."center_referrals" FOR SELECT TO "authenticated" USING ("public"."is_staff_at_center"("auth"."uid"(), "referring_center_id"));



CREATE POLICY "Centers can view own rewards" ON "public"."center_referral_rewards" FOR SELECT TO "authenticated" USING ("public"."is_staff_at_center"("auth"."uid"(), "center_id"));



CREATE POLICY "Centers respond to reviews" ON "public"."repair_center_reviews" FOR UPDATE TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."repair_center_staff"
  WHERE (("repair_center_staff"."user_id" = "auth"."uid"()) AND ("repair_center_staff"."repair_center_id" = "repair_center_reviews"."repair_center_id"))))) WITH CHECK (("response_text" IS NOT NULL));



CREATE POLICY "Centre staff view their clocks" ON "public"."center_response_clocks" FOR SELECT TO "authenticated" USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Customer can insert own condition photos" ON "public"."delivery_condition_photos" FOR INSERT TO "authenticated" WITH CHECK ((("uploaded_by" = "auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "delivery_condition_photos"."repair_job_id") AND ("rj"."user_id" = "auth"."uid"()))))));



CREATE POLICY "Customer can view own condition photos" ON "public"."delivery_condition_photos" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "delivery_condition_photos"."repair_job_id") AND ("rj"."user_id" = "auth"."uid"())))));



CREATE POLICY "Customers can create claims" ON "public"."warranty_claims" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "warranty_claims"."repair_job_id") AND ("rj"."user_id" = "auth"."uid"())))));



CREATE POLICY "Customers can create conversations" ON "public"."conversations" FOR INSERT WITH CHECK (("auth"."uid"() = "customer_id"));



CREATE POLICY "Customers can create payments for their jobs" ON "public"."payments" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "payments"."repair_job_id") AND ("rj"."user_id" = "auth"."uid"())))));



CREATE POLICY "Customers can view contact info for their job centers" ON "public"."Repair Center" FOR SELECT USING ((("deleted_at" IS NULL) AND (EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."repair_center_id" = "Repair Center"."id") AND ("rj"."user_id" = "auth"."uid"()) AND ("rj"."job_status" = ANY (ARRAY['requested'::"public"."job_status", 'pickup_scheduled'::"public"."job_status", 'picked_up'::"public"."job_status", 'in_repair'::"public"."job_status", 'repair_completed'::"public"."job_status", 'ready_for_return'::"public"."job_status", 'returned'::"public"."job_status", 'completed'::"public"."job_status"])))))));



CREATE POLICY "Customers can view own deliveries" ON "public"."delivery_requests" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs"
  WHERE (("repair_jobs"."id" = "delivery_requests"."repair_job_id") AND ("repair_jobs"."user_id" = "auth"."uid"())))));



CREATE POLICY "Customers can view settings for their conversations" ON "public"."repair_center_settings" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."conversations" "c"
  WHERE (("c"."repair_center_id" = "repair_center_settings"."repair_center_id") AND ("c"."customer_id" = "auth"."uid"())))));



CREATE POLICY "Customers can view their claims" ON "public"."warranty_claims" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "warranty_claims"."repair_job_id") AND ("rj"."user_id" = "auth"."uid"())))));



CREATE POLICY "Customers can view their own conversations" ON "public"."conversations" FOR SELECT USING (("auth"."uid"() = "customer_id"));



CREATE POLICY "Customers can view their own payments" ON "public"."payments" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "payments"."repair_job_id") AND ("rj"."user_id" = "auth"."uid"())))));



CREATE POLICY "Customers can view their warranties" ON "public"."repair_warranties" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "repair_warranties"."repair_job_id") AND ("rj"."user_id" = "auth"."uid"())))));



CREATE POLICY "Customers create own claims" ON "public"."protection_claims" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Customers create reviews for completed jobs" ON "public"."repair_center_reviews" FOR INSERT TO "authenticated" WITH CHECK ((("customer_id" = "auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."repair_jobs"
  WHERE (("repair_jobs"."id" = "repair_center_reviews"."repair_job_id") AND ("repair_jobs"."user_id" = "auth"."uid"()) AND ("repair_jobs"."job_status" = 'completed'::"public"."job_status"))))));



CREATE POLICY "Customers update own reviews" ON "public"."repair_center_reviews" FOR UPDATE TO "authenticated" USING (("customer_id" = "auth"."uid"())) WITH CHECK (("customer_id" = "auth"."uid"()));



CREATE POLICY "Customers view own claims" ON "public"."protection_claims" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Customers view own plans" ON "public"."repair_protection_plans" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Customers view their own response clocks" ON "public"."center_response_clocks" FOR SELECT TO "authenticated" USING (("customer_id" = "auth"."uid"()));



CREATE POLICY "No direct client inserts allowed" ON "public"."email_logs" FOR INSERT TO "authenticated" WITH CHECK (false);



CREATE POLICY "Offered riders view trip" ON "public"."overpass_trips" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."trip_offers" "o"
  WHERE (("o"."trip_id" = "overpass_trips"."id") AND ("o"."rider_id" = "public"."get_rider_id"("auth"."uid"()))))));



CREATE POLICY "Owner can insert rating" ON "public"."rider_ratings" FOR INSERT TO "authenticated" WITH CHECK ((("created_by" = "auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "rider_ratings"."repair_job_id") AND ("rj"."user_id" = "auth"."uid"()))))));



CREATE POLICY "Owner can view own rating" ON "public"."rider_ratings" FOR SELECT TO "authenticated" USING (("created_by" = "auth"."uid"()));



CREATE POLICY "Public can submit pending registrations" ON "public"."student_registrations" FOR INSERT TO "authenticated", "anon" WITH CHECK ((("status" = 'pending'::"text") AND ("payment_status" = 'unpaid'::"text") AND ("account_created" IS FALSE) AND ("reviewed_by" IS NULL) AND ("reviewed_at" IS NULL) AND ("batch_id" IS NULL) AND ("projected_batch_number" IS NULL) AND ("matriculation_number" IS NULL) AND (("user_id" IS NULL) OR ("user_id" = "auth"."uid"()))));



CREATE POLICY "Published posts are public" ON "public"."blog_posts" FOR SELECT USING ((("status" = 'published'::"text") OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



ALTER TABLE "public"."Repair Center" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "Repair center staff can create their settings" ON "public"."repair_center_settings" FOR INSERT WITH CHECK ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Repair center staff can update their settings" ON "public"."repair_center_settings" FOR UPDATE USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id")) WITH CHECK ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Repair center staff can view their center conversations" ON "public"."conversations" FOR SELECT USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Repair center staff can view their delivery commissions" ON "public"."delivery_commissions" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rj"."repair_center_id" = "rcs"."repair_center_id")))
  WHERE (("rj"."id" = "delivery_commissions"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Repair center staff can view their notifications" ON "public"."completion_feedback_notifications" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rcs"."repair_center_id" = "rj"."repair_center_id")))
  WHERE (("rj"."id" = "completion_feedback_notifications"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Repair center staff can view their settings" ON "public"."repair_center_settings" FOR SELECT USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Repair centers can update their info with restrictions" ON "public"."Repair Center" FOR UPDATE USING (("public"."is_staff_at_center"("auth"."uid"(), "id") AND ("deleted_at" IS NULL))) WITH CHECK (("public"."is_staff_at_center"("auth"."uid"(), "id") AND ("deleted_at" IS NULL) AND ((("address" IS DISTINCT FROM "public"."get_repair_center_address"("id")) AND (("address_updated_at" IS NULL) OR ("address_updated_at" <= ("now"() - '30 days'::interval)))) OR (NOT ("address" IS DISTINCT FROM "public"."get_repair_center_address"("id"))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role"))));



CREATE POLICY "Repair centers can view their own payouts" ON "public"."repair_center_payouts" FOR SELECT USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Repair centers manage own settings" ON "public"."logistics_provider_settings" USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id")) WITH CHECK ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Repair centers view own settings" ON "public"."logistics_provider_settings" FOR SELECT USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Riders and admins view locations" ON "public"."rider_locations" FOR SELECT TO "authenticated" USING ((("rider_id" = "public"."get_rider_id"("auth"."uid"())) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Riders can view active pricing" ON "public"."overpass_pricing" FOR SELECT TO "authenticated" USING ((("active" IS TRUE) AND ("public"."get_rider_id"("auth"."uid"()) IS NOT NULL)));



CREATE POLICY "Riders create own profile" ON "public"."riders" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "Riders insert own location" ON "public"."rider_locations" FOR INSERT TO "authenticated" WITH CHECK (("rider_id" = "public"."get_rider_id"("auth"."uid"())));



CREATE POLICY "Riders request their own payouts" ON "public"."rider_payouts" FOR INSERT TO "authenticated" WITH CHECK (("rider_id" = "public"."get_rider_id"("auth"."uid"())));



CREATE POLICY "Riders respond to own offers" ON "public"."trip_offers" FOR UPDATE TO "authenticated" USING ((("rider_id" = "public"."get_rider_id"("auth"."uid"())) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Riders update own profile" ON "public"."riders" FOR UPDATE TO "authenticated" USING ((("user_id" = "auth"."uid"()) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Riders view own ledger" ON "public"."rider_ledger" FOR SELECT TO "authenticated" USING ((("rider_id" = "public"."get_rider_id"("auth"."uid"())) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Riders view own offers" ON "public"."trip_offers" FOR SELECT TO "authenticated" USING ((("rider_id" = "public"."get_rider_id"("auth"."uid"())) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Riders view own profile" ON "public"."riders" FOR SELECT TO "authenticated" USING ((("user_id" = "auth"."uid"()) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Riders view their own payouts" ON "public"."rider_payouts" FOR SELECT TO "authenticated" USING ((("rider_id" = "public"."get_rider_id"("auth"."uid"())) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Service role manages phone verifications" ON "public"."phone_verifications" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Staff and admins create trips" ON "public"."overpass_trips" FOR INSERT TO "authenticated" WITH CHECK (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR (EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "overpass_trips"."repair_job_id") AND "public"."is_staff_at_center"("auth"."uid"(), "rj"."repair_center_id"))))));



CREATE POLICY "Staff can create deliveries" ON "public"."delivery_requests" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rj"."repair_center_id" = "rcs"."repair_center_id")))
  WHERE (("rj"."id" = "delivery_requests"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Staff can only view same center staff" ON "public"."repair_center_staff" FOR SELECT USING (("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id") OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Staff can update center claims" ON "public"."warranty_claims" FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rcs"."repair_center_id" = "rj"."repair_center_id")))
  WHERE (("rj"."id" = "warranty_claims"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Staff can update deliveries" ON "public"."delivery_requests" FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rj"."repair_center_id" = "rcs"."repair_center_id")))
  WHERE (("rj"."id" = "delivery_requests"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Staff can verify payment exists" ON "public"."payments" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rcs"."repair_center_id" = "rj"."repair_center_id")))
  WHERE (("rj"."id" = "payments"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true) AND ("rcs"."is_owner" = false)))));



CREATE POLICY "Staff can view center claims" ON "public"."warranty_claims" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rcs"."repair_center_id" = "rj"."repair_center_id")))
  WHERE (("rj"."id" = "warranty_claims"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Staff can view center deliveries" ON "public"."delivery_requests" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rj"."repair_center_id" = "rcs"."repair_center_id")))
  WHERE (("rj"."id" = "delivery_requests"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Staff can view center warranties" ON "public"."repair_warranties" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM ("public"."repair_jobs" "rj"
     JOIN "public"."repair_center_staff" "rcs" ON (("rcs"."repair_center_id" = "rj"."repair_center_id")))
  WHERE (("rj"."id" = "repair_warranties"."repair_job_id") AND ("rcs"."user_id" = "auth"."uid"()) AND ("rcs"."is_active" = true)))));



CREATE POLICY "Staff can view payout settings" ON "public"."payout_settings" FOR SELECT USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR (EXISTS ( SELECT 1
   FROM "public"."repair_center_staff"
  WHERE (("repair_center_staff"."user_id" = "auth"."uid"()) AND ("repair_center_staff"."is_active" = true))))));



CREATE POLICY "Staff can view their active center" ON "public"."Repair Center" FOR SELECT USING (("public"."is_staff_at_center"("auth"."uid"(), "id") AND ("deleted_at" IS NULL)));



CREATE POLICY "Staff view own center activity" ON "public"."center_activity" FOR SELECT TO "authenticated" USING ("public"."is_staff_at_center"("auth"."uid"(), "repair_center_id"));



CREATE POLICY "Students can create their own checkins" ON "public"."geolocation_checkins" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."student_registrations" "sr"
  WHERE (("sr"."id" = "geolocation_checkins"."student_id") AND ("sr"."user_id" = "auth"."uid"())))));



CREATE POLICY "Students can enroll themselves" ON "public"."session_enrollments" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."student_registrations" "sr"
  WHERE (("sr"."id" = "session_enrollments"."student_id") AND ("sr"."user_id" = "auth"."uid"())))));



CREATE POLICY "Students can view their enrollments" ON "public"."session_enrollments" FOR SELECT USING (((EXISTS ( SELECT 1
   FROM "public"."student_registrations" "sr"
  WHERE (("sr"."id" = "session_enrollments"."student_id") AND ("sr"."user_id" = "auth"."uid"())))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role")));



CREATE POLICY "Students can view their own checkins" ON "public"."geolocation_checkins" FOR SELECT USING (((EXISTS ( SELECT 1
   FROM "public"."student_registrations" "sr"
  WHERE (("sr"."id" = "geolocation_checkins"."student_id") AND ("sr"."user_id" = "auth"."uid"())))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role")));



CREATE POLICY "Students can view their progress" ON "public"."course_progress" FOR SELECT USING (((EXISTS ( SELECT 1
   FROM "public"."student_registrations" "sr"
  WHERE (("sr"."id" = "course_progress"."student_id") AND ("sr"."user_id" = "auth"."uid"())))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role")));



CREATE POLICY "Super admins can view analytics" ON "public"."analytics_events" FOR SELECT TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role"));



CREATE POLICY "Super admins manage zones" ON "public"."logistics_service_zones" TO "authenticated" USING ("public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role")) WITH CHECK ("public"."has_role"("auth"."uid"(), 'super_admin'::"public"."app_role"));



CREATE POLICY "Teachers can create attendance" ON "public"."attendance" FOR INSERT WITH CHECK (("public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Teachers can update attendance" ON "public"."attendance" FOR UPDATE USING (("public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Teachers can view active teachers" ON "public"."teachers" FOR SELECT USING (("public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role") AND ("is_active" = true)));



CREATE POLICY "Teachers can view attendance" ON "public"."attendance" FOR SELECT USING (("public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role") OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Teachers can view payments" ON "public"."student_payments" FOR SELECT USING ("public"."has_role"("auth"."uid"(), 'teacher'::"public"."app_role"));



CREATE POLICY "Trip visibility" ON "public"."overpass_trips" FOR SELECT TO "authenticated" USING (("public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role") OR ("rider_id" = "public"."get_rider_id"("auth"."uid"())) OR (EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."id" = "overpass_trips"."repair_job_id") AND (("rj"."user_id" = "auth"."uid"()) OR "public"."is_staff_at_center"("auth"."uid"(), "rj"."repair_center_id")))))));



CREATE POLICY "Users can create messages in their tickets" ON "public"."support_ticket_messages" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."support_tickets"
  WHERE (("support_tickets"."id" = "support_ticket_messages"."ticket_id") AND ("support_tickets"."user_id" = "auth"."uid"())))));



CREATE POLICY "Users can create own conversation messages" ON "public"."diagnostic_messages" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."diagnostic_conversations" "dc"
  WHERE (("dc"."id" = "diagnostic_messages"."conversation_id") AND ("dc"."user_id" = "auth"."uid"())))));



CREATE POLICY "Users can create own diagnostic conversations" ON "public"."diagnostic_conversations" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can create own reports" ON "public"."diagnostic_reports" FOR INSERT TO "authenticated" WITH CHECK ((("auth"."uid"() = "user_id") AND (EXISTS ( SELECT 1
   FROM "public"."diagnostic_conversations" "dc"
  WHERE (("dc"."id" = "diagnostic_reports"."conversation_id") AND ("dc"."user_id" = "auth"."uid"()))))));



CREATE POLICY "Users can create tickets" ON "public"."support_tickets" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can delete own addresses" ON "public"."saved_addresses" FOR DELETE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can insert own addresses" ON "public"."saved_addresses" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can insert own enrollment payments" ON "public"."enrollment_payments" FOR INSERT TO "authenticated" WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."student_registrations" "sr"
  WHERE (("sr"."id" = "enrollment_payments"."registration_id") AND ("sr"."user_id" = "auth"."uid"())))));



CREATE POLICY "Users can send messages in their conversations" ON "public"."messages" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."conversations" "c"
  WHERE (("c"."id" = "messages"."conversation_id") AND ((("c"."customer_id" = "auth"."uid"()) AND ("messages"."sender_type" = 'customer'::"text")) OR ("public"."is_staff_at_center"("auth"."uid"(), "c"."repair_center_id") AND ("messages"."sender_type" = 'repair_center'::"text")))))));



CREATE POLICY "Users can update own addresses" ON "public"."saved_addresses" FOR UPDATE USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can update own diagnostic conversations" ON "public"."diagnostic_conversations" FOR UPDATE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can update own profile" ON "public"."profiles" FOR UPDATE USING (("auth"."uid"() = "id")) WITH CHECK (("auth"."uid"() = "id"));



CREATE POLICY "Users can update own tickets" ON "public"."support_tickets" FOR UPDATE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can update read status of their messages" ON "public"."messages" FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM "public"."conversations" "c"
  WHERE (("c"."id" = "messages"."conversation_id") AND (("c"."customer_id" = "auth"."uid"()) OR "public"."is_staff_at_center"("auth"."uid"(), "c"."repair_center_id"))))));



CREATE POLICY "Users can update their own notifications" ON "public"."notifications" FOR UPDATE USING (("user_id" = "auth"."uid"()));



CREATE POLICY "Users can view active repair centers for their jobs" ON "public"."Repair Center" FOR SELECT USING ((("deleted_at" IS NULL) AND (EXISTS ( SELECT 1
   FROM "public"."repair_jobs" "rj"
  WHERE (("rj"."repair_center_id" = "Repair Center"."id") AND ("rj"."user_id" = "auth"."uid"()))))));



CREATE POLICY "Users can view delivery history" ON "public"."delivery_status_history" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM ("public"."delivery_requests" "dr"
     JOIN "public"."repair_jobs" "rj" ON (("dr"."repair_job_id" = "rj"."id")))
  WHERE (("dr"."id" = "delivery_status_history"."delivery_request_id") AND (("rj"."user_id" = "auth"."uid"()) OR "public"."is_staff_at_center"("auth"."uid"(), "rj"."repair_center_id"))))));



CREATE POLICY "Users can view messages in their conversations" ON "public"."messages" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."conversations" "c"
  WHERE (("c"."id" = "messages"."conversation_id") AND (("c"."customer_id" = "auth"."uid"()) OR "public"."is_staff_at_center"("auth"."uid"(), "c"."repair_center_id"))))));



CREATE POLICY "Users can view messages in their tickets" ON "public"."support_ticket_messages" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."support_tickets"
  WHERE (("support_tickets"."id" = "support_ticket_messages"."ticket_id") AND ("support_tickets"."user_id" = "auth"."uid"())))));



CREATE POLICY "Users can view own addresses" ON "public"."saved_addresses" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can view own conversation messages" ON "public"."diagnostic_messages" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."diagnostic_conversations" "dc"
  WHERE (("dc"."id" = "diagnostic_messages"."conversation_id") AND ("dc"."user_id" = "auth"."uid"())))));



CREATE POLICY "Users can view own diagnostic conversations" ON "public"."diagnostic_conversations" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can view own profile" ON "public"."profiles" FOR SELECT USING (("auth"."uid"() = "id"));



CREATE POLICY "Users can view own recommendations" ON "public"."repair_center_recommendations" FOR SELECT USING (("auth"."uid"() = "recommended_by_user_id"));



CREATE POLICY "Users can view own registration" ON "public"."student_registrations" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can view own reports" ON "public"."diagnostic_reports" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can view own roles or admins can view all" ON "public"."user_roles" FOR SELECT USING ((("auth"."uid"() = "user_id") OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Users can view own tickets" ON "public"."support_tickets" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can view status history for their jobs" ON "public"."job_status_history" FOR SELECT USING (((EXISTS ( SELECT 1
   FROM "public"."repair_jobs"
  WHERE (("repair_jobs"."id" = "job_status_history"."repair_job_id") AND ("repair_jobs"."user_id" = "auth"."uid"())))) OR "public"."has_role"("auth"."uid"(), 'admin'::"public"."app_role")));



CREATE POLICY "Users can view their email notifications" ON "public"."email_notifications" FOR SELECT TO "authenticated" USING (((EXISTS ( SELECT 1
   FROM "public"."repair_jobs"
  WHERE (("repair_jobs"."id" = "email_notifications"."repair_job_id") AND ("repair_jobs"."user_id" = "auth"."uid"())))) OR (EXISTS ( SELECT 1
   FROM "public"."user_roles"
  WHERE (("user_roles"."user_id" = "auth"."uid"()) AND ("user_roles"."role" = 'admin'::"public"."app_role"))))));



CREATE POLICY "Users can view their enrollment payments" ON "public"."enrollment_payments" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."student_registrations" "sr"
  WHERE (("sr"."id" = "enrollment_payments"."registration_id") AND ("sr"."user_id" = "auth"."uid"())))));



CREATE POLICY "Users can view their own notifications" ON "public"."notifications" FOR SELECT USING (("user_id" = "auth"."uid"()));



CREATE POLICY "Users manage their own onboarding progress" ON "public"."user_onboarding" TO "authenticated" USING (("user_id" = "auth"."uid"())) WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "Users manage their own push devices" ON "public"."push_subscriptions" TO "authenticated" USING (("user_id" = "auth"."uid"())) WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "View own staff record" ON "public"."repair_center_staff" FOR SELECT USING (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."admin_alert_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."analytics_events" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."attendance" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."blog_agent_runs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."blog_posts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."blog_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."blog_topics" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."center_activity" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."center_nudges" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."center_referral_rewards" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."center_referrals" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."center_response_clocks" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."certification_courses" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."certifications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."cleanup_logs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."completion_feedback_notifications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."conversations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."course_batches" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."course_progress" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."delivery_commissions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."delivery_condition_photos" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."delivery_requests" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."delivery_status_history" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."diagnostic_conversations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."diagnostic_messages" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."diagnostic_reports" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."email_logs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."email_notifications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."enrollment_payments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."geolocation_checkins" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."job_status_history" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."location_programs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."logistics_provider_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."logistics_service_zones" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."messages" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."notifications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."overpass_pricing" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."overpass_trips" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."overpass_vehicle_rates" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."partner_agreement_acceptances" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."password_reset_tokens" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."payments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."payout_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."phone_verifications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."profiles" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."program_categories" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."programs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."protection_claims" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."protection_ledger" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."protection_pricing_tiers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."push_subscriptions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_center_applications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_center_bank_accounts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_center_payouts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_center_purge_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_center_recommendations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_center_reviews" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_center_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_center_staff" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_jobs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_protection_plans" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."repair_warranties" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."rider_ledger" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."rider_locations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."rider_payouts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."rider_ratings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."riders" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."saved_addresses" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."session_enrollments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."student_payments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."student_registrations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."support_ticket_messages" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."support_tickets" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."teachers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."training_locations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."training_sessions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."trip_offers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_onboarding" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."user_roles" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."warranty_claims" ENABLE ROW LEVEL SECURITY;


GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";



GRANT ALL ON FUNCTION "public"."assign_student_role"() TO "anon";
GRANT ALL ON FUNCTION "public"."assign_student_role"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."assign_student_role"() TO "service_role";



GRANT ALL ON FUNCTION "public"."assign_student_to_batch"() TO "anon";
GRANT ALL ON FUNCTION "public"."assign_student_to_batch"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."assign_student_to_batch"() TO "service_role";



GRANT ALL ON FUNCTION "public"."calculate_and_store_delivery_commission"() TO "anon";
GRANT ALL ON FUNCTION "public"."calculate_and_store_delivery_commission"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."calculate_and_store_delivery_commission"() TO "service_role";



GRANT ALL ON FUNCTION "public"."calculate_app_commission"() TO "anon";
GRANT ALL ON FUNCTION "public"."calculate_app_commission"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."calculate_app_commission"() TO "service_role";



GRANT ALL ON FUNCTION "public"."create_warranty_on_payment"() TO "anon";
GRANT ALL ON FUNCTION "public"."create_warranty_on_payment"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_warranty_on_payment"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."dispatch_push_for_notification"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."dispatch_push_for_notification"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."dispatch_searching_ovapass_trips"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."dispatch_searching_ovapass_trips"() TO "service_role";



GRANT ALL ON FUNCTION "public"."generate_matriculation_number"("p_location_id" "uuid", "p_program_id" "uuid", "p_batch_number" integer, "p_batch_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."generate_matriculation_number"("p_location_id" "uuid", "p_program_id" "uuid", "p_batch_number" integer, "p_batch_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."generate_matriculation_number"("p_location_id" "uuid", "p_program_id" "uuid", "p_batch_number" integer, "p_batch_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_public_repair_centers"() TO "anon";
GRANT ALL ON FUNCTION "public"."get_public_repair_centers"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_public_repair_centers"() TO "service_role";



GRANT ALL ON FUNCTION "public"."get_repair_center_address"("_center_id" bigint) TO "anon";
GRANT ALL ON FUNCTION "public"."get_repair_center_address"("_center_id" bigint) TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_repair_center_address"("_center_id" bigint) TO "service_role";



GRANT ALL ON FUNCTION "public"."get_repair_center_contact_for_customer"("_repair_center_id" bigint, "_user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_repair_center_contact_for_customer"("_repair_center_id" bigint, "_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_repair_center_contact_for_customer"("_repair_center_id" bigint, "_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_rider_id"("_user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_rider_id"("_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_rider_id"("_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_settlement_period"("date_input" timestamp with time zone) TO "anon";
GRANT ALL ON FUNCTION "public"."get_settlement_period"("date_input" timestamp with time zone) TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_settlement_period"("date_input" timestamp with time zone) TO "service_role";



GRANT ALL ON FUNCTION "public"."get_trip_rider_position"("_trip_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_trip_rider_position"("_trip_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_trip_rider_position"("_trip_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_user_repair_center"("_user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_user_repair_center"("_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_user_repair_center"("_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_user_role"("_user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_user_role"("_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_user_role"("_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "anon";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "service_role";



GRANT ALL ON FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") TO "anon";
GRANT ALL ON FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") TO "authenticated";
GRANT ALL ON FUNCTION "public"."has_role"("_user_id" "uuid", "_role" "public"."app_role") TO "service_role";



GRANT ALL ON FUNCTION "public"."increment_blog_view"("_slug" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."increment_blog_view"("_slug" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."increment_blog_view"("_slug" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."is_repair_center_admin"("_user_id" "uuid", "_repair_center_id" bigint) TO "anon";
GRANT ALL ON FUNCTION "public"."is_repair_center_admin"("_user_id" "uuid", "_repair_center_id" bigint) TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_repair_center_admin"("_user_id" "uuid", "_repair_center_id" bigint) TO "service_role";



GRANT ALL ON FUNCTION "public"."is_staff_at_center"("_user_id" "uuid", "_center_id" bigint) TO "anon";
GRANT ALL ON FUNCTION "public"."is_staff_at_center"("_user_id" "uuid", "_center_id" bigint) TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_staff_at_center"("_user_id" "uuid", "_center_id" bigint) TO "service_role";



GRANT ALL ON FUNCTION "public"."is_super_admin"("_user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."is_super_admin"("_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_super_admin"("_user_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."notify_conversation_message"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."notify_conversation_message"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."notify_repair_job_change"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."notify_repair_job_change"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."notify_support_ticket_message"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."notify_support_ticket_message"() TO "service_role";



GRANT ALL ON FUNCTION "public"."prevent_self_privilege_escalation"() TO "anon";
GRANT ALL ON FUNCTION "public"."prevent_self_privilege_escalation"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."prevent_self_privilege_escalation"() TO "service_role";



GRANT ALL ON TABLE "public"."push_subscriptions" TO "anon";
GRANT ALL ON TABLE "public"."push_subscriptions" TO "authenticated";
GRANT ALL ON TABLE "public"."push_subscriptions" TO "service_role";



REVOKE ALL ON FUNCTION "public"."register_push_subscription"("_token" "text", "_platform" "text", "_device_label" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."register_push_subscription"("_token" "text", "_platform" "text", "_device_label" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."register_push_subscription"("_token" "text", "_platform" "text", "_device_label" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_payment_deadline"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_payment_deadline"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_payment_deadline"() TO "service_role";



GRANT ALL ON FUNCTION "public"."set_quote_deadline"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_quote_deadline"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_quote_deadline"() TO "service_role";



GRANT ALL ON FUNCTION "public"."toggle_user_suspension"("target_user_id" "uuid", "suspend" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."toggle_user_suspension"("target_user_id" "uuid", "suspend" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."toggle_user_suspension"("target_user_id" "uuid", "suspend" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."touch_center_activity"("_center_id" bigint, "_context" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."touch_center_activity"("_center_id" bigint, "_context" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."touch_center_activity"("_center_id" bigint, "_context" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."touch_conversation_on_message"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."touch_conversation_on_message"() TO "service_role";



GRANT ALL ON FUNCTION "public"."track_job_status_change"() TO "anon";
GRANT ALL ON FUNCTION "public"."track_job_status_change"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."track_job_status_change"() TO "service_role";



GRANT ALL ON FUNCTION "public"."update_delivery_commission_status"() TO "anon";
GRANT ALL ON FUNCTION "public"."update_delivery_commission_status"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_delivery_commission_status"() TO "service_role";



GRANT ALL ON FUNCTION "public"."update_repair_center_branding"("_center_id" bigint, "_logo_url" "text", "_cover_url" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."update_repair_center_branding"("_center_id" bigint, "_logo_url" "text", "_cover_url" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_repair_center_branding"("_center_id" bigint, "_logo_url" "text", "_cover_url" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."update_repair_center_rating"() TO "anon";
GRANT ALL ON FUNCTION "public"."update_repair_center_rating"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_repair_center_rating"() TO "service_role";



GRANT ALL ON FUNCTION "public"."update_updated_at_column"() TO "anon";
GRANT ALL ON FUNCTION "public"."update_updated_at_column"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_updated_at_column"() TO "service_role";



GRANT ALL ON FUNCTION "public"."user_is_center_owner"("_user_id" "uuid", "_center_id" bigint) TO "anon";
GRANT ALL ON FUNCTION "public"."user_is_center_owner"("_user_id" "uuid", "_center_id" bigint) TO "authenticated";
GRANT ALL ON FUNCTION "public"."user_is_center_owner"("_user_id" "uuid", "_center_id" bigint) TO "service_role";



REVOKE ALL ON FUNCTION "public"."verify_blog_secret"("_secret" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."verify_blog_secret"("_secret" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."verify_push_secret"("_secret" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."verify_push_secret"("_secret" "text") TO "service_role";



GRANT ALL ON TABLE "public"."Repair Center" TO "anon";
GRANT ALL ON TABLE "public"."Repair Center" TO "authenticated";
GRANT ALL ON TABLE "public"."Repair Center" TO "service_role";



GRANT ALL ON TABLE "public"."admin_alert_settings" TO "anon";
GRANT ALL ON TABLE "public"."admin_alert_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."admin_alert_settings" TO "service_role";



GRANT ALL ON TABLE "public"."analytics_events" TO "anon";
GRANT ALL ON TABLE "public"."analytics_events" TO "authenticated";
GRANT ALL ON TABLE "public"."analytics_events" TO "service_role";



GRANT ALL ON TABLE "public"."attendance" TO "anon";
GRANT ALL ON TABLE "public"."attendance" TO "authenticated";
GRANT ALL ON TABLE "public"."attendance" TO "service_role";



GRANT ALL ON TABLE "public"."blog_agent_runs" TO "anon";
GRANT ALL ON TABLE "public"."blog_agent_runs" TO "authenticated";
GRANT ALL ON TABLE "public"."blog_agent_runs" TO "service_role";



REVOKE ALL ON FUNCTION "public"."run_blog_agent_job"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."run_blog_agent_job"() TO "service_role";



GRANT ALL ON TABLE "public"."blog_posts" TO "anon";
GRANT ALL ON TABLE "public"."blog_posts" TO "authenticated";
GRANT ALL ON TABLE "public"."blog_posts" TO "service_role";



GRANT ALL ON TABLE "public"."blog_settings" TO "anon";
GRANT ALL ON TABLE "public"."blog_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."blog_settings" TO "service_role";



GRANT ALL ON TABLE "public"."blog_topics" TO "anon";
GRANT ALL ON TABLE "public"."blog_topics" TO "authenticated";
GRANT ALL ON TABLE "public"."blog_topics" TO "service_role";



GRANT ALL ON TABLE "public"."center_activity" TO "anon";
GRANT ALL ON TABLE "public"."center_activity" TO "authenticated";
GRANT ALL ON TABLE "public"."center_activity" TO "service_role";



GRANT ALL ON TABLE "public"."center_nudges" TO "anon";
GRANT ALL ON TABLE "public"."center_nudges" TO "authenticated";
GRANT ALL ON TABLE "public"."center_nudges" TO "service_role";



GRANT ALL ON TABLE "public"."center_referral_rewards" TO "anon";
GRANT ALL ON TABLE "public"."center_referral_rewards" TO "authenticated";
GRANT ALL ON TABLE "public"."center_referral_rewards" TO "service_role";



GRANT ALL ON TABLE "public"."center_referrals" TO "anon";
GRANT ALL ON TABLE "public"."center_referrals" TO "authenticated";
GRANT ALL ON TABLE "public"."center_referrals" TO "service_role";



GRANT ALL ON TABLE "public"."center_response_clocks" TO "anon";
GRANT ALL ON TABLE "public"."center_response_clocks" TO "authenticated";
GRANT ALL ON TABLE "public"."center_response_clocks" TO "service_role";



GRANT ALL ON TABLE "public"."certification_courses" TO "anon";
GRANT ALL ON TABLE "public"."certification_courses" TO "authenticated";
GRANT ALL ON TABLE "public"."certification_courses" TO "service_role";



GRANT ALL ON TABLE "public"."certifications" TO "anon";
GRANT ALL ON TABLE "public"."certifications" TO "authenticated";
GRANT ALL ON TABLE "public"."certifications" TO "service_role";



GRANT ALL ON TABLE "public"."cleanup_logs" TO "anon";
GRANT ALL ON TABLE "public"."cleanup_logs" TO "authenticated";
GRANT ALL ON TABLE "public"."cleanup_logs" TO "service_role";



GRANT ALL ON TABLE "public"."completion_feedback_notifications" TO "anon";
GRANT ALL ON TABLE "public"."completion_feedback_notifications" TO "authenticated";
GRANT ALL ON TABLE "public"."completion_feedback_notifications" TO "service_role";



GRANT ALL ON TABLE "public"."conversations" TO "anon";
GRANT ALL ON TABLE "public"."conversations" TO "authenticated";
GRANT ALL ON TABLE "public"."conversations" TO "service_role";



GRANT ALL ON TABLE "public"."course_batches" TO "anon";
GRANT ALL ON TABLE "public"."course_batches" TO "authenticated";
GRANT ALL ON TABLE "public"."course_batches" TO "service_role";



GRANT ALL ON TABLE "public"."course_progress" TO "anon";
GRANT ALL ON TABLE "public"."course_progress" TO "authenticated";
GRANT ALL ON TABLE "public"."course_progress" TO "service_role";



GRANT ALL ON TABLE "public"."delivery_commissions" TO "anon";
GRANT ALL ON TABLE "public"."delivery_commissions" TO "authenticated";
GRANT ALL ON TABLE "public"."delivery_commissions" TO "service_role";



GRANT ALL ON TABLE "public"."delivery_condition_photos" TO "anon";
GRANT ALL ON TABLE "public"."delivery_condition_photos" TO "authenticated";
GRANT ALL ON TABLE "public"."delivery_condition_photos" TO "service_role";



GRANT ALL ON TABLE "public"."delivery_requests" TO "anon";
GRANT ALL ON TABLE "public"."delivery_requests" TO "authenticated";
GRANT ALL ON TABLE "public"."delivery_requests" TO "service_role";



GRANT ALL ON TABLE "public"."delivery_status_history" TO "anon";
GRANT ALL ON TABLE "public"."delivery_status_history" TO "authenticated";
GRANT ALL ON TABLE "public"."delivery_status_history" TO "service_role";



GRANT ALL ON TABLE "public"."diagnostic_conversations" TO "anon";
GRANT ALL ON TABLE "public"."diagnostic_conversations" TO "authenticated";
GRANT ALL ON TABLE "public"."diagnostic_conversations" TO "service_role";



GRANT ALL ON TABLE "public"."diagnostic_messages" TO "anon";
GRANT ALL ON TABLE "public"."diagnostic_messages" TO "authenticated";
GRANT ALL ON TABLE "public"."diagnostic_messages" TO "service_role";



GRANT ALL ON TABLE "public"."diagnostic_reports" TO "anon";
GRANT ALL ON TABLE "public"."diagnostic_reports" TO "authenticated";
GRANT ALL ON TABLE "public"."diagnostic_reports" TO "service_role";



GRANT ALL ON TABLE "public"."email_logs" TO "anon";
GRANT ALL ON TABLE "public"."email_logs" TO "authenticated";
GRANT ALL ON TABLE "public"."email_logs" TO "service_role";



GRANT ALL ON TABLE "public"."email_notifications" TO "anon";
GRANT ALL ON TABLE "public"."email_notifications" TO "authenticated";
GRANT ALL ON TABLE "public"."email_notifications" TO "service_role";



GRANT ALL ON TABLE "public"."enrollment_payments" TO "anon";
GRANT ALL ON TABLE "public"."enrollment_payments" TO "authenticated";
GRANT ALL ON TABLE "public"."enrollment_payments" TO "service_role";



GRANT ALL ON TABLE "public"."geolocation_checkins" TO "anon";
GRANT ALL ON TABLE "public"."geolocation_checkins" TO "authenticated";
GRANT ALL ON TABLE "public"."geolocation_checkins" TO "service_role";



GRANT ALL ON TABLE "public"."job_status_history" TO "anon";
GRANT ALL ON TABLE "public"."job_status_history" TO "authenticated";
GRANT ALL ON TABLE "public"."job_status_history" TO "service_role";



GRANT ALL ON TABLE "public"."location_programs" TO "anon";
GRANT ALL ON TABLE "public"."location_programs" TO "authenticated";
GRANT ALL ON TABLE "public"."location_programs" TO "service_role";



GRANT ALL ON TABLE "public"."logistics_provider_settings" TO "anon";
GRANT ALL ON TABLE "public"."logistics_provider_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."logistics_provider_settings" TO "service_role";



GRANT ALL ON TABLE "public"."logistics_service_zones" TO "anon";
GRANT ALL ON TABLE "public"."logistics_service_zones" TO "authenticated";
GRANT ALL ON TABLE "public"."logistics_service_zones" TO "service_role";



GRANT ALL ON TABLE "public"."messages" TO "anon";
GRANT ALL ON TABLE "public"."messages" TO "authenticated";
GRANT ALL ON TABLE "public"."messages" TO "service_role";



GRANT ALL ON TABLE "public"."notifications" TO "anon";
GRANT ALL ON TABLE "public"."notifications" TO "authenticated";
GRANT ALL ON TABLE "public"."notifications" TO "service_role";



GRANT ALL ON TABLE "public"."overpass_pricing" TO "anon";
GRANT ALL ON TABLE "public"."overpass_pricing" TO "authenticated";
GRANT ALL ON TABLE "public"."overpass_pricing" TO "service_role";



GRANT ALL ON TABLE "public"."overpass_trips" TO "anon";
GRANT ALL ON TABLE "public"."overpass_trips" TO "authenticated";
GRANT ALL ON TABLE "public"."overpass_trips" TO "service_role";



GRANT ALL ON TABLE "public"."overpass_vehicle_rates" TO "anon";
GRANT ALL ON TABLE "public"."overpass_vehicle_rates" TO "authenticated";
GRANT ALL ON TABLE "public"."overpass_vehicle_rates" TO "service_role";



GRANT ALL ON TABLE "public"."partner_agreement_acceptances" TO "anon";
GRANT ALL ON TABLE "public"."partner_agreement_acceptances" TO "authenticated";
GRANT ALL ON TABLE "public"."partner_agreement_acceptances" TO "service_role";



GRANT ALL ON TABLE "public"."password_reset_tokens" TO "anon";
GRANT ALL ON TABLE "public"."password_reset_tokens" TO "authenticated";
GRANT ALL ON TABLE "public"."password_reset_tokens" TO "service_role";



GRANT ALL ON TABLE "public"."payments" TO "anon";
GRANT ALL ON TABLE "public"."payments" TO "authenticated";
GRANT ALL ON TABLE "public"."payments" TO "service_role";



GRANT ALL ON TABLE "public"."payout_settings" TO "anon";
GRANT ALL ON TABLE "public"."payout_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."payout_settings" TO "service_role";



GRANT ALL ON TABLE "public"."phone_verifications" TO "anon";
GRANT ALL ON TABLE "public"."phone_verifications" TO "authenticated";
GRANT ALL ON TABLE "public"."phone_verifications" TO "service_role";



GRANT ALL ON TABLE "public"."profiles" TO "anon";
GRANT ALL ON TABLE "public"."profiles" TO "authenticated";
GRANT ALL ON TABLE "public"."profiles" TO "service_role";



GRANT ALL ON TABLE "public"."program_categories" TO "anon";
GRANT ALL ON TABLE "public"."program_categories" TO "authenticated";
GRANT ALL ON TABLE "public"."program_categories" TO "service_role";



GRANT ALL ON TABLE "public"."programs" TO "anon";
GRANT ALL ON TABLE "public"."programs" TO "authenticated";
GRANT ALL ON TABLE "public"."programs" TO "service_role";



GRANT ALL ON TABLE "public"."protection_claims" TO "anon";
GRANT ALL ON TABLE "public"."protection_claims" TO "authenticated";
GRANT ALL ON TABLE "public"."protection_claims" TO "service_role";



GRANT ALL ON TABLE "public"."protection_ledger" TO "anon";
GRANT ALL ON TABLE "public"."protection_ledger" TO "authenticated";
GRANT ALL ON TABLE "public"."protection_ledger" TO "service_role";



GRANT ALL ON TABLE "public"."protection_pricing_tiers" TO "anon";
GRANT ALL ON TABLE "public"."protection_pricing_tiers" TO "authenticated";
GRANT ALL ON TABLE "public"."protection_pricing_tiers" TO "service_role";



GRANT ALL ON TABLE "public"."repair_center_applications" TO "anon";
GRANT ALL ON TABLE "public"."repair_center_applications" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_center_applications" TO "service_role";



GRANT ALL ON TABLE "public"."repair_center_bank_accounts" TO "anon";
GRANT ALL ON TABLE "public"."repair_center_bank_accounts" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_center_bank_accounts" TO "service_role";



GRANT ALL ON SEQUENCE "public"."repair_center_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."repair_center_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."repair_center_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."repair_center_payouts" TO "anon";
GRANT ALL ON TABLE "public"."repair_center_payouts" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_center_payouts" TO "service_role";



GRANT ALL ON TABLE "public"."repair_center_purge_log" TO "anon";
GRANT ALL ON TABLE "public"."repair_center_purge_log" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_center_purge_log" TO "service_role";



GRANT ALL ON TABLE "public"."repair_center_recommendations" TO "anon";
GRANT ALL ON TABLE "public"."repair_center_recommendations" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_center_recommendations" TO "service_role";



GRANT ALL ON TABLE "public"."repair_center_reviews" TO "anon";
GRANT ALL ON TABLE "public"."repair_center_reviews" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_center_reviews" TO "service_role";



GRANT ALL ON TABLE "public"."repair_center_settings" TO "anon";
GRANT ALL ON TABLE "public"."repair_center_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_center_settings" TO "service_role";



GRANT ALL ON TABLE "public"."repair_center_staff" TO "anon";
GRANT ALL ON TABLE "public"."repair_center_staff" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_center_staff" TO "service_role";



GRANT ALL ON TABLE "public"."repair_centers_public" TO "anon";
GRANT ALL ON TABLE "public"."repair_centers_public" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_centers_public" TO "service_role";



GRANT ALL ON TABLE "public"."repair_jobs" TO "anon";
GRANT ALL ON TABLE "public"."repair_jobs" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_jobs" TO "service_role";



GRANT ALL ON TABLE "public"."repair_protection_plans" TO "anon";
GRANT ALL ON TABLE "public"."repair_protection_plans" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_protection_plans" TO "service_role";



GRANT ALL ON TABLE "public"."repair_warranties" TO "anon";
GRANT ALL ON TABLE "public"."repair_warranties" TO "authenticated";
GRANT ALL ON TABLE "public"."repair_warranties" TO "service_role";



GRANT ALL ON TABLE "public"."rider_ledger" TO "anon";
GRANT ALL ON TABLE "public"."rider_ledger" TO "authenticated";
GRANT ALL ON TABLE "public"."rider_ledger" TO "service_role";



GRANT ALL ON TABLE "public"."rider_locations" TO "anon";
GRANT ALL ON TABLE "public"."rider_locations" TO "authenticated";
GRANT ALL ON TABLE "public"."rider_locations" TO "service_role";



GRANT ALL ON TABLE "public"."rider_payouts" TO "anon";
GRANT ALL ON TABLE "public"."rider_payouts" TO "authenticated";
GRANT ALL ON TABLE "public"."rider_payouts" TO "service_role";



GRANT ALL ON TABLE "public"."rider_ratings" TO "anon";
GRANT ALL ON TABLE "public"."rider_ratings" TO "authenticated";
GRANT ALL ON TABLE "public"."rider_ratings" TO "service_role";



GRANT ALL ON TABLE "public"."riders" TO "anon";
GRANT ALL ON TABLE "public"."riders" TO "authenticated";
GRANT ALL ON TABLE "public"."riders" TO "service_role";



GRANT ALL ON TABLE "public"."saved_addresses" TO "anon";
GRANT ALL ON TABLE "public"."saved_addresses" TO "authenticated";
GRANT ALL ON TABLE "public"."saved_addresses" TO "service_role";



GRANT ALL ON TABLE "public"."session_enrollments" TO "anon";
GRANT ALL ON TABLE "public"."session_enrollments" TO "authenticated";
GRANT ALL ON TABLE "public"."session_enrollments" TO "service_role";



GRANT ALL ON TABLE "public"."settings" TO "anon";
GRANT ALL ON TABLE "public"."settings" TO "authenticated";
GRANT ALL ON TABLE "public"."settings" TO "service_role";



GRANT ALL ON TABLE "public"."student_payments" TO "anon";
GRANT ALL ON TABLE "public"."student_payments" TO "authenticated";
GRANT ALL ON TABLE "public"."student_payments" TO "service_role";



GRANT ALL ON TABLE "public"."student_registrations" TO "anon";
GRANT ALL ON TABLE "public"."student_registrations" TO "authenticated";
GRANT ALL ON TABLE "public"."student_registrations" TO "service_role";



GRANT ALL ON TABLE "public"."support_ticket_messages" TO "anon";
GRANT ALL ON TABLE "public"."support_ticket_messages" TO "authenticated";
GRANT ALL ON TABLE "public"."support_ticket_messages" TO "service_role";



GRANT ALL ON TABLE "public"."support_tickets" TO "anon";
GRANT ALL ON TABLE "public"."support_tickets" TO "authenticated";
GRANT ALL ON TABLE "public"."support_tickets" TO "service_role";



GRANT ALL ON TABLE "public"."teachers" TO "anon";
GRANT ALL ON TABLE "public"."teachers" TO "authenticated";
GRANT ALL ON TABLE "public"."teachers" TO "service_role";



GRANT ALL ON TABLE "public"."training_locations" TO "anon";
GRANT ALL ON TABLE "public"."training_locations" TO "authenticated";
GRANT ALL ON TABLE "public"."training_locations" TO "service_role";



GRANT ALL ON TABLE "public"."training_sessions" TO "anon";
GRANT ALL ON TABLE "public"."training_sessions" TO "authenticated";
GRANT ALL ON TABLE "public"."training_sessions" TO "service_role";



GRANT ALL ON TABLE "public"."trip_offers" TO "anon";
GRANT ALL ON TABLE "public"."trip_offers" TO "authenticated";
GRANT ALL ON TABLE "public"."trip_offers" TO "service_role";



GRANT ALL ON TABLE "public"."user_onboarding" TO "anon";
GRANT ALL ON TABLE "public"."user_onboarding" TO "authenticated";
GRANT ALL ON TABLE "public"."user_onboarding" TO "service_role";



GRANT ALL ON TABLE "public"."user_roles" TO "anon";
GRANT ALL ON TABLE "public"."user_roles" TO "authenticated";
GRANT ALL ON TABLE "public"."user_roles" TO "service_role";



GRANT ALL ON TABLE "public"."warranty_claims" TO "anon";
GRANT ALL ON TABLE "public"."warranty_claims" TO "authenticated";
GRANT ALL ON TABLE "public"."warranty_claims" TO "service_role";



ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";






