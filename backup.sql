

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


CREATE EXTENSION IF NOT EXISTS "pg_cron" WITH SCHEMA "pg_catalog";








ALTER SCHEMA "public" OWNER TO "postgres";


COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_net" WITH SCHEMA "public";






CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pg_trgm" WITH SCHEMA "public";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE OR REPLACE FUNCTION "public"."assign_personal_tool_number"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  IF NEW.number IS NULL OR NEW.number = '' THEN
    SELECT (COALESCE(MAX(number_numeric), 0) + 1)::text
    INTO NEW.number
    FROM public.personal_tools
    WHERE owner_id = NEW.owner_id AND number_numeric < 999999;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."assign_personal_tool_number"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."assign_tracker_to_company"("p_serial" "text", "p_company_id" "uuid", "p_notes" "text" DEFAULT NULL::"text", "p_company_number" integer DEFAULT NULL::integer) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_num integer;
begin
  if not public.is_superadmin(auth.uid()) then
    raise exception 'Only a superadmin can assign trackers to companies';
  end if;

  insert into public.trackers (serial) values (p_serial)
  on conflict (serial) do nothing;

  if exists (
    select 1 from public.tracker_company_assignments
    where serial = p_serial and released_at is null
  ) then
    raise exception 'Tracker % is already assigned to a company', p_serial;
  end if;

  v_num := coalesce(p_company_number, public.next_company_tracker_number(p_company_id));

  if exists (
    select 1 from public.tracker_company_assignments
    where company_id = p_company_id and released_at is null and company_number = v_num
  ) then
    raise exception 'Tracker number % is already in use for this company', v_num;
  end if;

  insert into public.tracker_company_assignments
    (serial, company_id, assigned_by, notes, company_number)
  values (p_serial, p_company_id, auth.uid(), p_notes, v_num);
end;
$$;


ALTER FUNCTION "public"."assign_tracker_to_company"("p_serial" "text", "p_company_id" "uuid", "p_notes" "text", "p_company_number" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."attach_tracker_to_tool"("p_serial" "text", "p_tool_id" "uuid", "p_mount_type" "text" DEFAULT 'temporary'::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_company_id uuid := public.get_user_company_id(auth.uid());
  v_actor_name text;
  v_tool_number text;
  v_tool_name text;
  v_tool_owner uuid;
  v_tracker_label text;
  v_location text;
  v_stored_at text;
  v_notes text;
begin
  if v_company_id is null then
    raise exception 'No company for current user';
  end if;

  if p_mount_type is null or p_mount_type not in ('temporary', 'permanent') then
    raise exception 'mount_type must be temporary or permanent';
  end if;

  if not exists (
    select 1 from public.tracker_company_assignments
    where serial = p_serial and company_id = v_company_id and released_at is null
  ) then
    raise exception 'Tracker % is not assigned to your company', p_serial;
  end if;

  if not exists (
    select 1 from public.tools where id = p_tool_id and company_id = v_company_id
  ) then
    raise exception 'Tool does not belong to your company';
  end if;

  if exists (
    select 1 from public.tracker_tool_assignments
    where serial = p_serial and detached_at is null
  ) then
    raise exception 'Tracker % is already attached to a tool', p_serial;
  end if;

  insert into public.tracker_tool_assignments
    (serial, tool_id, company_id, mount_type, attached_by)
  values (p_serial, p_tool_id, v_company_id, p_mount_type, auth.uid());

  perform public.refresh_tool_current_location(p_tool_id);

  select coalesce(u.name, 'Someone') into v_actor_name
    from public.users u where u.id = auth.uid();
  select t.number, t.name, t.current_owner
    into v_tool_number, v_tool_name, v_tool_owner
    from public.tools t where t.id = p_tool_id;
  v_tracker_label := public.tracker_display_name(p_serial, v_company_id);

  select tx.location, tx.stored_at into v_location, v_stored_at
    from public.tool_transactions tx
   where tx.tool_id = p_tool_id
   order by tx.timestamp desc
   limit 1;

  v_notes := coalesce(v_tracker_label, p_serial)
    || ' attached to #' || coalesce(v_tool_number, '?')
    || ' - ' || coalesce(v_tool_name, 'Tool')
    || ' by ' || coalesce(v_actor_name, 'Someone')
    || ' (' || p_mount_type || ')';

  insert into public.tool_transactions (
    tool_id, from_user_id, to_user_id, location, stored_at,
    notes, company_id, attribution
  ) values (
    p_tool_id,
    null,
    v_tool_owner,
    coalesce(v_location, 'Not specified'),
    coalesce(v_stored_at, 'N/A'),
    v_notes,
    v_company_id,
    'Tracker attached'
  );

  insert into public.company_events
    (company_id, event_type, actor_id, actor_name, target_type, target_id, target_label, details)
  values (
    v_company_id,
    'tracker_attached',
    auth.uid(),
    coalesce(v_actor_name, 'Someone'),
    'tool',
    p_tool_id,
    '#' || coalesce(v_tool_number, '?') || ' - ' || coalesce(v_tool_name, 'Tool'),
    v_notes
  );
end;
$$;


ALTER FUNCTION "public"."attach_tracker_to_tool"("p_serial" "text", "p_tool_id" "uuid", "p_mount_type" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."check_company_limits"("p_company_id" "uuid", "p_kind" "text") RETURNS TABLE("ok" boolean, "message" "text")
    LANGUAGE "plpgsql"
    AS $$
declare
  v_mode text;
  v_limit int;
  v_count int;
begin
  select enforcement_mode into v_mode
  from companies where id = p_company_id;

  if v_mode is null then
    return query select true, 'No company found';
    return;
  end if;

  if p_kind = 'user' then
    select user_limit into v_limit from companies where id = p_company_id;
    select count(*)::int into v_count from users where company_id = p_company_id;
  elsif p_kind = 'tool' then
    select tool_limit into v_limit from companies where id = p_company_id;
    select count(*)::int into v_count from tools where company_id = p_company_id;
  else
    return query select true, 'Unknown kind';
    return;
  end if;

  if v_limit is null then
    return query select true, 'Unlimited';
    return;
  end if;

  if v_count < v_limit then
    return query select true, format('%s count %s/%s', p_kind, v_count, v_limit);
  else
    return query select false, format('%s limit reached %s/%s. Please contact billing.', p_kind, v_count, v_limit);
  end if;
end;
$$;


ALTER FUNCTION "public"."check_company_limits"("p_company_id" "uuid", "p_kind" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."company_tracked_tools_map"() RETURNS TABLE("tool_id" "uuid", "number" "text", "name" "text", "latitude" double precision, "longitude" double precision, "recorded_at" timestamp with time zone, "serial" "text", "mount_type" "text", "battery" double precision, "thumb_url" "text")
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select t.id,
         t.number,
         t.name,
         t.last_latitude,
         t.last_longitude,
         t.last_location_recorded_at,
         t.last_location_serial,
         tta.mount_type,
         t.last_battery,
         coalesce(
           (select ti.thumb_url
              from public.tool_images ti
             where ti.tool_id = t.id
             order by ti.is_primary desc, ti.uploaded_at asc
             limit 1),
           (select ti.image_url
              from public.tool_images ti
             where ti.tool_id = t.id
             order by ti.is_primary desc, ti.uploaded_at asc
             limit 1),
           t.photo_url
         ) as thumb_url
  from public.tools t
  left join public.tracker_tool_assignments tta
    on tta.tool_id = t.id and tta.detached_at is null
  where t.company_id = public.get_user_company_id(auth.uid())
    and t.is_deleted = false
    and t.last_latitude is not null
    and t.last_longitude is not null;
$$;


ALTER FUNCTION "public"."company_tracked_tools_map"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."company_tracker_pool"() RETURNS TABLE("serial" "text", "label" "text", "assigned_at" timestamp with time zone, "last_seen_at" timestamp with time zone, "company_number" integer)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select tca.serial, tr.label, tca.assigned_at, tr.last_seen_at, tca.company_number
  from public.tracker_company_assignments tca
  left join public.trackers tr on tr.serial = tca.serial
  where tca.company_id = public.get_user_company_id(auth.uid())
    and tca.released_at is null
    and not exists (
      select 1 from public.tracker_tool_assignments tta
      where tta.serial = tca.serial and tta.detached_at is null
    )
  order by tca.company_number nulls last, tca.assigned_at desc;
$$;


ALTER FUNCTION "public"."company_tracker_pool"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_group_tool_with_checklist"("p_group_id" "uuid", "p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_owner_id" "uuid", "p_location" "text", "p_include_in_global_search" boolean DEFAULT NULL::boolean) RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_tool_id uuid;
  v_include boolean;
BEGIN
  IF p_include_in_global_search IS NOT NULL THEN
    v_include := p_include_in_global_search;
  ELSE
    SELECT coalesce(default_include_in_global_search, false)
      INTO v_include
    FROM tool_groups
    WHERE id = p_group_id;
    v_include := coalesce(v_include, false);
  END IF;

  INSERT INTO tools (
    number, name, description, photo_url, company_id, current_owner, include_in_global_search
  )
  VALUES (
    p_number, p_name, p_description, p_photo_url, p_company_id, p_owner_id, v_include
  )
  RETURNING id INTO v_tool_id;

  IF p_checklist IS NOT NULL AND jsonb_array_length(p_checklist) > 0 THEN
    INSERT INTO tool_checklists (tool_id, item_name, required, company_id)
    SELECT
      v_tool_id,
      (item->>'item_name')::text,
      (item->>'required')::boolean,
      p_company_id
    FROM jsonb_array_elements(p_checklist) AS item;
  END IF;

  INSERT INTO tool_transactions (
    tool_id, from_user_id, to_user_id, location, stored_at, notes, company_id
  ) VALUES (
    v_tool_id,
    NULL,
    p_owner_id,
    normalize_location(p_company_id, coalesce(p_location, 'Not specified')),
    'N/A',
    'Initial assignment from system (created in group)' ||
      CASE WHEN p_owner_id IS NOT NULL THEN ' to owner' ELSE '' END,
    p_company_id
  );

  INSERT INTO tool_group_members (group_id, tool_id)
  VALUES (p_group_id, v_tool_id);

  RETURN v_tool_id;
END;
$$;


ALTER FUNCTION "public"."create_group_tool_with_checklist"("p_group_id" "uuid", "p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_owner_id" "uuid", "p_location" "text", "p_include_in_global_search" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
    v_tool_id uuid;
    v_default_owner_id uuid;
    v_default_location text;
    v_use_default_location boolean;
    v_use_default_owner boolean;
    v_final_owner_id uuid;
    v_final_location text;
BEGIN
    -- Get company default settings and toggle states
    SELECT 
        default_owner_id, 
        default_location,
        use_default_location,
        use_default_owner
    INTO 
        v_default_owner_id, 
        v_default_location,
        v_use_default_location,
        v_use_default_owner
    FROM company_settings 
    WHERE company_id = p_company_id;

    -- Determine final values based on toggle states
    v_final_owner_id := CASE 
        WHEN v_use_default_owner AND v_default_owner_id IS NOT NULL 
        THEN v_default_owner_id 
        ELSE NULL 
    END;
    
    v_final_location := CASE 
        WHEN v_use_default_location AND v_default_location IS NOT NULL 
        THEN v_default_location 
        ELSE NULL 
    END;

    -- Insert the tool with determined owner
    INSERT INTO tools (number, name, description, photo_url, company_id, current_owner)
    VALUES (p_number, p_name, p_description, p_photo_url, p_company_id, v_final_owner_id)
    RETURNING id INTO v_tool_id;

    -- Insert checklist items if provided
    IF p_checklist IS NOT NULL AND jsonb_array_length(p_checklist) > 0 THEN
        INSERT INTO tool_checklists (tool_id, item_name, required, company_id)
        SELECT 
            v_tool_id,
            (item->>'item_name')::text,
            (item->>'required')::boolean,
            p_company_id
        FROM jsonb_array_elements(p_checklist) AS item;
    END IF;

    -- Create initial transaction only if we have at least a default owner or location
    IF v_final_owner_id IS NOT NULL OR v_final_location IS NOT NULL THEN
        INSERT INTO tool_transactions (
            tool_id,
            from_user_id,
            to_user_id,
            location,
            stored_at,
            notes,
            company_id
        ) VALUES (
            v_tool_id,
            NULL, -- System transfer (no from_user)
            v_final_owner_id,
            normalize_location(p_company_id, COALESCE(v_final_location, 'Not specified')), -- MODIFIED: Apply location normalization
            'N/A',
            'Initial assignment from system' || 
            CASE 
                WHEN v_final_owner_id IS NOT NULL THEN ' to default owner'
                ELSE ''
            END,
            p_company_id
        );
    END IF;

    RETURN v_tool_id;
END;
$$;


ALTER FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_location" "text" DEFAULT NULL::"text", "p_owner_id" "uuid" DEFAULT NULL::"uuid", "p_owner_specified" boolean DEFAULT false) RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
    v_tool_id uuid;
    v_default_owner_id uuid;
    v_default_location text;
    v_use_default_location boolean;
    v_use_default_owner boolean;
    v_final_owner_id uuid;
    v_final_location text;
    v_notes text;
begin
    select
        default_owner_id,
        default_location,
        use_default_location,
        use_default_owner
    into
        v_default_owner_id,
        v_default_location,
        v_use_default_location,
        v_use_default_owner
    from company_settings
    where company_id = p_company_id;

    if p_owner_specified then
        if p_owner_id is not null and not exists (
            select 1 from users
            where id = p_owner_id and company_id = p_company_id
        ) then
            raise exception 'Owner is not in this company';
        end if;
        v_final_owner_id := p_owner_id;
    else
        v_final_owner_id := case
            when v_use_default_owner and v_default_owner_id is not null
            then v_default_owner_id
            else null
        end;
    end if;

    -- An explicitly provided location (from the create-tool UI) always wins
    -- over the company's toggle-based default.
    v_final_location := case
        when p_location is not null and btrim(p_location) <> '' then btrim(p_location)
        when v_use_default_location and v_default_location is not null then v_default_location
        else null
    end;

    insert into tools (number, name, description, photo_url, company_id, current_owner)
    values (p_number, p_name, p_description, p_photo_url, p_company_id, v_final_owner_id)
    returning id into v_tool_id;

    if p_checklist is not null and jsonb_array_length(p_checklist) > 0 then
        insert into tool_checklists (tool_id, item_name, required, company_id)
        select
            v_tool_id,
            (item->>'item_name')::text,
            (item->>'required')::boolean,
            p_company_id
        from jsonb_array_elements(p_checklist) as item;
    end if;

    if v_final_owner_id is not null or v_final_location is not null then
        v_notes := case
            when v_final_owner_id is not null
                 and v_use_default_owner
                 and v_final_owner_id = v_default_owner_id
                then 'Initial assignment from system to default owner'
            when v_final_owner_id is not null
                then 'Initial assignment on create'
            else 'Initial assignment from system'
        end;

        insert into tool_transactions (
            tool_id,
            from_user_id,
            to_user_id,
            location,
            stored_at,
            notes,
            company_id
        ) values (
            v_tool_id,
            null,
            v_final_owner_id,
            normalize_location(p_company_id, coalesce(v_final_location, 'Not specified')),
            'N/A',
            v_notes,
            p_company_id
        );
    end if;

    return v_tool_id;
end;
$$;


ALTER FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_location" "text", "p_owner_id" "uuid", "p_owner_specified" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."delete_location_alias"("p_alias_id" "uuid") RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
    v_company_id uuid;
BEGIN
    -- Get the company_id of the alias
    SELECT company_id INTO v_company_id 
    FROM location_aliases 
    WHERE id = p_alias_id;

    IF v_company_id IS NULL THEN
        RAISE EXCEPTION 'Location alias not found';
    END IF;

    -- Check if user is admin of this company
    IF NOT is_admin(auth.uid()) OR get_user_company_id(auth.uid()) != v_company_id THEN
        RAISE EXCEPTION 'Access denied. Only company admins can manage location aliases.';
    END IF;

    -- Delete the alias
    DELETE FROM location_aliases WHERE id = p_alias_id;

    RETURN json_build_object(
        'success', true,
        'message', 'Location alias deleted successfully'
    );
EXCEPTION
    WHEN OTHERS THEN
        RETURN json_build_object(
            'success', false,
            'error', SQLERRM
        );
END;
$$;


ALTER FUNCTION "public"."delete_location_alias"("p_alias_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."delete_tool"("p_tool_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  tool_number text;
  tool_name text;
  v_company_id uuid;
  v_actor_name text;
  v_notes text;
begin
  select number, name, company_id
    into tool_number, tool_name, v_company_id
    from public.tools
   where id = p_tool_id;

  if tool_number is null then
    raise exception 'Tool not found';
  end if;

  select coalesce(u.name, 'Someone') into v_actor_name
    from public.users u where u.id = auth.uid();

  v_notes := '#' || tool_number || ' - ' || tool_name
    || ' deleted by ' || coalesce(v_actor_name, 'Someone');

  insert into public.company_events
    (company_id, event_type, actor_id, actor_name, target_type, target_id, target_label, details)
  values (
    v_company_id,
    'tool_deleted',
    auth.uid(),
    coalesce(v_actor_name, 'Someone'),
    'tool',
    p_tool_id,
    '#' || tool_number || ' - ' || tool_name,
    v_notes
  );

  begin
    update public.tool_transactions
       set tool_id = null,
           deleted_tool_number = tool_number,
           deleted_tool_name = tool_name
     where tool_id = p_tool_id;

    delete from public.tool_checklists
     where tool_id = p_tool_id;

    delete from public.tools
     where id = p_tool_id;
  exception
    when others then
      raise exception 'Failed to delete tool: %', SQLERRM;
  end;
end;
$$;


ALTER FUNCTION "public"."delete_tool"("p_tool_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."delete_tool_search_alias"("p_alias_id" "uuid") RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_company_id uuid;
BEGIN
  IF NOT public.is_admin(auth.uid()) AND NOT public.is_superadmin(auth.uid()) THEN
    RAISE EXCEPTION 'Only admins can manage tool search aliases';
  END IF;

  SELECT company_id INTO v_company_id
  FROM tool_search_aliases WHERE id = p_alias_id;

  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'Alias not found';
  END IF;

  IF NOT public.is_superadmin(auth.uid())
     AND v_company_id IS DISTINCT FROM public.get_user_company_id(auth.uid()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  DELETE FROM tool_search_aliases WHERE id = p_alias_id;
  RETURN json_build_object('success', true, 'message', 'Alias deleted');
END;
$$;


ALTER FUNCTION "public"."delete_tool_search_alias"("p_alias_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."delete_user"("user_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
    is_last_admin BOOLEAN;
BEGIN
    -- Check if this is the last admin
    SELECT COUNT(*) = 1 INTO is_last_admin
    FROM users
    WHERE role = 'admin';

    IF is_last_admin AND EXISTS (
        SELECT 1 FROM users 
        WHERE id = user_id AND role = 'admin'
    ) THEN
        RAISE EXCEPTION 'Cannot delete the last admin user';
    END IF;

    -- Store user's name in transactions before deleting
    UPDATE tool_transactions
    SET 
        deleted_from_user_name = (SELECT name FROM users WHERE id = user_id),
        from_user_id = NULL
    WHERE from_user_id = user_id;

    UPDATE tool_transactions
    SET 
        deleted_to_user_name = (SELECT name FROM users WHERE id = user_id),
        to_user_id = NULL
    WHERE to_user_id = user_id;

    -- Delete from both users table and auth.users
    DELETE FROM users WHERE id = user_id;
    DELETE FROM auth.users WHERE id = user_id;
END;
$$;


ALTER FUNCTION "public"."delete_user"("user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."detach_tracker_from_tool"("p_tool_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_company_id uuid := public.get_user_company_id(auth.uid());
  v_serial text;
  v_mount_type text;
  v_actor_name text;
  v_tool_number text;
  v_tool_name text;
  v_tool_owner uuid;
  v_tracker_label text;
  v_location text;
  v_stored_at text;
  v_notes text;
begin
  select tta.serial, tta.mount_type into v_serial, v_mount_type
    from public.tracker_tool_assignments tta
   where tta.tool_id = p_tool_id
     and tta.company_id = v_company_id
     and tta.detached_at is null
   limit 1;

  update public.tracker_tool_assignments
     set detached_at = now(), detached_by = auth.uid()
   where tool_id = p_tool_id
     and company_id = v_company_id
     and detached_at is null;

  update public.tools
     set last_latitude = null,
         last_longitude = null,
         last_location_recorded_at = null,
         last_location_updated_at = now(),
         last_location_serial = null
   where id = p_tool_id
     and company_id = v_company_id;

  if v_serial is null then
    return;
  end if;

  select coalesce(u.name, 'Someone') into v_actor_name
    from public.users u where u.id = auth.uid();
  select t.number, t.name, t.current_owner
    into v_tool_number, v_tool_name, v_tool_owner
    from public.tools t where t.id = p_tool_id;
  v_tracker_label := public.tracker_display_name(v_serial, v_company_id);

  select tx.location, tx.stored_at into v_location, v_stored_at
    from public.tool_transactions tx
   where tx.tool_id = p_tool_id
   order by tx.timestamp desc
   limit 1;

  v_notes := coalesce(v_tracker_label, v_serial)
    || ' detached from #' || coalesce(v_tool_number, '?')
    || ' - ' || coalesce(v_tool_name, 'Tool')
    || ' by ' || coalesce(v_actor_name, 'Someone')
    || ' (' || coalesce(v_mount_type, 'temporary') || ')';

  insert into public.tool_transactions (
    tool_id, from_user_id, to_user_id, location, stored_at,
    notes, company_id, attribution
  ) values (
    p_tool_id,
    null,
    v_tool_owner,
    coalesce(v_location, 'Not specified'),
    coalesce(v_stored_at, 'N/A'),
    v_notes,
    v_company_id,
    'Tracker detached'
  );

  insert into public.company_events
    (company_id, event_type, actor_id, actor_name, target_type, target_id, target_label, details)
  values (
    v_company_id,
    'tracker_detached',
    auth.uid(),
    coalesce(v_actor_name, 'Someone'),
    'tool',
    p_tool_id,
    '#' || coalesce(v_tool_number, '?') || ' - ' || coalesce(v_tool_name, 'Tool'),
    v_notes
  );
end;
$$;


ALTER FUNCTION "public"."detach_tracker_from_tool"("p_tool_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."duplicate_tools"("p_source_tool_id" "uuid", "p_company_id" "uuid", "p_actor_id" "uuid", "p_actor_name" "text", "p_copies" "jsonb", "p_location" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $_$
declare
    v_source tools%rowtype;
    v_base text;
    v_max integer;
    v_next integer;
    v_qty integer;
    v_owner_ids uuid[] := '{}'::uuid[];
    v_item jsonb;
    v_owner_text text;
    v_owner_id uuid;
    v_owner_name text;
    v_candidate text;
    v_tool_id uuid;
    v_inserted boolean;
    v_attempt integer;
    v_location text;
    v_created jsonb := '[]'::jsonb;
    v_owner_count integer;
    v_details text;
    v_mode text;
    v_limit integer;
    v_count integer;
    i integer;
begin
    if p_copies is null or jsonb_typeof(p_copies) <> 'array' then
        raise exception 'Copies must be a list';
    end if;

    v_qty := jsonb_array_length(p_copies);
    if v_qty < 1 or v_qty > 200 then
        raise exception 'Quantity must be between 1 and 200';
    end if;

    select * into v_source
    from tools
    where id = p_source_tool_id
      and company_id = p_company_id
      and is_deleted is not true;

    if not found then
        raise exception 'Tool not found';
    end if;

    for v_item in select value from jsonb_array_elements(p_copies)
    loop
        v_owner_text := v_item->>'owner_id';
        v_owner_id := null;
        if v_owner_text is not null and btrim(v_owner_text) <> '' and lower(btrim(v_owner_text)) <> 'null' then
            begin
                v_owner_id := v_owner_text::uuid;
            exception when invalid_text_representation then
                raise exception 'Invalid owner id';
            end;
            if not exists (
                select 1 from users
                where id = v_owner_id and company_id = p_company_id
            ) then
                raise exception 'Owner is not in this company';
            end if;
        end if;
        v_owner_ids := array_append(v_owner_ids, v_owner_id);
    end loop;

    -- Keep numbering stable if two admins duplicate at the same time.
    perform pg_advisory_xact_lock(hashtext(p_company_id::text || ':duplicate-tools')::bigint);

    select enforcement_mode, tool_limit
      into v_mode, v_limit
    from companies
    where id = p_company_id;

    if v_mode = 'enforce' and v_limit is not null then
        select count(*)::int into v_count
        from tools
        where company_id = p_company_id;

        if v_count + v_qty > v_limit then
            raise exception 'Tool limit reached (% of %). This batch of % would exceed it.', v_count, v_limit, v_qty;
        end if;
    end if;

    -- Same rule as the admin preview: strip a trailing " #123" from the name.
    v_base := btrim(regexp_replace(btrim(coalesce(v_source.name, '')), '[[:space:]]+#[[:digit:]]+$', ''));
    if v_base = '' then
        v_base := 'Tool';
    end if;

    select coalesce(max(substring(t.number from length(v_base) + 3)::integer), 0)
      into v_max
    from tools t
    where t.company_id = p_company_id
      and t.is_deleted is not true
      and length(t.number) > length(v_base) + 2
      and substring(t.number from 1 for length(v_base)) = v_base
      and substring(t.number from length(v_base) + 1 for 2) = ' #'
      and substring(t.number from length(v_base) + 3) ~ '^[0-9]{1,9}$';

    v_next := v_max + 1;

    if p_location is not null and btrim(p_location) <> '' then
        v_location := btrim(p_location);
    else
        select tx.location into v_location
        from tool_transactions tx
        where tx.tool_id = p_source_tool_id
        order by tx.timestamp desc nulls last, tx.created_at desc
        limit 1;

        if v_location is null or btrim(v_location) = '' then
            v_location := 'Not specified';
        end if;
    end if;
    v_location := normalize_location(p_company_id, v_location);

    for i in 1..v_qty loop
        v_owner_id := v_owner_ids[i];
        v_inserted := false;

        for v_attempt in 1..30 loop
            v_candidate := v_base || ' #' || v_next;
            begin
                insert into tools (
                    number,
                    name,
                    description,
                    photo_url,
                    company_id,
                    current_owner,
                    estimated_cost,
                    include_in_global_search,
                    tracker_required
                ) values (
                    v_candidate,
                    v_source.name,
                    v_source.description,
                    v_source.photo_url,
                    p_company_id,
                    v_owner_id,
                    v_source.estimated_cost,
                    coalesce(v_source.include_in_global_search, true),
                    coalesce(v_source.tracker_required, false)
                )
                returning id into v_tool_id;

                v_inserted := true;
                v_next := v_next + 1;
                exit;
            exception when unique_violation then
                v_next := v_next + 1;
            end;
        end loop;

        if not v_inserted then
            raise exception 'Could not find a free tool number';
        end if;

        insert into tool_checklists (tool_id, item_name, required, company_id)
        select v_tool_id, item_name, required, company_id
        from tool_checklists
        where tool_id = p_source_tool_id;

        insert into tool_images (tool_id, image_url, company_id, is_primary, thumb_url)
        select v_tool_id, image_url, company_id, is_primary, thumb_url
        from tool_images
        where tool_id = p_source_tool_id;

        v_owner_name := null;
        if v_owner_id is not null then
            select name into v_owner_name from users where id = v_owner_id;
        end if;

        insert into tool_transactions (
            tool_id,
            from_user_id,
            to_user_id,
            location,
            stored_at,
            notes,
            company_id,
            suppress_activity_feed
        ) values (
            v_tool_id,
            null,
            v_owner_id,
            v_location,
            'N/A',
            'Initial assignment on create (duplicate)',
            p_company_id,
            true
        );

        v_created := v_created || jsonb_build_array(jsonb_build_object(
            'tool_id', v_tool_id,
            'number', v_candidate,
            'name', v_source.name,
            'owner_id', v_owner_id,
            'owner_name', v_owner_name
        ));
    end loop;

    select count(distinct (item->>'owner_id'))::int
      into v_owner_count
    from jsonb_array_elements(v_created) item
    where coalesce(item->>'owner_id', '') <> '';

    v_details := coalesce(nullif(btrim(p_actor_name), ''), 'An admin')
        || ' duplicated ' || v_source.name
        || ' ' || v_qty || ' times, assigned tools to '
        || coalesce(v_owner_count, 0) || ' users.';

    insert into company_events (
        company_id,
        event_type,
        actor_id,
        actor_name,
        target_type,
        target_id,
        target_label,
        details,
        payload
    ) values (
        p_company_id,
        'tools_duplicated',
        p_actor_id,
        coalesce(nullif(btrim(p_actor_name), ''), 'An admin'),
        'tool',
        p_source_tool_id,
        v_source.name,
        v_details,
        v_created
    );

    return jsonb_build_object(
        'count', v_qty,
        'owner_count', coalesce(v_owner_count, 0),
        'source_name', v_source.name,
        'details', v_details,
        'tools', v_created
    );
end;
$_$;


ALTER FUNCTION "public"."duplicate_tools"("p_source_tool_id" "uuid", "p_company_id" "uuid", "p_actor_id" "uuid", "p_actor_name" "text", "p_copies" "jsonb", "p_location" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_company_active"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
begin
  if not public.is_company_active(NEW.company_id) then
    raise exception
      using message = 'Account suspended. Please contact billing to reactivate.';
  end if;
  return NEW;
end;
$$;


ALTER FUNCTION "public"."enforce_company_active"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_tool_limit"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
declare
  v_ok boolean;
  v_msg text;
  v_mode text;
begin
  select enforcement_mode into v_mode from companies where id = NEW.company_id;
  if v_mode is null or v_mode = 'off' then
    return NEW;
  end if;

  select ok, message into v_ok, v_msg from check_company_limits(NEW.company_id, 'tool');

  if v_mode = 'observe' then
    if not v_ok then
      raise notice 'Tool limit notice: %', v_msg;
    end if;
    return NEW;
  end if;

  if v_mode = 'enforce' and not v_ok then
    raise exception using message = v_msg;
  end if;

  return NEW;
end;
$$;


ALTER FUNCTION "public"."enforce_tool_limit"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_user_limit"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
declare
  v_ok boolean;
  v_msg text;
  v_mode text;
begin
  select enforcement_mode into v_mode from companies where id = NEW.company_id;
  if v_mode is null or v_mode = 'off' then
    return NEW;
  end if;

  select ok, message into v_ok, v_msg from check_company_limits(NEW.company_id, 'user');

  if v_mode = 'observe' then
    if not v_ok then
      raise notice 'User limit notice: %', v_msg;
    end if;
    return NEW;
  end if;

  if v_mode = 'enforce' and not v_ok then
    raise exception using message = v_msg;
  end if;

  return NEW;
end;
$$;


ALTER FUNCTION "public"."enforce_user_limit"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."ensure_single_primary"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  -- Case A: this row is being marked primary  demote the rest
  IF NEW.is_primary THEN
    UPDATE public.tool_images
    SET    is_primary = false
    WHERE  tool_id = NEW.tool_id
      AND  id <> NEW.id;
  -- Case B: not primary, but none exist yet  promote this one
  ELSE
    IF NOT EXISTS (
         SELECT 1
         FROM   public.tool_images
         WHERE  tool_id = NEW.tool_id
           AND  is_primary
           AND  id <> NEW.id
       ) THEN
      NEW.is_primary := true;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."ensure_single_primary"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."extract_tool_number"("text_number" "text") RETURNS integer
    LANGUAGE "sql" IMMUTABLE
    AS $$
  SELECT COALESCE(
    (regexp_match(text_number, '^\d+'))[1]::integer,
    999999  -- Tools without numbers go to the end
  );
$$;


ALTER FUNCTION "public"."extract_tool_number"("text_number" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_companies_overview"() RETURNS TABLE("id" "uuid", "name" "text", "is_active" boolean, "created_at" timestamp with time zone, "suspended_at" timestamp with time zone, "notes" "text", "user_count" bigint, "tool_count" bigint, "last_activity" timestamp with time zone, "user_limit" integer, "tool_limit" integer, "enforcement_mode" "text", "tier_name" "text", "billing_cycle" "text", "plan_id" "text", "trial_expires_at" timestamp with time zone, "personal_tools_enabled" boolean, "trackers_enabled" boolean, "tool_costing_enabled" boolean)
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  -- return nothing if not superadmin
  select * from (
    select
      c.id,
      c.name,
      c.is_active,
      c.created_at,
      c.suspended_at,
      c.notes,
      coalesce(u.user_count, 0) as user_count,
      coalesce(t.tool_count, 0) as tool_count,
      la.last_activity,
      c.user_limit,
      c.tool_limit,
      c.enforcement_mode,
      c.tier_name,
      c.billing_cycle,
      c.plan_id,
      c.trial_expires_at,
      c.personal_tools_enabled,
      c.trackers_enabled,
      c.tool_costing_enabled
    from companies c
    left join (
      select company_id, count(*)::bigint as user_count
      from users
      group by company_id
    ) u on u.company_id = c.id
    left join (
      select company_id, count(*)::bigint as tool_count
      from tools
      group by company_id
    ) t on t.company_id = c.id
    left join (
      select company_id, max(created_at) as last_activity
      from tool_transactions
      group by company_id
    ) la on la.company_id = c.id
    order by c.created_at desc
  ) sub
  where is_superadmin(auth.uid());
$$;


ALTER FUNCTION "public"."get_companies_overview"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_company_aliases"("p_company_id" "uuid") RETURNS TABLE("id" "uuid", "alias" "text", "normalized_location" "text", "created_at" timestamp with time zone, "created_by_name" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        la.id,
        la.alias,
        la.normalized_location,
        la.created_at,
        u.name as created_by_name
    FROM location_aliases la
    LEFT JOIN users u ON la.created_by = u.id
    WHERE la.company_id = p_company_id
    ORDER BY la.normalized_location, la.alias;
END;
$$;


ALTER FUNCTION "public"."get_company_aliases"("p_company_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_company_settings"("p_company_id" "uuid") RETURNS TABLE("id" "uuid", "company_id" "uuid", "default_location" "text", "default_owner_id" "uuid", "default_owner_name" "text", "created_at" timestamp with time zone, "updated_at" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        cs.id,
        cs.company_id,
        cs.default_location,
        cs.default_owner_id,
        COALESCE(u.name, 'User not found') as default_owner_name,
        cs.created_at,
        cs.updated_at
    FROM company_settings cs
    LEFT JOIN users u ON cs.default_owner_id = u.id
    WHERE cs.company_id = p_company_id;
END;
$$;


ALTER FUNCTION "public"."get_company_settings"("p_company_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_my_company_settings"() RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_company_id uuid;
  v_result json;
BEGIN
  SELECT company_id INTO v_company_id FROM users WHERE id = auth.uid();
  IF v_company_id IS NULL THEN
    RETURN json_build_object('error', 'User not found or not associated with a company');
  END IF;

  SELECT json_build_object(
    'id', cs.id,
    'company_id', cs.company_id,
    'default_location', cs.default_location,
    'default_owner_id', cs.default_owner_id,
    'default_owner_name', u.name,
    'use_default_location', cs.use_default_location,
    'use_default_owner', cs.use_default_owner,
    'auto_export_enabled', cs.auto_export_enabled,
    'auto_export_frequency', cs.auto_export_frequency,
    'auto_export_recipients', cs.auto_export_recipients,
    'auto_export_last_sent_at', cs.auto_export_last_sent_at,
    'company_export_enabled', cs.company_export_enabled,
    'company_export_frequency', cs.company_export_frequency,
    'company_export_recipients', cs.company_export_recipients,
    'company_export_last_sent_at', cs.company_export_last_sent_at,
    'created_at', cs.created_at,
    'updated_at', cs.updated_at
  ) INTO v_result
  FROM company_settings cs
  LEFT JOIN users u ON cs.default_owner_id = u.id
  WHERE cs.company_id = v_company_id;

  RETURN COALESCE(v_result, json_build_object('settings', null));
END;
$$;


ALTER FUNCTION "public"."get_my_company_settings"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_user_company_id"("user_id" "uuid") RETURNS "uuid"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT company_id FROM users WHERE id = user_id;
$$;


ALTER FUNCTION "public"."get_user_company_id"("user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_new_user"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
   begin
     update auth.users
     set raw_user_meta_data = jsonb_set(
       coalesce(raw_user_meta_data, '{}'),
       '{role}',
       to_jsonb((select role from public.users where id = new.id))
     )
     where id = new.id;
     return new;
   end;
   $$;


ALTER FUNCTION "public"."handle_new_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_admin"("uid" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM users
    WHERE id = uid
    AND role = 'admin'
  );
$$;


ALTER FUNCTION "public"."is_admin"("uid" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_company_active"("cid" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    AS $$
  select coalesce( (select is_active
                      from public.companies
                     where id = cid), false );
$$;


ALTER FUNCTION "public"."is_company_active"("cid" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_superadmin"("uid" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM users 
    WHERE id = uid AND role = 'superadmin'
  );
$$;


ALTER FUNCTION "public"."is_superadmin"("uid" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."join_company_with_code"("p_user_id" "uuid", "p_code" "text") RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_company_id uuid;
  v_role text;
  v_current uuid;
  v_code text;
BEGIN
  v_code := upper(trim(coalesce(p_code, '')));
  IF v_code = '' THEN
    RAISE EXCEPTION 'Access code is required';
  END IF;

  SELECT company_id INTO v_current FROM users WHERE id = p_user_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Account not found';
  END IF;
  IF v_current IS NOT NULL THEN
    RAISE EXCEPTION 'You are already part of a company';
  END IF;

  SELECT company_id, role INTO v_company_id, v_role
    FROM company_access_codes
   WHERE code = v_code AND is_active IS TRUE;

  IF v_company_id IS NULL OR v_role IS NULL THEN
    RAISE EXCEPTION 'Invalid access code';
  END IF;

  UPDATE users
     SET company_id = v_company_id,
         role = v_role
   WHERE id = p_user_id;

  RETURN json_build_object(
    'success', true,
    'company_id', v_company_id,
    'role', v_role
  );
END;
$$;


ALTER FUNCTION "public"."join_company_with_code"("p_user_id" "uuid", "p_code" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."list_admin_activity_feed"("p_query" "text" DEFAULT ''::"text", "p_limit" integer DEFAULT 10, "p_offset" integer DEFAULT 0) RETURNS "jsonb"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_q text := left(btrim(coalesce(p_query, '')), 100);
  v_like text;
  v_limit integer := least(greatest(coalesce(p_limit, 10), 1), 100);
  v_offset integer := least(greatest(coalesce(p_offset, 0), 0), 100000);
  v_need integer;
  v_total bigint;
  v_rows jsonb;
BEGIN
  -- A generic plan cannot see the search text, so it will not use the trigram
  -- indexes. Force a custom plan for this call only.
  PERFORM set_config('plan_cache_mode', 'force_custom_plan', true);

  -- ESCAPE '\' so a search for "_" or "%" is literal, not a wildcard.
  v_like := '%' || replace(replace(replace(lower(v_q), '\', '\\'), '%', '\%'), '_', '\_') || '%';
  v_need := v_offset + v_limit;

  IF v_q = '' THEN
    SELECT
      (SELECT count(*) FROM tool_transactions WHERE suppress_activity_feed = false) +
      (SELECT count(*) FROM company_events)
    INTO v_total;

    WITH windowed AS (
      (
        SELECT
          'tx'::text AS kind,
          tx.id AS item_id,
          coalesce(tx."timestamp", tx.created_at) AS ts,
          tx.tool_id,
          t.number AS tool_number,
          t.name AS tool_name,
          fu.name AS from_user_name,
          tu.name AS to_user_name,
          tx.location,
          tx.stored_at,
          tx.notes,
          tx.attribution,
          tx.deleted_from_user_name,
          tx.deleted_to_user_name,
          tx.deleted_tool_number,
          tx.deleted_tool_name,
          NULL::text AS event_type,
          NULL::text AS actor_name,
          NULL::text AS target_label,
          NULL::text AS details,
          NULL::jsonb AS payload
        FROM (
          SELECT *
          FROM tool_transactions
          WHERE suppress_activity_feed = false
          ORDER BY "timestamp" DESC NULLS LAST, id DESC
          LIMIT v_need
        ) tx
        LEFT JOIN tools t ON t.id = tx.tool_id
        LEFT JOIN users fu ON fu.id = tx.from_user_id
        LEFT JOIN users tu ON tu.id = tx.to_user_id
      )
      UNION ALL
      (
        SELECT
          'event'::text,
          e.id,
          e.created_at,
          NULL::uuid,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          NULL::text,
          e.event_type,
          e.actor_name,
          e.target_label,
          e.details,
          e.payload
        FROM (
          SELECT *
          FROM company_events
          ORDER BY created_at DESC, id DESC
          LIMIT v_need
        ) e
      )
    ),
    paged AS (
      SELECT *
      FROM windowed
      ORDER BY ts DESC, item_id DESC
      LIMIT v_limit
      OFFSET v_offset
    )
    SELECT coalesce(
      jsonb_agg(to_jsonb(feed_row) ORDER BY feed_row.ts DESC, feed_row.item_id DESC),
      '[]'::jsonb
    )
    INTO v_rows
    FROM paged feed_row;

    RETURN jsonb_build_object('total', coalesce(v_total, 0), 'rows', coalesce(v_rows, '[]'::jsonb));
  END IF;

  WITH tx_ids AS (
    SELECT tx.id
    FROM tool_transactions tx
    JOIN tools t ON t.id = tx.tool_id
    WHERE tx.suppress_activity_feed = false
      AND lower(t.name) LIKE v_like ESCAPE '\'
    UNION
    SELECT tx.id
    FROM tool_transactions tx
    JOIN tools t ON t.id = tx.tool_id
    WHERE tx.suppress_activity_feed = false
      AND lower(t.number) LIKE v_like ESCAPE '\'
    UNION
    SELECT tx.id
    FROM tool_transactions tx
    JOIN users u ON u.id = tx.from_user_id
    WHERE tx.suppress_activity_feed = false
      AND lower(u.name) LIKE v_like ESCAPE '\'
    UNION
    SELECT tx.id
    FROM tool_transactions tx
    JOIN users u ON u.id = tx.to_user_id
    WHERE tx.suppress_activity_feed = false
      AND lower(u.name) LIKE v_like ESCAPE '\'
    UNION
    SELECT tx.id
    FROM tool_transactions tx
    WHERE tx.suppress_activity_feed = false
      AND lower(
      coalesce(tx.location, '') || ' ' ||
      coalesce(tx.stored_at, '') || ' ' ||
      coalesce(tx.notes, '') || ' ' ||
      coalesce(tx.attribution, '') || ' ' ||
      coalesce(tx.deleted_from_user_name, '') || ' ' ||
      coalesce(tx.deleted_to_user_name, '') || ' ' ||
      coalesce(tx.deleted_tool_number, '') || ' ' ||
      coalesce(tx.deleted_tool_name, '')
    ) LIKE v_like ESCAPE '\'
  ),
  ev_ids AS (
    SELECT e.id
    FROM company_events e
    WHERE lower(
      coalesce(e.actor_name, '') || ' ' ||
      coalesce(e.target_label, '') || ' ' ||
      coalesce(e.details, '') || ' ' ||
      coalesce(
        CASE e.event_type
          WHEN 'tool_created' THEN 'tool created'
          WHEN 'tool_deleted' THEN 'tool deleted'
          WHEN 'user_added' THEN 'user added'
          WHEN 'user_joined' THEN 'user joined'
          WHEN 'user_removed' THEN 'user removed'
          WHEN 'user_left' THEN 'user left'
          WHEN 'tracker_attached' THEN 'tracker attached'
          WHEN 'tracker_detached' THEN 'tracker removed'
          ELSE replace(e.event_type, '_', ' ')
        END,
        ''
      )
    ) LIKE v_like ESCAPE '\'
       OR lower(coalesce(e.payload::text, '')) LIKE v_like ESCAPE '\'
  ),
  combined AS MATERIALIZED (
    SELECT
      'tx'::text AS kind,
      tx.id AS item_id,
      coalesce(tx."timestamp", tx.created_at) AS ts,
      tx.tool_id,
      t.number AS tool_number,
      t.name AS tool_name,
      fu.name AS from_user_name,
      tu.name AS to_user_name,
      tx.location,
      tx.stored_at,
      tx.notes,
      tx.attribution,
      tx.deleted_from_user_name,
      tx.deleted_to_user_name,
      tx.deleted_tool_number,
      tx.deleted_tool_name,
      NULL::text AS event_type,
      NULL::text AS actor_name,
      NULL::text AS target_label,
      NULL::text AS details,
      NULL::jsonb AS payload
    FROM tx_ids ids
    JOIN tool_transactions tx ON tx.id = ids.id
    LEFT JOIN tools t ON t.id = tx.tool_id
    LEFT JOIN users fu ON fu.id = tx.from_user_id
    LEFT JOIN users tu ON tu.id = tx.to_user_id
    UNION ALL
    SELECT
      'event'::text,
      e.id,
      e.created_at,
      NULL::uuid,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      NULL::text,
      e.event_type,
      e.actor_name,
      e.target_label,
      e.details,
      e.payload
    FROM ev_ids ids
    JOIN company_events e ON e.id = ids.id
  ),
  stats AS (
    SELECT count(*)::bigint AS total_count FROM combined
  ),
  paged AS (
    SELECT *
    FROM combined
    ORDER BY ts DESC, item_id DESC
    LIMIT v_limit
    OFFSET v_offset
  )
  SELECT
    (SELECT total_count FROM stats),
    coalesce((
      SELECT jsonb_agg(to_jsonb(feed_row) ORDER BY feed_row.ts DESC, feed_row.item_id DESC)
      FROM paged feed_row
    ), '[]'::jsonb)
  INTO v_total, v_rows;

  RETURN jsonb_build_object('total', coalesce(v_total, 0), 'rows', coalesce(v_rows, '[]'::jsonb));
END;
$$;


ALTER FUNCTION "public"."list_admin_activity_feed"("p_query" "text", "p_limit" integer, "p_offset" integer) OWNER TO "postgres";


COMMENT ON FUNCTION "public"."list_admin_activity_feed"("p_query" "text", "p_limit" integer, "p_offset" integer) IS 'Paged admin activity feed (tool transactions + company events). Duplicate-batch assignments are hidden; their detail lives on the tools_duplicated event.';



CREATE OR REPLACE FUNCTION "public"."list_tool_search_aliases"("p_tool_id" "uuid") RETURNS TABLE("id" "uuid", "alias" "text", "source" "text", "created_at" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_company_id uuid := public.get_user_company_id(auth.uid());
BEGIN
  IF v_company_id IS NULL AND NOT public.is_superadmin(auth.uid()) THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM tools t
    WHERE t.id = p_tool_id
      AND (t.company_id = v_company_id OR public.is_superadmin(auth.uid()))
  ) THEN
    RAISE EXCEPTION 'Tool not found';
  END IF;

  RETURN QUERY
  SELECT a.id, a.alias, a.source, a.created_at
  FROM tool_search_aliases a
  WHERE a.tool_id = p_tool_id
  ORDER BY a.source, lower(a.alias);
END;
$$;


ALTER FUNCTION "public"."list_tool_search_aliases"("p_tool_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."log_group_activity"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_actor_id uuid;
  v_actor_name text;
  v_action text;
  v_group_id uuid;
  v_group_name text;
  v_company_id uuid;
begin
  v_actor_id := auth.uid();

  if (tg_op = 'INSERT') then
    v_action := 'created';
    v_group_id := new.id;
    v_group_name := new.name;
    v_company_id := new.company_id;
    if v_actor_id is null then
      v_actor_id := new.created_by;
    end if;
  elsif (tg_op = 'DELETE') then
    v_action := 'deleted';
    v_group_id := old.id;
    v_group_name := old.name;
    v_company_id := old.company_id;
    if v_actor_id is null then
      v_actor_id := old.created_by;
    end if;
  else
    return coalesce(new, old);
  end if;

  select name into v_actor_name from public.users where id = v_actor_id;

  insert into public.group_activity_log (
    company_id,
    group_id,
    group_name,
    action,
    actor_user_id,
    actor_name
  ) values (
    v_company_id,
    v_group_id,
    v_group_name,
    v_action,
    v_actor_id,
    v_actor_name
  );

  return coalesce(new, old);
end;
$$;


ALTER FUNCTION "public"."log_group_activity"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."maybe_queue_weekly_export_runs"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_settings public.export_schedule_settings;
  v_now_et timestamp;
  v_today date;
  v_weekday smallint;
  v_minutes_of_day int;
  v_target_minutes_of_day int;
begin
  select * into v_settings from public.export_schedule_settings where id = true;
  if v_settings is null then
    return;
  end if;

  v_now_et := now() at time zone 'America/New_York';
  v_today := v_now_et::date;
  v_weekday := extract(dow from v_now_et);
  v_minutes_of_day := extract(hour from v_now_et) * 60 + extract(minute from v_now_et);
  v_target_minutes_of_day := v_settings.hour * 60 + v_settings.minute;

  -- Due if it's the right weekday, we're within 5 minutes after the target
  -- time (this function runs every 5 min via cron), and we haven't already
  -- queued today.
  if v_weekday <> v_settings.weekday then
    return;
  end if;
  if v_minutes_of_day < v_target_minutes_of_day or v_minutes_of_day >= v_target_minutes_of_day + 5 then
    return;
  end if;
  if v_settings.last_queued_date = v_today then
    return;
  end if;

  insert into public.scheduled_export_runs (company_id, export_type, run_at, status)
  select company_id, 'personal', now(), 'pending'
    from public.company_settings
   where coalesce(array_length(auto_export_recipients, 1), 0) > 0
  union all
  select company_id, 'company', now(), 'pending'
    from public.company_settings
   where coalesce(array_length(company_export_recipients, 1), 0) > 0;

  update public.export_schedule_settings
     set last_queued_date = v_today
   where id = true;
end;
$$;


ALTER FUNCTION "public"."maybe_queue_weekly_export_runs"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."next_company_tracker_number"("p_company_id" "uuid") RETURNS integer
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(min(n.num), 1)
  from generate_series(1, (
    select coalesce(max(company_number), 0) + 1
    from public.tracker_company_assignments
    where company_id = p_company_id and released_at is null
  )) as n(num)
  where not exists (
    select 1 from public.tracker_company_assignments tca
    where tca.company_id = p_company_id
      and tca.released_at is null
      and tca.company_number = n.num
  );
$$;


ALTER FUNCTION "public"."next_company_tracker_number"("p_company_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."normalize_location"("p_company_id" "uuid", "p_input_location" "text") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
    v_normalized_location text;
BEGIN
    -- Look for exact alias match (case-insensitive)
    SELECT normalized_location INTO v_normalized_location
    FROM location_aliases
    WHERE company_id = p_company_id 
    AND LOWER(TRIM(alias)) = LOWER(TRIM(p_input_location))
    LIMIT 1;
    
    -- Return normalized location if found, otherwise return original
    RETURN COALESCE(v_normalized_location, TRIM(p_input_location));
END;
$$;


ALTER FUNCTION "public"."normalize_location"("p_company_id" "uuid", "p_input_location" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."normalize_search_text"("p_input" "text") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    AS $$
  SELECT lower(regexp_replace(coalesce(p_input, ''), '[^a-zA-Z0-9]+', '', 'g'));
$$;


ALTER FUNCTION "public"."normalize_search_text"("p_input" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reclaim_tracker_to_global"("p_serial" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if not public.is_superadmin(auth.uid()) then
    raise exception 'Only a superadmin can reclaim trackers';
  end if;

  update public.tracker_tool_assignments
     set detached_at = now(), detached_by = auth.uid()
   where serial = p_serial and detached_at is null;

  update public.tracker_company_assignments
     set released_at = now(), released_by = auth.uid()
   where serial = p_serial and released_at is null;
end;
$$;


ALTER FUNCTION "public"."reclaim_tracker_to_global"("p_serial" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."recompute_company_active_on_delete"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
declare
  v_user_limit integer;
  v_tool_limit integer;
  v_user_count integer;
  v_tool_count integer;
  v_over boolean := false;
begin
  if old.company_id is null then
    return old;
  end if;

  select user_limit, tool_limit
    into v_user_limit, v_tool_limit
  from public.companies
  where id = old.company_id;

  select count(*)::int into v_user_count
  from public.users
  where company_id = old.company_id;

  select count(*)::int into v_tool_count
  from public.tools
  where company_id = old.company_id;

  if v_user_limit is not null and v_user_count > v_user_limit then
    v_over := true;
  end if;
  if v_tool_limit is not null and v_tool_count > v_tool_limit then
    v_over := true;
  end if;

  if not v_over then
    update public.companies
    set is_active = true,
        suspended_at = null
    where id = old.company_id
      and is_active = false;
  end if;

  return old;
end;
$$;


ALTER FUNCTION "public"."recompute_company_active_on_delete"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."recompute_group_members_global_search"("p_group_id" "uuid") RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_tool_id uuid;
  v_count integer := 0;
BEGIN
  FOR v_tool_id IN
    SELECT m.tool_id
    FROM tool_group_members m
    WHERE m.group_id = p_group_id
  LOOP
    PERFORM public.recompute_tool_include_in_global_search(v_tool_id);
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END;
$$;


ALTER FUNCTION "public"."recompute_group_members_global_search"("p_group_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."recompute_tool_include_in_global_search"("p_tool_id" "uuid") RETURNS boolean
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_include boolean;
BEGIN
  -- Visible if: no active group memberships OR any active group opts into global search.
  -- Default / ambiguous → true.
  SELECT COALESCE(
    (
      -- No active memberships → visible
      NOT EXISTS (
        SELECT 1
        FROM tool_group_members m
        JOIN tool_groups g ON g.id = m.group_id
        WHERE m.tool_id = p_tool_id
          AND g.is_deleted IS NOT TRUE
      )
    )
    OR
    (
      -- Any active group that includes members in global search → visible
      EXISTS (
        SELECT 1
        FROM tool_group_members m
        JOIN tool_groups g ON g.id = m.group_id
        WHERE m.tool_id = p_tool_id
          AND g.is_deleted IS NOT TRUE
          AND g.default_include_in_global_search = true
      )
    ),
    true
  )
  INTO v_include;

  UPDATE tools
  SET include_in_global_search = v_include
  WHERE id = p_tool_id
    AND include_in_global_search IS DISTINCT FROM v_include;

  RETURN v_include;
END;
$$;


ALTER FUNCTION "public"."recompute_tool_include_in_global_search"("p_tool_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."refresh_tool_current_location"("p_tool_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_serial text;
  v_fix    record;
begin
  select serial into v_serial
  from public.tracker_tool_assignments
  where tool_id = p_tool_id and detached_at is null
  limit 1;

  if v_serial is null then
    return;
  end if;

  select * into v_fix from public.tracker_latest_fix(v_serial);

  if v_fix.latitude is null then
    return;
  end if;

  update public.tools t
     set last_latitude = v_fix.latitude,
         last_longitude = v_fix.longitude,
         last_location_recorded_at = v_fix.recorded_at,
         last_location_updated_at = now(),
         last_location_serial = v_serial,
         last_battery = coalesce(v_fix.battery, t.last_battery)
   where t.id = p_tool_id;
end;
$$;


ALTER FUNCTION "public"."refresh_tool_current_location"("p_tool_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."remove_user_from_company"("p_user_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_company_id uuid;
  v_role       text;
  v_name       text;
  v_admins     int;
BEGIN
  SELECT company_id, role, name INTO v_company_id, v_role, v_name
    FROM users WHERE id = p_user_id;

  IF v_company_id IS NULL THEN
    RETURN;  -- already detached / no-op
  END IF;

  -- Never strand a company without an admin.
  IF v_role = 'admin' THEN
    SELECT COUNT(*) INTO v_admins FROM users
     WHERE company_id = v_company_id AND role = 'admin';
    IF v_admins <= 1 THEN
      RAISE EXCEPTION 'Cannot remove the last admin from the company';
    END IF;
  END IF;

  -- Preserve their name on this company's transaction history.
  UPDATE tool_transactions
     SET deleted_from_user_name = v_name, from_user_id = NULL
   WHERE from_user_id = p_user_id;
  UPDATE tool_transactions
     SET deleted_to_user_name = v_name, to_user_id = NULL
   WHERE to_user_id = p_user_id;

  -- Keep the tools under their name ("Name (removed)") instead of unassigning.
  UPDATE tools
     SET current_owner = NULL, deleted_owner_name = v_name
   WHERE current_owner = p_user_id;

  -- Clear them as the company default owner, if set.
  UPDATE company_settings SET default_owner_id = NULL WHERE default_owner_id = p_user_id;

  -- Detach the account. Account + personal tools survive.
  UPDATE users SET company_id = NULL, role = 'tech' WHERE id = p_user_id;
END;
$$;


ALTER FUNCTION "public"."remove_user_from_company"("p_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."replace_tool_ai_aliases"("p_tool_id" "uuid", "p_aliases" "text"[]) RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_company_id uuid;
  v_alias text;
  v_count int := 0;
BEGIN
  -- Intended for service_role / edge functions (SECURITY DEFINER).
  SELECT company_id INTO v_company_id FROM tools WHERE id = p_tool_id;
  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'Tool not found';
  END IF;

  DELETE FROM tool_search_aliases
  WHERE tool_id = p_tool_id AND source = 'ai';

  IF p_aliases IS NOT NULL THEN
    FOREACH v_alias IN ARRAY p_aliases LOOP
      IF trim(coalesce(v_alias, '')) = '' THEN
        CONTINUE;
      END IF;
      INSERT INTO tool_search_aliases (tool_id, company_id, alias, source)
      VALUES (p_tool_id, v_company_id, trim(v_alias), 'ai')
      ON CONFLICT (tool_id, (lower(alias))) DO NOTHING;
      v_count := v_count + 1;
    END LOOP;
  END IF;

  RETURN json_build_object('success', true, 'count', v_count);
END;
$$;


ALTER FUNCTION "public"."replace_tool_ai_aliases"("p_tool_id" "uuid", "p_aliases" "text"[]) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."search_tools"("p_company_id" "uuid", "p_term" "text", "p_limit" integer DEFAULT 50, "p_offset" integer DEFAULT 0, "p_scope" "text" DEFAULT 'global'::"text", "p_group_id" "uuid" DEFAULT NULL::"uuid", "p_owner_id" "uuid" DEFAULT NULL::"uuid") RETURNS TABLE("id" "uuid", "number" "text", "name" "text", "description" "text", "photo_url" "text", "owner_name" "text", "location" "text", "primary_thumb_url" "text", "primary_image_url" "text", "match_rank" integer, "include_in_global_search" boolean, "current_owner" "uuid")
    LANGUAGE "plpgsql" STABLE
    AS $$
DECLARE
  v_term text := trim(coalesce(p_term, ''));
  v_term_lower text := lower(trim(coalesce(p_term, '')));
  v_norm text := public.normalize_search_text(p_term);
  v_limit int := least(greatest(coalesce(p_limit, 50), 1), 100);
  v_offset int := greatest(coalesce(p_offset, 0), 0);
  v_scope text := lower(coalesce(nullif(trim(p_scope), ''), 'global'));
  v_sim_threshold real := 0.25;
BEGIN
  IF v_term = '' THEN
    RETURN;
  END IF;

  RETURN QUERY
  WITH scoped AS (
    SELECT t.*
    FROM tools t
    WHERE t.company_id = p_company_id
      AND t.is_deleted IS NOT TRUE
      AND (
        CASE v_scope
          WHEN 'global' THEN t.include_in_global_search = true
          WHEN 'company' THEN true
          WHEN 'group' THEN EXISTS (
            SELECT 1 FROM tool_group_members m
            WHERE m.tool_id = t.id AND m.group_id = p_group_id
          )
          WHEN 'mine' THEN t.current_owner = p_owner_id
          ELSE t.include_in_global_search = true
        END
      )
  ),
  -- Inclusive keyword stats (same loose rules as original search inclusion)
  alias_stats AS (
    SELECT
      a.tool_id,
      COUNT(*) FILTER (
        WHERE
          lower(a.alias) = v_term_lower
          OR lower(a.alias) LIKE '%' || v_term_lower || '%'
          OR (v_norm <> '' AND public.normalize_search_text(a.alias) LIKE '%' || v_norm || '%')
          OR (
            length(v_term_lower) >= 3
            AND (
              similarity(lower(a.alias), v_term_lower) >= v_sim_threshold
              OR lower(a.alias) % v_term_lower
            )
          )
      )::int AS match_count,
      MAX(
        GREATEST(
          CASE WHEN lower(a.alias) = v_term_lower THEN 100 ELSE 0 END,
          CASE WHEN lower(a.alias) LIKE v_term_lower || '%' THEN 90 ELSE 0 END,
          CASE WHEN lower(a.alias) LIKE '%' || v_term_lower || '%' THEN 80 ELSE 0 END,
          CASE
            WHEN v_norm <> ''
              AND public.normalize_search_text(a.alias) LIKE '%' || v_norm || '%'
            THEN 75 ELSE 0
          END,
          CASE
            WHEN length(v_term_lower) >= 3
              AND similarity(lower(a.alias), v_term_lower) >= 0.40
            THEN (55 + round(similarity(lower(a.alias), v_term_lower) * 30))::int
            ELSE 0
          END,
          -- Weak fuzzy still counts for inclusion/ranking, just scored lower
          CASE
            WHEN length(v_term_lower) >= 3
              AND similarity(lower(a.alias), v_term_lower) >= v_sim_threshold
            THEN (25 + round(similarity(lower(a.alias), v_term_lower) * 25))::int
            ELSE 0
          END
        )
      )::int AS best_quality
    FROM tool_search_aliases a
    INNER JOIN scoped s ON s.id = a.tool_id
    GROUP BY a.tool_id
  ),
  matched AS (
    SELECT
      s.id AS tool_id,
      GREATEST(
        -- Number
        CASE WHEN lower(s.number) = v_term_lower THEN 1000 ELSE 0 END,
        CASE WHEN lower(s.number) LIKE v_term_lower || '%' THEN 920 ELSE 0 END,

        -- Name always outranks keyword-only (keywords cap ~450)
        CASE WHEN lower(s.name) = v_term_lower THEN 980 ELSE 0 END,
        CASE WHEN lower(s.name) LIKE v_term_lower || '%' THEN 940 ELSE 0 END,
        CASE WHEN lower(s.name) LIKE '%' || v_term_lower || '%' THEN 880 ELSE 0 END,
        CASE
          WHEN v_norm <> ''
            AND public.normalize_search_text(coalesce(s.name, '')) LIKE '%' || v_norm || '%'
          THEN 860 ELSE 0
        END,
        CASE
          WHEN length(v_term_lower) >= 3
            AND similarity(lower(s.name), v_term_lower) >= v_sim_threshold
          THEN (700 + round(similarity(lower(s.name), v_term_lower) * 150))::int
          ELSE 0
        END,

        -- search_norm (name+description)
        CASE
          WHEN v_norm <> '' AND coalesce(s.search_norm, '') LIKE '%' || v_norm || '%'
          THEN 650 ELSE 0
        END,
        CASE
          WHEN v_norm <> ''
            AND length(v_norm) >= 3
            AND similarity(coalesce(s.search_norm, ''), v_norm) >= v_sim_threshold
          THEN (520 + round(similarity(coalesce(s.search_norm, ''), v_norm) * 100))::int
          ELSE 0
        END,

        -- Keywords: quality + count bonus (weak fuzzy lands near the bottom)
        CASE
          WHEN coalesce(als.match_count, 0) > 0 THEN
            LEAST(
              450,
              (
                CASE
                  WHEN als.best_quality >= 100 THEN 320
                  WHEN als.best_quality >= 80 THEN 260
                  WHEN als.best_quality >= 75 THEN 230
                  WHEN als.best_quality >= 55 THEN 180
                  ELSE 90
                END
                + LEAST(120, als.match_count * 25)
              )
            )
          ELSE 0
        END,

        -- Weaker non-name signals
        CASE WHEN lower(s.number) LIKE '%' || v_term_lower || '%' THEN 400 ELSE 0 END,
        CASE WHEN lower(coalesce(s.description, '')) LIKE '%' || v_term_lower || '%' THEN 120 ELSE 0 END,
        CASE WHEN EXISTS (
          SELECT 1 FROM users u
          WHERE u.id = s.current_owner AND lower(u.name) LIKE '%' || v_term_lower || '%'
        ) THEN 80 ELSE 0 END,
        CASE WHEN s.deleted_owner_name IS NOT NULL
              AND lower(s.deleted_owner_name) LIKE '%' || v_term_lower || '%' THEN 80 ELSE 0 END,
        CASE WHEN EXISTS (
          SELECT 1
          FROM tool_transactions tx
          WHERE tx.tool_id = s.id
            AND tx.company_id = p_company_id
            AND lower(tx.location) LIKE '%' || v_term_lower || '%'
          LIMIT 1
        ) THEN 60 ELSE 0 END
      ) AS rank_score
    FROM scoped s
    LEFT JOIN alias_stats als ON als.tool_id = s.id
    WHERE
      -- Same inclusion surface as original search_standardization (do not shrink)
      lower(s.number) LIKE '%' || v_term_lower || '%'
      OR lower(s.name) LIKE '%' || v_term_lower || '%'
      OR lower(coalesce(s.description, '')) LIKE '%' || v_term_lower || '%'
      OR (v_norm <> '' AND coalesce(s.search_norm, '') LIKE '%' || v_norm || '%')
      OR (length(v_term_lower) >= 3 AND (
           similarity(lower(s.name), v_term_lower) >= v_sim_threshold
           OR lower(s.name) % v_term_lower
           OR lower(s.number) % v_term_lower
         ))
      OR (v_norm <> '' AND length(v_norm) >= 3 AND similarity(coalesce(s.search_norm, ''), v_norm) >= v_sim_threshold)
      OR EXISTS (
        SELECT 1 FROM tool_search_aliases a
        WHERE a.tool_id = s.id AND (
          lower(a.alias) LIKE '%' || v_term_lower || '%'
          OR (v_norm <> '' AND public.normalize_search_text(a.alias) LIKE '%' || v_norm || '%')
          OR (length(v_term_lower) >= 3 AND (
            similarity(lower(a.alias), v_term_lower) >= v_sim_threshold
            OR lower(a.alias) % v_term_lower
          ))
        )
      )
      OR EXISTS (
        SELECT 1 FROM users u
        WHERE u.id = s.current_owner AND lower(u.name) LIKE '%' || v_term_lower || '%'
      )
      OR (
        s.deleted_owner_name IS NOT NULL
        AND lower(s.deleted_owner_name) LIKE '%' || v_term_lower || '%'
      )
      OR EXISTS (
        SELECT 1
        FROM tool_transactions tx
        WHERE tx.tool_id = s.id
          AND tx.company_id = p_company_id
          AND lower(tx.location) LIKE '%' || v_term_lower || '%'
        LIMIT 1
      )
  ),
  page AS (
    SELECT m.tool_id, m.rank_score
    FROM matched m
    WHERE m.rank_score > 0
    ORDER BY m.rank_score DESC, m.tool_id
    LIMIT v_limit
    OFFSET v_offset
  ),
  latest_tx AS (
    SELECT DISTINCT ON (tx.tool_id) tx.tool_id, tx.location
    FROM tool_transactions tx
    INNER JOIN page p ON p.tool_id = tx.tool_id
    WHERE tx.company_id = p_company_id
    ORDER BY tx.tool_id, tx.timestamp DESC
  ),
  primary_img AS (
    SELECT ti.tool_id, ti.thumb_url, ti.image_url
    FROM tool_images ti
    INNER JOIN page p ON p.tool_id = ti.tool_id
    WHERE ti.is_primary = true
  )
  SELECT
    t.id,
    t.number,
    t.name,
    t.description,
    t.photo_url,
    coalesce(
      u.name,
      CASE WHEN t.deleted_owner_name IS NOT NULL THEN t.deleted_owner_name || ' (removed)' END
    ) AS owner_name,
    coalesce(l.location, '') AS location,
    pi.thumb_url AS primary_thumb_url,
    pi.image_url AS primary_image_url,
    p.rank_score AS match_rank,
    t.include_in_global_search,
    t.current_owner
  FROM page p
  JOIN tools t ON t.id = p.tool_id
  LEFT JOIN users u ON u.id = t.current_owner
  LEFT JOIN latest_tx l ON l.tool_id = t.id
  LEFT JOIN primary_img pi ON pi.tool_id = t.id
  ORDER BY p.rank_score DESC, t.number_numeric NULLS LAST, t.number;
END;
$$;


ALTER FUNCTION "public"."search_tools"("p_company_id" "uuid", "p_term" "text", "p_limit" integer, "p_offset" integer, "p_scope" "text", "p_group_id" "uuid", "p_owner_id" "uuid") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."search_tools"("p_company_id" "uuid", "p_term" "text", "p_limit" integer, "p_offset" integer, "p_scope" "text", "p_group_id" "uuid", "p_owner_id" "uuid") IS 'Scoped tool search: inclusive matches, ordered by relevance (name first, then keywords)';



CREATE OR REPLACE FUNCTION "public"."set_checklist_items"("items" "jsonb") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
    -- Ensure the items are properly formatted as a JSON array
    IF jsonb_typeof(items) != 'array' THEN
        RAISE EXCEPTION 'Items must be a JSON array';
    END IF;

    -- Set the session variable with the JSON array
    PERFORM set_config('app.checklist_items', items::text, false);
END;
$$;


ALTER FUNCTION "public"."set_checklist_items"("items" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_group_include_members_in_global_search"("p_group_id" "uuid", "p_include" boolean) RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_company_id uuid;
  v_count integer;
BEGIN
  IF NOT public.is_admin(auth.uid()) AND NOT public.is_superadmin(auth.uid()) THEN
    RAISE EXCEPTION 'Only admins can update this setting';
  END IF;

  SELECT company_id INTO v_company_id
  FROM tool_groups
  WHERE id = p_group_id;

  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'Group not found';
  END IF;

  IF NOT public.is_superadmin(auth.uid())
     AND v_company_id IS DISTINCT FROM public.get_user_company_id(auth.uid()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  UPDATE tool_groups
  SET default_include_in_global_search = coalesce(p_include, true)
  WHERE id = p_group_id;

  -- Trigger also fires on UPDATE; call explicitly so callers get a count even if
  -- the value was unchanged (IS DISTINCT FROM won't fire trigger).
  v_count := public.recompute_group_members_global_search(p_group_id);

  RETURN json_build_object(
    'success', true,
    'include', coalesce(p_include, true),
    'members_recomputed', v_count
  );
END;
$$;


ALTER FUNCTION "public"."set_group_include_members_in_global_search"("p_group_id" "uuid", "p_include" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_tool_include_in_global_search"("p_tool_id" "uuid", "p_include" boolean) RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_company_id uuid;
BEGIN
  IF NOT public.is_admin(auth.uid()) AND NOT public.is_superadmin(auth.uid()) THEN
    RAISE EXCEPTION 'Only admins can update this setting';
  END IF;

  SELECT company_id INTO v_company_id FROM tools WHERE id = p_tool_id;
  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'Tool not found';
  END IF;

  IF NOT public.is_superadmin(auth.uid())
     AND v_company_id IS DISTINCT FROM public.get_user_company_id(auth.uid()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  UPDATE tools
  SET include_in_global_search = coalesce(p_include, true)
  WHERE id = p_tool_id;

  RETURN json_build_object('success', true);
END;
$$;


ALTER FUNCTION "public"."set_tool_include_in_global_search"("p_tool_id" "uuid", "p_include" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."store_deleted_user_name"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
BEGIN
    UPDATE tool_transactions SET deleted_from_user_name = OLD.name WHERE from_user_id = OLD.id;
    UPDATE tool_transactions SET deleted_to_user_name   = OLD.name WHERE to_user_id   = OLD.id;
    UPDATE tools SET current_owner = NULL, deleted_owner_name = OLD.name WHERE current_owner = OLD.id;
    RETURN OLD;
EXCEPTION
    WHEN OTHERS THEN
        RAISE NOTICE 'Error in store_deleted_user_name: %', SQLERRM;
        RETURN OLD;
END;
$$;


ALTER FUNCTION "public"."store_deleted_user_name"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."superadmin_company_tracker_history"("p_company_id" "uuid") RETURNS TABLE("serial" "text", "label" "text", "assigned_at" timestamp with time zone, "released_at" timestamp with time zone, "is_active" boolean, "company_number" integer)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select tca.serial,
         tr.label,
         tca.assigned_at,
         tca.released_at,
         (tca.released_at is null) as is_active,
         tca.company_number
  from public.tracker_company_assignments tca
  left join public.trackers tr on tr.serial = tca.serial
  where public.is_superadmin(auth.uid())
    and tca.company_id = p_company_id
  order by tca.assigned_at desc;
$$;


ALTER FUNCTION "public"."superadmin_company_tracker_history"("p_company_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."superadmin_company_trackers"() RETURNS TABLE("serial" "text", "label" "text", "company_id" "uuid", "company_name" "text", "assigned_at" timestamp with time zone, "last_seen_at" timestamp with time zone, "tool_id" "uuid", "tool_name" "text", "company_number" integer)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select tca.serial,
         tr.label,
         tca.company_id,
         c.name,
         tca.assigned_at,
         tr.last_seen_at,
         tta.tool_id,
         t.name,
         tca.company_number
  from public.tracker_company_assignments tca
  join public.companies c on c.id = tca.company_id
  left join public.trackers tr on tr.serial = tca.serial
  left join public.tracker_tool_assignments tta
    on tta.serial = tca.serial and tta.detached_at is null
  left join public.tools t on t.id = tta.tool_id
  where public.is_superadmin(auth.uid())
    and tca.released_at is null
  order by c.name, tca.company_number nulls last, tca.serial;
$$;


ALTER FUNCTION "public"."superadmin_company_trackers"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."superadmin_global_tracker_pool"() RETURNS TABLE("serial" "text", "label" "text", "last_seen_at" timestamp with time zone, "first_seen_at" timestamp with time zone)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select tr.serial, tr.label, tr.last_seen_at, tr.first_seen_at
  from public.trackers tr
  where public.is_superadmin(auth.uid())
    and tr.is_synthetic = false
    and not exists (
      select 1 from public.tracker_company_assignments tca
      where tca.serial = tr.serial and tca.released_at is null
    )
  order by tr.last_seen_at desc nulls last, tr.serial;
$$;


ALTER FUNCTION "public"."superadmin_global_tracker_pool"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."tool_breadcrumb"("p_tool_id" "uuid", "p_since" timestamp with time zone DEFAULT NULL::timestamp with time zone, "p_until" timestamp with time zone DEFAULT NULL::timestamp with time zone) RETURNS TABLE("serial" "text", "latitude" double precision, "longitude" double precision, "recorded_at" timestamp with time zone)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select tl.serial, tl.latitude, tl.longitude,
         coalesce(tl.recorded_at, tl.received_at) as recorded_at
  from public.tracker_tool_assignments tta
  join public.tracker_locations tl
    on tl.serial = tta.serial
   and tl.latitude is not null
   and tl.longitude is not null
   and coalesce(tl.recorded_at, tl.received_at) >= tta.attached_at
   and (tta.detached_at is null
        or coalesce(tl.recorded_at, tl.received_at) <= tta.detached_at)
  where tta.tool_id = p_tool_id
    and (
      tta.company_id = public.get_user_company_id(auth.uid())
      or public.is_superadmin(auth.uid())
    )
    and (p_since is null or coalesce(tl.recorded_at, tl.received_at) >= p_since)
    and (p_until is null or coalesce(tl.recorded_at, tl.received_at) <= p_until)
  order by recorded_at asc;
$$;


ALTER FUNCTION "public"."tool_breadcrumb"("p_tool_id" "uuid", "p_since" timestamp with time zone, "p_until" timestamp with time zone) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."tool_current_location"("p_tool_id" "uuid") RETURNS TABLE("serial" "text", "latitude" double precision, "longitude" double precision, "recorded_at" timestamp with time zone, "battery" double precision)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select tl.serial, tl.latitude, tl.longitude, tl.recorded_at, tl.battery
  from public.tracker_tool_assignments tta
  join public.tracker_locations tl
    on tl.serial = tta.serial
   and tl.latitude is not null
   and tl.longitude is not null
   and coalesce(tl.recorded_at, tl.received_at) >= tta.attached_at
   and (tta.detached_at is null
        or coalesce(tl.recorded_at, tl.received_at) <= tta.detached_at)
  where tta.tool_id = p_tool_id
    and tta.detached_at is null
  order by coalesce(tl.recorded_at, tl.received_at) desc
  limit 1;
$$;


ALTER FUNCTION "public"."tool_current_location"("p_tool_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."tool_tracker_history"("p_tool_id" "uuid") RETURNS TABLE("serial" "text", "mount_type" "text", "attached_at" timestamp with time zone, "detached_at" timestamp with time zone, "is_active" boolean)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select tta.serial,
         tta.mount_type,
         tta.attached_at,
         tta.detached_at,
         (tta.detached_at is null) as is_active
  from public.tracker_tool_assignments tta
  where tta.tool_id = p_tool_id
    and (
      tta.company_id = public.get_user_company_id(auth.uid())
      or public.is_superadmin(auth.uid())
    )
  order by tta.attached_at desc;
$$;


ALTER FUNCTION "public"."tool_tracker_history"("p_tool_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."tools_set_search_norm"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  NEW.search_norm := public.normalize_search_text(
    coalesce(NEW.name, '') || ' ' || coalesce(NEW.description, '')
  );
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."tools_set_search_norm"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."tracker_display_name"("p_serial" "text", "p_company_id" "uuid") RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select case
    when tca.company_number is not null then 'Tracker ' || tca.company_number
    else coalesce(tr.label, p_serial)
  end
  from public.trackers tr
  left join public.tracker_company_assignments tca
    on tca.serial = tr.serial and tca.company_id = p_company_id and tca.released_at is null
  where tr.serial = p_serial
  limit 1;
$$;


ALTER FUNCTION "public"."tracker_display_name"("p_serial" "text", "p_company_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."tracker_latest_fix"("p_serial" "text") RETURNS TABLE("latitude" double precision, "longitude" double precision, "recorded_at" timestamp with time zone, "battery" double precision)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select tl.latitude, tl.longitude,
         coalesce(tl.recorded_at, tl.received_at) as recorded_at,
         tl.battery
  from public.tracker_locations tl
  where tl.serial = p_serial
    and tl.latitude is not null
    and tl.longitude is not null
  order by coalesce(tl.recorded_at, tl.received_at) desc
  limit 1;
$$;


ALTER FUNCTION "public"."tracker_latest_fix"("p_serial" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."tracker_locations_sync_current"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_tool_id    uuid;
  v_fix_at     timestamptz;
begin
  if new.serial is null then
    return new;
  end if;

  insert into public.trackers (serial, first_seen_at, last_seen_at)
  values (new.serial, new.received_at, new.received_at)
  on conflict (serial) do update
    set last_seen_at = greatest(public.trackers.last_seen_at, excluded.last_seen_at);

  if new.latitude is null or new.longitude is null then
    return new;
  end if;

  v_fix_at := coalesce(new.recorded_at, new.received_at);

  select tta.tool_id into v_tool_id
  from public.tracker_tool_assignments tta
  where tta.serial = new.serial
    and tta.detached_at is null
  limit 1;

  if v_tool_id is null then
    return new;
  end if;

  update public.tools t
     set last_latitude = new.latitude,
         last_longitude = new.longitude,
         last_location_recorded_at = v_fix_at,
         last_location_updated_at = now(),
         last_location_serial = new.serial,
         last_battery = coalesce(new.battery, t.last_battery)
   where t.id = v_tool_id
     and (t.last_location_recorded_at is null
          or v_fix_at >= t.last_location_recorded_at);

  return new;
end;
$$;


ALTER FUNCTION "public"."tracker_locations_sync_current"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."trg_tool_group_members_recompute_global_search"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.recompute_tool_include_in_global_search(NEW.tool_id);
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public.recompute_tool_include_in_global_search(OLD.tool_id);
    RETURN OLD;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.tool_id IS DISTINCT FROM OLD.tool_id THEN
      PERFORM public.recompute_tool_include_in_global_search(OLD.tool_id);
      PERFORM public.recompute_tool_include_in_global_search(NEW.tool_id);
    ELSE
      PERFORM public.recompute_tool_include_in_global_search(NEW.tool_id);
    END IF;
    RETURN NEW;
  END IF;
  RETURN NULL;
END;
$$;


ALTER FUNCTION "public"."trg_tool_group_members_recompute_global_search"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."trg_tool_groups_recompute_global_search"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.default_include_in_global_search IS DISTINCT FROM OLD.default_include_in_global_search
       OR NEW.is_deleted IS DISTINCT FROM OLD.is_deleted THEN
      PERFORM public.recompute_group_members_global_search(NEW.id);
    END IF;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."trg_tool_groups_recompute_global_search"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_app_version_control_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."update_app_version_control_updated_at"() OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."export_schedule_settings" (
    "id" boolean DEFAULT true NOT NULL,
    "weekday" smallint DEFAULT 1 NOT NULL,
    "hour" smallint DEFAULT 8 NOT NULL,
    "minute" smallint DEFAULT 30 NOT NULL,
    "last_queued_date" "date",
    "updated_by" "uuid",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "export_schedule_settings_hour_check" CHECK ((("hour" >= 0) AND ("hour" <= 23))),
    CONSTRAINT "export_schedule_settings_minute_check" CHECK ((("minute" >= 0) AND ("minute" <= 59))),
    CONSTRAINT "export_schedule_settings_singleton" CHECK ("id"),
    CONSTRAINT "export_schedule_settings_weekday_check" CHECK ((("weekday" >= 0) AND ("weekday" <= 6)))
);


ALTER TABLE "public"."export_schedule_settings" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_export_schedule"("p_weekday" smallint, "p_hour" smallint, "p_minute" smallint) RETURNS "public"."export_schedule_settings"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_row public.export_schedule_settings;
begin
  if not public.is_superadmin(auth.uid()) then
    raise exception 'Only a superadmin can change the export schedule';
  end if;
  if p_weekday not between 0 and 6 then
    raise exception 'weekday must be between 0 (Sunday) and 6 (Saturday)';
  end if;
  if p_hour not between 0 and 23 then
    raise exception 'hour must be between 0 and 23';
  end if;
  if p_minute not between 0 and 59 then
    raise exception 'minute must be between 0 and 59';
  end if;

  update public.export_schedule_settings
     set weekday = p_weekday,
         hour = p_hour,
         minute = p_minute,
         updated_by = auth.uid(),
         updated_at = now()
   where id = true
  returning * into v_row;

  return v_row;
end;
$$;


ALTER FUNCTION "public"."update_export_schedule"("p_weekday" smallint, "p_hour" smallint, "p_minute" smallint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."upsert_company_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_settings_id uuid;
  v_result json;
BEGIN
  IF NOT is_admin(auth.uid()) OR get_user_company_id(auth.uid()) != p_company_id THEN
    RAISE EXCEPTION 'Access denied. Only company admins can update settings.';
  END IF;

  IF p_frequency NOT IN ('weekly','monthly') THEN
    RAISE EXCEPTION 'Frequency must be weekly or monthly';
  END IF;

  -- If no settings row exists yet, create one WITHOUT turning on the
  -- location/owner defaults (so this can't accidentally affect new tools).
  INSERT INTO company_settings (
    company_id, default_location, use_default_location, use_default_owner,
    auto_export_enabled, auto_export_recipients, auto_export_frequency
  )
  VALUES (
    p_company_id, '', false, false,
    p_enabled, COALESCE(p_recipients, '{}'::text[]), p_frequency
  )
  ON CONFLICT (company_id) DO UPDATE SET
    auto_export_enabled    = EXCLUDED.auto_export_enabled,
    auto_export_recipients = EXCLUDED.auto_export_recipients,
    auto_export_frequency  = EXCLUDED.auto_export_frequency,
    updated_at = now()
  RETURNING id INTO v_settings_id;

  SELECT json_build_object(
    'id', cs.id,
    'company_id', cs.company_id,
    'default_location', cs.default_location,
    'default_owner_id', cs.default_owner_id,
    'default_owner_name', u.name,
    'use_default_location', cs.use_default_location,
    'use_default_owner', cs.use_default_owner,
    'auto_export_enabled', cs.auto_export_enabled,
    'auto_export_frequency', cs.auto_export_frequency,
    'auto_export_recipients', cs.auto_export_recipients,
    'auto_export_last_sent_at', cs.auto_export_last_sent_at,
    'success', true,
    'message', 'Export settings updated successfully'
  ) INTO v_result
  FROM company_settings cs
  LEFT JOIN users u ON cs.default_owner_id = u.id
  WHERE cs.id = v_settings_id;

  RETURN v_result;
EXCEPTION
  WHEN OTHERS THEN
    RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;


ALTER FUNCTION "public"."upsert_company_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid") RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
    v_settings_id uuid;
    v_result json;
BEGIN
    -- Check if user is admin of this company
    IF NOT is_admin(auth.uid()) OR get_user_company_id(auth.uid()) != p_company_id THEN
        RAISE EXCEPTION 'Access denied. Only company admins can update settings.';
    END IF;

    -- Validate that the default owner belongs to the same company
    IF p_default_owner_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM users 
            WHERE id = p_default_owner_id AND company_id = p_company_id
        ) THEN
            RAISE EXCEPTION 'Default owner must belong to the same company';
        END IF;
    END IF;

    -- Upsert the settings
    INSERT INTO company_settings (company_id, default_location, default_owner_id)
    VALUES (p_company_id, p_default_location, p_default_owner_id)
    ON CONFLICT (company_id) 
    DO UPDATE SET 
        default_location = EXCLUDED.default_location,
        default_owner_id = EXCLUDED.default_owner_id,
        updated_at = now()
    RETURNING id INTO v_settings_id;

    -- Return the updated settings
    SELECT json_build_object(
        'id', cs.id,
        'company_id', cs.company_id,
        'default_location', cs.default_location,
        'default_owner_id', cs.default_owner_id,
        'default_owner_name', u.name,
        'created_at', cs.created_at,
        'updated_at', cs.updated_at,
        'success', true,
        'message', 'Settings updated successfully'
    ) INTO v_result
    FROM company_settings cs
    LEFT JOIN users u ON cs.default_owner_id = u.id
    WHERE cs.id = v_settings_id;

    RETURN v_result;
EXCEPTION
    WHEN OTHERS THEN
        RETURN json_build_object(
            'success', false,
            'error', SQLERRM
        );
END;
$$;


ALTER FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid", "p_use_default_location" boolean DEFAULT true, "p_use_default_owner" boolean DEFAULT true) RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
    v_settings_id uuid;
    v_result json;
BEGIN
    -- Check if user is admin of this company
    IF NOT is_admin(auth.uid()) OR get_user_company_id(auth.uid()) != p_company_id THEN
        RAISE EXCEPTION 'Access denied. Only company admins can update settings.';
    END IF;

    -- Validate that the default owner belongs to the same company (only if use_default_owner is true)
    IF p_use_default_owner AND p_default_owner_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM users 
            WHERE id = p_default_owner_id AND company_id = p_company_id
        ) THEN
            RAISE EXCEPTION 'Default owner must belong to the same company';
        END IF;
    END IF;

    -- Upsert the settings
    INSERT INTO company_settings (
        company_id, 
        default_location, 
        default_owner_id, 
        use_default_location, 
        use_default_owner
    )
    VALUES (
        p_company_id, 
        p_default_location, 
        p_default_owner_id, 
        p_use_default_location, 
        p_use_default_owner
    )
    ON CONFLICT (company_id) 
    DO UPDATE SET 
        default_location = EXCLUDED.default_location,
        default_owner_id = EXCLUDED.default_owner_id,
        use_default_location = EXCLUDED.use_default_location,
        use_default_owner = EXCLUDED.use_default_owner,
        updated_at = now()
    RETURNING id INTO v_settings_id;

    -- Return the updated settings
    SELECT json_build_object(
        'id', cs.id,
        'company_id', cs.company_id,
        'default_location', cs.default_location,
        'default_owner_id', cs.default_owner_id,
        'default_owner_name', u.name,
        'use_default_location', cs.use_default_location,
        'use_default_owner', cs.use_default_owner,
        'created_at', cs.created_at,
        'updated_at', cs.updated_at,
        'success', true,
        'message', 'Settings updated successfully'
    ) INTO v_result
    FROM company_settings cs
    LEFT JOIN users u ON cs.default_owner_id = u.id
    WHERE cs.id = v_settings_id;

    RETURN v_result;
EXCEPTION
    WHEN OTHERS THEN
        RETURN json_build_object(
            'success', false,
            'error', SQLERRM
        );
END;
$$;


ALTER FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid", "p_use_default_location" boolean, "p_use_default_owner" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."upsert_company_tools_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_settings_id uuid;
  v_result json;
BEGIN
  IF NOT is_admin(auth.uid()) OR get_user_company_id(auth.uid()) != p_company_id THEN
    RAISE EXCEPTION 'Access denied. Only company admins can update settings.';
  END IF;

  IF p_frequency NOT IN ('weekly','monthly') THEN
    RAISE EXCEPTION 'Frequency must be weekly or monthly';
  END IF;

  INSERT INTO company_settings (
    company_id, default_location, use_default_location, use_default_owner,
    company_export_enabled, company_export_recipients, company_export_frequency
  )
  VALUES (
    p_company_id, '', false, false,
    p_enabled, COALESCE(p_recipients, '{}'::text[]), p_frequency
  )
  ON CONFLICT (company_id) DO UPDATE SET
    company_export_enabled    = EXCLUDED.company_export_enabled,
    company_export_recipients = EXCLUDED.company_export_recipients,
    company_export_frequency  = EXCLUDED.company_export_frequency,
    updated_at = now()
  RETURNING id INTO v_settings_id;

  SELECT json_build_object(
    'id', cs.id,
    'company_id', cs.company_id,
    'default_location', cs.default_location,
    'default_owner_id', cs.default_owner_id,
    'default_owner_name', u.name,
    'use_default_location', cs.use_default_location,
    'use_default_owner', cs.use_default_owner,
    'auto_export_enabled', cs.auto_export_enabled,
    'auto_export_frequency', cs.auto_export_frequency,
    'auto_export_recipients', cs.auto_export_recipients,
    'auto_export_last_sent_at', cs.auto_export_last_sent_at,
    'company_export_enabled', cs.company_export_enabled,
    'company_export_frequency', cs.company_export_frequency,
    'company_export_recipients', cs.company_export_recipients,
    'company_export_last_sent_at', cs.company_export_last_sent_at,
    'success', true,
    'message', 'Company export settings updated successfully'
  ) INTO v_result
  FROM company_settings cs
  LEFT JOIN users u ON cs.default_owner_id = u.id
  WHERE cs.id = v_settings_id;

  RETURN v_result;
EXCEPTION
  WHEN OTHERS THEN
    RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;


ALTER FUNCTION "public"."upsert_company_tools_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."upsert_location_alias"("p_company_id" "uuid", "p_alias" "text", "p_normalized_location" "text") RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
    v_alias_id uuid;
    v_result json;
BEGIN
    -- Check if user is admin of this company
    IF NOT is_admin(auth.uid()) OR get_user_company_id(auth.uid()) != p_company_id THEN
        RAISE EXCEPTION 'Access denied. Only company admins can manage location aliases.';
    END IF;

    -- Validate inputs
    IF TRIM(p_alias) = '' OR TRIM(p_normalized_location) = '' THEN
        RAISE EXCEPTION 'Alias and normalized location cannot be empty';
    END IF;

    -- Insert or update the alias
    INSERT INTO location_aliases (company_id, alias, normalized_location, created_by)
    VALUES (p_company_id, TRIM(p_alias), TRIM(p_normalized_location), auth.uid())
    ON CONFLICT (company_id, LOWER(alias))
    DO UPDATE SET 
        normalized_location = EXCLUDED.normalized_location
    RETURNING id INTO v_alias_id;

    -- Return success result
    SELECT json_build_object(
        'success', true,
        'message', 'Location alias saved successfully',
        'id', v_alias_id
    ) INTO v_result;

    RETURN v_result;
EXCEPTION
    WHEN OTHERS THEN
        RETURN json_build_object(
            'success', false,
            'error', SQLERRM
        );
END;
$$;


ALTER FUNCTION "public"."upsert_location_alias"("p_company_id" "uuid", "p_alias" "text", "p_normalized_location" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."upsert_tool_search_alias"("p_tool_id" "uuid", "p_alias" "text", "p_source" "text" DEFAULT 'manual'::"text") RETURNS "json"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_company_id uuid;
  v_alias_id uuid;
  v_source text := coalesce(nullif(trim(p_source), ''), 'manual');
BEGIN
  IF NOT public.is_admin(auth.uid()) AND NOT public.is_superadmin(auth.uid()) THEN
    RAISE EXCEPTION 'Only admins can manage tool search aliases';
  END IF;

  SELECT company_id INTO v_company_id FROM tools WHERE id = p_tool_id;
  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'Tool not found';
  END IF;

  IF NOT public.is_superadmin(auth.uid())
     AND v_company_id IS DISTINCT FROM public.get_user_company_id(auth.uid()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF trim(coalesce(p_alias, '')) = '' THEN
    RAISE EXCEPTION 'Alias cannot be empty';
  END IF;

  IF v_source NOT IN ('ai', 'manual', 'system') THEN
    RAISE EXCEPTION 'Invalid alias source';
  END IF;

  INSERT INTO tool_search_aliases (tool_id, company_id, alias, source, created_by)
  VALUES (p_tool_id, v_company_id, trim(p_alias), v_source, auth.uid())
  ON CONFLICT (tool_id, (lower(alias)))
  DO UPDATE SET
    alias = EXCLUDED.alias,
    -- Never downgrade manual to ai on conflict
    source = CASE
      WHEN tool_search_aliases.source = 'manual' THEN tool_search_aliases.source
      ELSE EXCLUDED.source
    END
  RETURNING id INTO v_alias_id;

  RETURN json_build_object('success', true, 'id', v_alias_id);
END;
$$;


ALTER FUNCTION "public"."upsert_tool_search_alias"("p_tool_id" "uuid", "p_alias" "text", "p_source" "text") OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."app_version_control" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "platform" "text" NOT NULL,
    "minimum_version" "text" NOT NULL,
    "current_version" "text" NOT NULL,
    "force_update_enabled" boolean DEFAULT false,
    "update_message" "text",
    "store_url" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    CONSTRAINT "app_version_control_platform_check" CHECK (("platform" = ANY (ARRAY['ios'::"text", 'android'::"text"])))
);


ALTER TABLE "public"."app_version_control" OWNER TO "postgres";


COMMENT ON TABLE "public"."app_version_control" IS 'Controls minimum app version requirements for force updates';



CREATE TABLE IF NOT EXISTS "public"."checklist_report_updates" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "report_id" "uuid" NOT NULL,
    "company_id" "uuid" NOT NULL,
    "resolution_status" "text" NOT NULL,
    "notes" "text",
    "actor_id" "uuid",
    "actor_name" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "checklist_report_updates_resolution_status_check" CHECK (("resolution_status" = ANY (ARRAY['no_change'::"text", 'in_progress'::"text", 'resolved'::"text"]))),
    CONSTRAINT "ck_checklist_report_updates_company_active" CHECK ("public"."is_company_active"("company_id"))
);


ALTER TABLE "public"."checklist_report_updates" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."checklist_reports" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "transaction_id" "uuid" NOT NULL,
    "checklist_item_id" "uuid" NOT NULL,
    "status" "text" NOT NULL,
    "comments" "text",
    "created_at" timestamp with time zone DEFAULT CURRENT_TIMESTAMP,
    "deleted_user_name" "text",
    "company_id" "uuid" NOT NULL,
    "resolution_status" "text" DEFAULT 'no_change'::"text" NOT NULL,
    "resolution_notes" "text",
    "resolution_updated_at" timestamp with time zone,
    "resolution_updated_by" "uuid",
    "resolution_updated_by_name" "text",
    "resolved_at" timestamp with time zone,
    "resolved_by" "uuid",
    "resolved_by_name" "text",
    CONSTRAINT "checklist_reports_resolution_status_check" CHECK (("resolution_status" = ANY (ARRAY['no_change'::"text", 'in_progress'::"text", 'resolved'::"text"]))),
    CONSTRAINT "checklist_reports_status_check" CHECK (("status" = ANY (ARRAY['Damaged/Needs Repair'::"text", 'Needs Replacement/Resupply'::"text"]))),
    CONSTRAINT "ck_reports_company_active" CHECK ("public"."is_company_active"("company_id"))
);


ALTER TABLE "public"."checklist_reports" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."companies" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "is_active" boolean DEFAULT true NOT NULL,
    "created_by" "uuid",
    "suspended_at" timestamp with time zone,
    "notes" "text",
    "stripe_customer_id" "text",
    "stripe_subscription_id" "text",
    "stripe_price_id" "text",
    "stripe_status" "text",
    "current_period_end" timestamp with time zone,
    "enforcement_mode" "text" DEFAULT 'off'::"text" NOT NULL,
    "user_limit" integer,
    "tool_limit" integer,
    "tier_name" "text",
    "billing_cycle" "text",
    "plan_id" "text",
    "trial_expires_at" timestamp with time zone,
    "personal_tools_enabled" boolean DEFAULT true NOT NULL,
    "trackers_enabled" boolean DEFAULT true NOT NULL,
    "tool_costing_enabled" boolean DEFAULT true NOT NULL,
    CONSTRAINT "companies_billing_cycle_chk" CHECK (("billing_cycle" = ANY (ARRAY['monthly'::"text", 'annual'::"text"]))),
    CONSTRAINT "companies_enforcement_mode_chk" CHECK (("enforcement_mode" = ANY (ARRAY['off'::"text", 'observe'::"text", 'enforce'::"text"])))
);


ALTER TABLE "public"."companies" OWNER TO "postgres";


COMMENT ON COLUMN "public"."companies"."stripe_customer_id" IS 'Stripe customer ID for billing';



COMMENT ON COLUMN "public"."companies"."stripe_subscription_id" IS 'Stripe subscription ID';



COMMENT ON COLUMN "public"."companies"."stripe_price_id" IS 'Stripe price ID for current plan';



COMMENT ON COLUMN "public"."companies"."stripe_status" IS 'Subscription status: active, past_due, canceled, etc.';



COMMENT ON COLUMN "public"."companies"."current_period_end" IS 'When current billing period ends';



CREATE TABLE IF NOT EXISTS "public"."company_access_codes" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "company_id" "uuid",
    "code" "text" NOT NULL,
    "role" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "is_active" boolean DEFAULT true,
    CONSTRAINT "company_access_codes_role_check" CHECK (("role" = ANY (ARRAY['admin'::"text", 'tech'::"text"])))
);


ALTER TABLE "public"."company_access_codes" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."company_events" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "company_id" "uuid" NOT NULL,
    "event_type" "text" NOT NULL,
    "actor_id" "uuid",
    "actor_name" "text",
    "target_type" "text",
    "target_id" "uuid",
    "target_label" "text",
    "details" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "payload" "jsonb"
);


ALTER TABLE "public"."company_events" OWNER TO "postgres";


COMMENT ON COLUMN "public"."company_events"."payload" IS 'Optional structured detail for an event. tools_duplicated stores one object per copy.';



CREATE TABLE IF NOT EXISTS "public"."company_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "company_id" "uuid" NOT NULL,
    "default_location" "text" NOT NULL,
    "default_owner_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "use_default_location" boolean DEFAULT true,
    "use_default_owner" boolean DEFAULT true,
    "auto_export_enabled" boolean DEFAULT false NOT NULL,
    "auto_export_frequency" "text" DEFAULT 'weekly'::"text" NOT NULL,
    "auto_export_recipients" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    "auto_export_last_sent_at" timestamp with time zone,
    "company_export_enabled" boolean DEFAULT false NOT NULL,
    "company_export_frequency" "text" DEFAULT 'weekly'::"text" NOT NULL,
    "company_export_recipients" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    "company_export_last_sent_at" timestamp with time zone,
    CONSTRAINT "ck_settings_company_active" CHECK ("public"."is_company_active"("company_id")),
    CONSTRAINT "company_settings_auto_export_frequency_check" CHECK (("auto_export_frequency" = ANY (ARRAY['weekly'::"text", 'monthly'::"text"]))),
    CONSTRAINT "company_settings_company_export_frequency_check" CHECK (("company_export_frequency" = ANY (ARRAY['weekly'::"text", 'monthly'::"text"])))
);


ALTER TABLE "public"."company_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."group_activity_log" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "company_id" "uuid" NOT NULL,
    "group_id" "uuid",
    "group_name" "text",
    "action" "text" NOT NULL,
    "actor_user_id" "uuid",
    "actor_name" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "group_activity_log_action_check" CHECK (("action" = ANY (ARRAY['created'::"text", 'deleted'::"text"])))
);


ALTER TABLE "public"."group_activity_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."location_aliases" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "company_id" "uuid" NOT NULL,
    "alias" "text" NOT NULL,
    "normalized_location" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "created_by" "uuid",
    CONSTRAINT "ck_alias_company_active" CHECK ("public"."is_company_active"("company_id"))
);


ALTER TABLE "public"."location_aliases" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."personal_inventory_exports" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "exported_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "recipient" "text"
);


ALTER TABLE "public"."personal_inventory_exports" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."personal_tool_images" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "personal_tool_id" "uuid" NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "image_url" "text" NOT NULL,
    "thumb_url" "text",
    "is_primary" boolean DEFAULT false NOT NULL,
    "uploaded_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."personal_tool_images" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."personal_tool_transactions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "personal_tool_id" "uuid" NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "action" "text" NOT NULL,
    "to_name" "text",
    "to_user_id" "uuid",
    "location" "text",
    "notes" "text",
    "timestamp" timestamp with time zone DEFAULT "now"() NOT NULL,
    "to_email" "text",
    CONSTRAINT "personal_tool_tx_action_check" CHECK (("action" = ANY (ARRAY['created'::"text", 'lent'::"text", 'returned'::"text"])))
);


ALTER TABLE "public"."personal_tool_transactions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."personal_tools" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "number" "text",
    "number_numeric" integer GENERATED ALWAYS AS (COALESCE((("regexp_match"("number", '^\d+'::"text"))[1])::integer, 999999)) STORED,
    "name" "text" NOT NULL,
    "photo_url" "text",
    "holder_type" "text" DEFAULT 'self'::"text" NOT NULL,
    "lent_to_name" "text",
    "lent_to_user_id" "uuid",
    "lent_location" "text",
    "lent_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "is_deleted" boolean DEFAULT false NOT NULL,
    "lent_to_email" "text",
    CONSTRAINT "personal_tools_holder_type_check" CHECK (("holder_type" = ANY (ARRAY['self'::"text", 'lent'::"text"])))
);


ALTER TABLE "public"."personal_tools" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."scheduled_export_runs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "company_id" "uuid" NOT NULL,
    "export_type" "text" NOT NULL,
    "run_at" timestamp with time zone NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "result" "text",
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "processed_at" timestamp with time zone,
    CONSTRAINT "scheduled_export_runs_export_type_check" CHECK (("export_type" = ANY (ARRAY['personal'::"text", 'company'::"text"])))
);


ALTER TABLE "public"."scheduled_export_runs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tool_checklists" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "tool_id" "uuid" NOT NULL,
    "item_name" "text" NOT NULL,
    "required" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "timezone"('utc'::"text", "now"()) NOT NULL,
    "company_id" "uuid" NOT NULL,
    CONSTRAINT "ck_checklists_company_active" CHECK ("public"."is_company_active"("company_id"))
);


ALTER TABLE "public"."tool_checklists" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tool_group_members" (
    "group_id" "uuid" NOT NULL,
    "tool_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."tool_group_members" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tool_groups" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "company_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "description" "text",
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "is_deleted" boolean DEFAULT false NOT NULL,
    "default_owner_id" "uuid",
    "default_owner_mode" "text" DEFAULT 'company_default'::"text" NOT NULL,
    "default_include_in_global_search" boolean DEFAULT true NOT NULL,
    CONSTRAINT "ck_tool_groups_company_active" CHECK ("public"."is_company_active"("company_id")),
    CONSTRAINT "ck_tool_groups_default_owner_mode" CHECK (("default_owner_mode" = ANY (ARRAY['specific'::"text", 'company_default'::"text", 'unassigned'::"text"])))
);


ALTER TABLE "public"."tool_groups" OWNER TO "postgres";


COMMENT ON COLUMN "public"."tool_groups"."default_include_in_global_search" IS 'When true (default), tools that are members of this (active) group are eligible for global search. A tool in multiple groups is visible if ANY of those groups has this set true. Tools in no active groups default to visible.';



CREATE TABLE IF NOT EXISTS "public"."tool_images" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "tool_id" "uuid",
    "image_url" "text" NOT NULL,
    "uploaded_at" timestamp with time zone DEFAULT "now"(),
    "company_id" "uuid" NOT NULL,
    "is_primary" boolean DEFAULT false NOT NULL,
    "thumb_url" "text",
    CONSTRAINT "ck_img_company_active" CHECK ("public"."is_company_active"("company_id"))
);


ALTER TABLE "public"."tool_images" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tool_search_aliases" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "tool_id" "uuid" NOT NULL,
    "company_id" "uuid" NOT NULL,
    "alias" "text" NOT NULL,
    "source" "text" DEFAULT 'manual'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "created_by" "uuid",
    CONSTRAINT "ck_tool_search_aliases_company_active" CHECK ("public"."is_company_active"("company_id")),
    CONSTRAINT "tool_search_aliases_source_check" CHECK (("source" = ANY (ARRAY['ai'::"text", 'manual'::"text", 'system'::"text"])))
);


ALTER TABLE "public"."tool_search_aliases" OWNER TO "postgres";


COMMENT ON TABLE "public"."tool_search_aliases" IS 'Alternate search terms (AI/manual) for tools';



CREATE TABLE IF NOT EXISTS "public"."tool_transactions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "tool_id" "uuid",
    "from_user_id" "uuid",
    "to_user_id" "uuid",
    "location" "text" NOT NULL,
    "stored_at" "text" NOT NULL,
    "notes" "text",
    "timestamp" timestamp with time zone DEFAULT CURRENT_TIMESTAMP,
    "created_at" timestamp with time zone DEFAULT CURRENT_TIMESTAMP,
    "deleted_from_user_name" "text",
    "deleted_to_user_name" "text",
    "deleted_tool_number" "text",
    "deleted_tool_name" "text",
    "company_id" "uuid" NOT NULL,
    "batch_id" "uuid",
    "attribution" "text",
    "suppress_activity_feed" boolean DEFAULT false NOT NULL,
    CONSTRAINT "ck_tx_company_active" CHECK ("public"."is_company_active"("company_id"))
);


ALTER TABLE "public"."tool_transactions" OWNER TO "postgres";


COMMENT ON COLUMN "public"."tool_transactions"."attribution" IS 'System-generated, non-editable record of how a transaction happened (tech self-claim with responsibility acknowledgment, admin override, or tech-to-tech transfer). Kept separate from the user-editable notes field.';



COMMENT ON COLUMN "public"."tool_transactions"."suppress_activity_feed" IS 'When true, the row is real custody history for the tool but is omitted from the admin activity feed.';



CREATE TABLE IF NOT EXISTS "public"."tools" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "number" "text" NOT NULL,
    "name" "text" NOT NULL,
    "current_owner" "uuid",
    "description" "text",
    "photo_url" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "deleted_owner_name" "text",
    "is_deleted" boolean DEFAULT false,
    "company_id" "uuid" NOT NULL,
    "number_numeric" integer GENERATED ALWAYS AS (COALESCE((("regexp_match"("number", '^\d+'::"text"))[1])::integer, 999999)) STORED,
    "estimated_cost" integer,
    "tracker_required" boolean DEFAULT false NOT NULL,
    "last_latitude" double precision,
    "last_longitude" double precision,
    "last_location_recorded_at" timestamp with time zone,
    "last_location_updated_at" timestamp with time zone,
    "last_location_serial" "text",
    "last_battery" double precision,
    "search_norm" "text",
    "include_in_global_search" boolean DEFAULT true NOT NULL,
    CONSTRAINT "ck_tools_company_active" CHECK ("public"."is_company_active"("company_id"))
);


ALTER TABLE "public"."tools" OWNER TO "postgres";


COMMENT ON COLUMN "public"."tools"."search_norm" IS 'Normalized name+description for punctuation/spacing-tolerant search';



COMMENT ON COLUMN "public"."tools"."include_in_global_search" IS 'When false, tool is hidden from global All Tools / Transfer search scopes';



CREATE TABLE IF NOT EXISTS "public"."tracker_company_assignments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "serial" "text" NOT NULL,
    "company_id" "uuid" NOT NULL,
    "assigned_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "assigned_by" "uuid",
    "released_at" timestamp with time zone,
    "released_by" "uuid",
    "notes" "text",
    "company_number" integer
);


ALTER TABLE "public"."tracker_company_assignments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tracker_locations" (
    "id" bigint NOT NULL,
    "serial" "text",
    "latitude" double precision,
    "longitude" double precision,
    "altitude" double precision,
    "speed" double precision,
    "heading" double precision,
    "accuracy" double precision,
    "battery" double precision,
    "fix_type" "text",
    "recorded_at" timestamp with time zone,
    "received_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "raw" "jsonb" NOT NULL
);


ALTER TABLE "public"."tracker_locations" OWNER TO "postgres";


ALTER TABLE "public"."tracker_locations" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."tracker_locations_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."tracker_tool_assignments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "serial" "text" NOT NULL,
    "tool_id" "uuid" NOT NULL,
    "company_id" "uuid" NOT NULL,
    "mount_type" "text" DEFAULT 'temporary'::"text" NOT NULL,
    "attached_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "attached_by" "uuid",
    "detached_at" timestamp with time zone,
    "detached_by" "uuid",
    "notes" "text",
    CONSTRAINT "tracker_tool_mount_type_chk" CHECK (("mount_type" = ANY (ARRAY['temporary'::"text", 'permanent'::"text"])))
);


ALTER TABLE "public"."tracker_tool_assignments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."trackers" (
    "serial" "text" NOT NULL,
    "label" "text",
    "is_synthetic" boolean DEFAULT false NOT NULL,
    "notes" "text",
    "first_seen_at" timestamp with time zone,
    "last_seen_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."trackers" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."transaction_batches" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "company_id" "uuid" NOT NULL,
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "notes" "text",
    "location" "text",
    "stored_at" "text",
    "from_user_id" "uuid",
    "to_user_id" "uuid",
    CONSTRAINT "ck_batches_company_active" CHECK ("public"."is_company_active"("company_id"))
);


ALTER TABLE "public"."transaction_batches" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."users" (
    "id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "email" "text" NOT NULL,
    "role" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "company_id" "uuid",
    CONSTRAINT "users_role_check" CHECK (("role" = ANY (ARRAY['admin'::"text", 'tech'::"text", 'superadmin'::"text"])))
);


ALTER TABLE "public"."users" OWNER TO "postgres";


ALTER TABLE ONLY "public"."app_version_control"
    ADD CONSTRAINT "app_version_control_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."app_version_control"
    ADD CONSTRAINT "app_version_control_platform_key" UNIQUE ("platform");



ALTER TABLE ONLY "public"."checklist_report_updates"
    ADD CONSTRAINT "checklist_report_updates_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."checklist_reports"
    ADD CONSTRAINT "checklist_reports_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."companies"
    ADD CONSTRAINT "companies_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."companies"
    ADD CONSTRAINT "companies_stripe_customer_id_key" UNIQUE ("stripe_customer_id");



ALTER TABLE ONLY "public"."companies"
    ADD CONSTRAINT "companies_stripe_subscription_id_key" UNIQUE ("stripe_subscription_id");



ALTER TABLE ONLY "public"."company_access_codes"
    ADD CONSTRAINT "company_access_codes_code_key" UNIQUE ("code");



ALTER TABLE ONLY "public"."company_access_codes"
    ADD CONSTRAINT "company_access_codes_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."company_events"
    ADD CONSTRAINT "company_events_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."company_settings"
    ADD CONSTRAINT "company_settings_company_id_key" UNIQUE ("company_id");



ALTER TABLE ONLY "public"."company_settings"
    ADD CONSTRAINT "company_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."export_schedule_settings"
    ADD CONSTRAINT "export_schedule_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."group_activity_log"
    ADD CONSTRAINT "group_activity_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."location_aliases"
    ADD CONSTRAINT "location_aliases_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."personal_inventory_exports"
    ADD CONSTRAINT "personal_inventory_exports_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."personal_tool_images"
    ADD CONSTRAINT "personal_tool_images_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."personal_tool_transactions"
    ADD CONSTRAINT "personal_tool_transactions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."personal_tools"
    ADD CONSTRAINT "personal_tools_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."scheduled_export_runs"
    ADD CONSTRAINT "scheduled_export_runs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tool_checklists"
    ADD CONSTRAINT "tool_checklists_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tool_group_members"
    ADD CONSTRAINT "tool_group_members_pkey" PRIMARY KEY ("group_id", "tool_id");



ALTER TABLE ONLY "public"."tool_groups"
    ADD CONSTRAINT "tool_groups_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tool_images"
    ADD CONSTRAINT "tool_images_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tool_search_aliases"
    ADD CONSTRAINT "tool_search_aliases_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tool_transactions"
    ADD CONSTRAINT "tool_transactions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tools"
    ADD CONSTRAINT "tools_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tracker_company_assignments"
    ADD CONSTRAINT "tracker_company_assignments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tracker_locations"
    ADD CONSTRAINT "tracker_locations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tracker_tool_assignments"
    ADD CONSTRAINT "tracker_tool_assignments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."trackers"
    ADD CONSTRAINT "trackers_pkey" PRIMARY KEY ("serial");



ALTER TABLE ONLY "public"."transaction_batches"
    ADD CONSTRAINT "transaction_batches_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_email_key" UNIQUE ("email");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_pkey" PRIMARY KEY ("id");



CREATE INDEX "company_events_company_created_idx" ON "public"."company_events" USING "btree" ("company_id", "created_at" DESC);



CREATE INDEX "idx_checklist_report_updates_company_created" ON "public"."checklist_report_updates" USING "btree" ("company_id", "created_at" DESC);



CREATE INDEX "idx_checklist_report_updates_report_created" ON "public"."checklist_report_updates" USING "btree" ("report_id", "created_at" DESC);



CREATE INDEX "idx_checklist_reports_checklist_item_id" ON "public"."checklist_reports" USING "btree" ("checklist_item_id");



CREATE INDEX "idx_checklist_reports_company_resolution" ON "public"."checklist_reports" USING "btree" ("company_id", "resolution_status", "created_at" DESC);



CREATE INDEX "idx_checklist_reports_transaction_id" ON "public"."checklist_reports" USING "btree" ("transaction_id");



CREATE INDEX "idx_checklist_reports_transaction_open" ON "public"."checklist_reports" USING "btree" ("transaction_id") WHERE ("resolution_status" IS DISTINCT FROM 'resolved'::"text");



CREATE INDEX "idx_companies_is_active" ON "public"."companies" USING "btree" ("is_active");



CREATE INDEX "idx_company_events_search_blob_trgm" ON "public"."company_events" USING "gin" ("lower"(((((((COALESCE("actor_name", ''::"text") || ' '::"text") || COALESCE("target_label", ''::"text")) || ' '::"text") || COALESCE("details", ''::"text")) || ' '::"text") || COALESCE(
CASE "event_type"
    WHEN 'tool_created'::"text" THEN 'tool created'::"text"
    WHEN 'tool_deleted'::"text" THEN 'tool deleted'::"text"
    WHEN 'user_added'::"text" THEN 'user added'::"text"
    WHEN 'user_joined'::"text" THEN 'user joined'::"text"
    WHEN 'user_removed'::"text" THEN 'user removed'::"text"
    WHEN 'user_left'::"text" THEN 'user left'::"text"
    WHEN 'tracker_attached'::"text" THEN 'tracker attached'::"text"
    WHEN 'tracker_detached'::"text" THEN 'tracker removed'::"text"
    ELSE "replace"("event_type", '_'::"text", ' '::"text")
END, ''::"text"))) "public"."gin_trgm_ops");



CREATE INDEX "idx_location_aliases_company_id" ON "public"."location_aliases" USING "btree" ("company_id");



CREATE UNIQUE INDEX "idx_location_aliases_unique_alias" ON "public"."location_aliases" USING "btree" ("company_id", "lower"("alias"));



CREATE INDEX "idx_personal_exports_owner" ON "public"."personal_inventory_exports" USING "btree" ("owner_id", "exported_at" DESC);



CREATE INDEX "idx_personal_tool_images_owner" ON "public"."personal_tool_images" USING "btree" ("owner_id");



CREATE INDEX "idx_personal_tool_images_tool" ON "public"."personal_tool_images" USING "btree" ("personal_tool_id");



CREATE INDEX "idx_personal_tool_tx_owner" ON "public"."personal_tool_transactions" USING "btree" ("owner_id");



CREATE INDEX "idx_personal_tool_tx_tool" ON "public"."personal_tool_transactions" USING "btree" ("personal_tool_id", "timestamp" DESC);



CREATE INDEX "idx_personal_tools_lent_trgm" ON "public"."personal_tools" USING "gin" ("lower"(COALESCE("lent_to_name", ''::"text")) "public"."gin_trgm_ops");



CREATE INDEX "idx_personal_tools_name_trgm" ON "public"."personal_tools" USING "gin" ("lower"("name") "public"."gin_trgm_ops");



CREATE INDEX "idx_personal_tools_owner" ON "public"."personal_tools" USING "btree" ("owner_id");



CREATE INDEX "idx_personal_tools_owner_num" ON "public"."personal_tools" USING "btree" ("owner_id", "number_numeric");



CREATE INDEX "idx_tool_checklists_tool_id" ON "public"."tool_checklists" USING "btree" ("tool_id");



CREATE INDEX "idx_tool_group_members_tool_id" ON "public"."tool_group_members" USING "btree" ("tool_id");



CREATE UNIQUE INDEX "idx_tool_groups_company_name" ON "public"."tool_groups" USING "btree" ("company_id", "lower"("name"));



CREATE INDEX "idx_tool_search_aliases_alias_trgm" ON "public"."tool_search_aliases" USING "gin" ("lower"("alias") "public"."gin_trgm_ops");



CREATE INDEX "idx_tool_search_aliases_company" ON "public"."tool_search_aliases" USING "btree" ("company_id");



CREATE INDEX "idx_tool_search_aliases_tool" ON "public"."tool_search_aliases" USING "btree" ("tool_id");



CREATE UNIQUE INDEX "idx_tool_search_aliases_unique" ON "public"."tool_search_aliases" USING "btree" ("tool_id", "lower"("alias"));



CREATE INDEX "idx_tool_transactions_batch_id" ON "public"."tool_transactions" USING "btree" ("batch_id");



CREATE INDEX "idx_tool_transactions_company_timestamp" ON "public"."tool_transactions" USING "btree" ("company_id", "timestamp" DESC);



CREATE INDEX "idx_tool_transactions_feed_timestamp" ON "public"."tool_transactions" USING "btree" ("timestamp" DESC, "id" DESC) WHERE ("suppress_activity_feed" = false);



CREATE INDEX "idx_tool_transactions_from_user_id" ON "public"."tool_transactions" USING "btree" ("from_user_id");



CREATE INDEX "idx_tool_transactions_timestamp" ON "public"."tool_transactions" USING "btree" ("timestamp");



CREATE INDEX "idx_tool_transactions_to_user_id" ON "public"."tool_transactions" USING "btree" ("to_user_id");



CREATE INDEX "idx_tool_transactions_tool_id" ON "public"."tool_transactions" USING "btree" ("tool_id");



CREATE INDEX "idx_tool_tx_location_trgm" ON "public"."tool_transactions" USING "gin" ("lower"("location") "public"."gin_trgm_ops");



CREATE INDEX "idx_tool_tx_search_blob_trgm" ON "public"."tool_transactions" USING "gin" ("lower"(((((((((((((((COALESCE("location", ''::"text") || ' '::"text") || COALESCE("stored_at", ''::"text")) || ' '::"text") || COALESCE("notes", ''::"text")) || ' '::"text") || COALESCE("attribution", ''::"text")) || ' '::"text") || COALESCE("deleted_from_user_name", ''::"text")) || ' '::"text") || COALESCE("deleted_to_user_name", ''::"text")) || ' '::"text") || COALESCE("deleted_tool_number", ''::"text")) || ' '::"text") || COALESCE("deleted_tool_name", ''::"text"))) "public"."gin_trgm_ops");



CREATE INDEX "idx_tool_tx_tool_time" ON "public"."tool_transactions" USING "btree" ("tool_id", "timestamp" DESC);



CREATE INDEX "idx_tools_company_global_search" ON "public"."tools" USING "btree" ("company_id") WHERE (("is_deleted" IS NOT TRUE) AND ("include_in_global_search" = true));



CREATE INDEX "idx_tools_company_id" ON "public"."tools" USING "btree" ("company_id");



CREATE INDEX "idx_tools_description_trgm" ON "public"."tools" USING "gin" ("lower"("description") "public"."gin_trgm_ops");



CREATE INDEX "idx_tools_name_trgm" ON "public"."tools" USING "gin" ("lower"("name") "public"."gin_trgm_ops");



CREATE INDEX "idx_tools_number_numeric" ON "public"."tools" USING "btree" ("public"."extract_tool_number"("number"));



CREATE INDEX "idx_tools_number_trgm" ON "public"."tools" USING "gin" ("lower"("number") "public"."gin_trgm_ops");



CREATE INDEX "idx_tools_search_norm_trgm" ON "public"."tools" USING "gin" ("search_norm" "public"."gin_trgm_ops");



CREATE INDEX "idx_transaction_batches_company_id" ON "public"."transaction_batches" USING "btree" ("company_id");



CREATE INDEX "idx_transaction_batches_created_at" ON "public"."transaction_batches" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_users_company_id" ON "public"."users" USING "btree" ("company_id");



CREATE INDEX "idx_users_name_trgm" ON "public"."users" USING "gin" ("lower"("name") "public"."gin_trgm_ops");



CREATE INDEX "scheduled_export_runs_due_idx" ON "public"."scheduled_export_runs" USING "btree" ("status", "run_at");



CREATE UNIQUE INDEX "tool_images_one_primary_per_tool" ON "public"."tool_images" USING "btree" ("tool_id") WHERE ("is_primary" = true);



CREATE UNIQUE INDEX "tools_company_id_number_active_idx" ON "public"."tools" USING "btree" ("company_id", "number") WHERE ("is_deleted" IS NOT TRUE);



CREATE INDEX "tracker_company_company_idx" ON "public"."tracker_company_assignments" USING "btree" ("company_id");



CREATE UNIQUE INDEX "tracker_company_number_active_idx" ON "public"."tracker_company_assignments" USING "btree" ("company_id", "company_number") WHERE (("released_at" IS NULL) AND ("company_number" IS NOT NULL));



CREATE UNIQUE INDEX "tracker_company_one_active_idx" ON "public"."tracker_company_assignments" USING "btree" ("serial") WHERE ("released_at" IS NULL);



CREATE INDEX "tracker_company_serial_idx" ON "public"."tracker_company_assignments" USING "btree" ("serial");



CREATE INDEX "tracker_locations_received_at_idx" ON "public"."tracker_locations" USING "btree" ("received_at" DESC);



CREATE INDEX "tracker_locations_serial_idx" ON "public"."tracker_locations" USING "btree" ("serial");



CREATE INDEX "tracker_tool_company_idx" ON "public"."tracker_tool_assignments" USING "btree" ("company_id");



CREATE UNIQUE INDEX "tracker_tool_one_active_per_serial_idx" ON "public"."tracker_tool_assignments" USING "btree" ("serial") WHERE ("detached_at" IS NULL);



CREATE UNIQUE INDEX "tracker_tool_one_active_per_tool_idx" ON "public"."tracker_tool_assignments" USING "btree" ("tool_id") WHERE ("detached_at" IS NULL);



CREATE INDEX "tracker_tool_serial_idx" ON "public"."tracker_tool_assignments" USING "btree" ("serial");



CREATE UNIQUE INDEX "uq_personal_tool_primary_image" ON "public"."personal_tool_images" USING "btree" ("personal_tool_id") WHERE "is_primary";



CREATE OR REPLACE TRIGGER "before_user_delete" BEFORE DELETE ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."store_deleted_user_name"();



CREATE OR REPLACE TRIGGER "on_user_created" AFTER INSERT ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."handle_new_user"();



CREATE OR REPLACE TRIGGER "on_user_updated" AFTER UPDATE ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."handle_new_user"();



CREATE OR REPLACE TRIGGER "trg_alias_active" BEFORE INSERT OR UPDATE ON "public"."location_aliases" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_assign_personal_tool_number" BEFORE INSERT ON "public"."personal_tools" FOR EACH ROW EXECUTE FUNCTION "public"."assign_personal_tool_number"();



CREATE OR REPLACE TRIGGER "trg_batches_active" BEFORE INSERT OR UPDATE ON "public"."transaction_batches" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_checklist_report_updates_active" BEFORE INSERT OR UPDATE ON "public"."checklist_report_updates" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_checklists_active" BEFORE INSERT OR UPDATE ON "public"."tool_checklists" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_codes_active" BEFORE INSERT OR UPDATE ON "public"."company_access_codes" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_enforce_tool_limit" BEFORE INSERT ON "public"."tools" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_tool_limit"();



CREATE OR REPLACE TRIGGER "trg_enforce_user_limit" BEFORE INSERT ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_user_limit"();



CREATE OR REPLACE TRIGGER "trg_images_active" BEFORE INSERT OR UPDATE ON "public"."tool_images" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_recompute_company_active_on_tool_delete" AFTER DELETE ON "public"."tools" FOR EACH ROW EXECUTE FUNCTION "public"."recompute_company_active_on_delete"();



CREATE OR REPLACE TRIGGER "trg_recompute_company_active_on_user_delete" AFTER DELETE ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."recompute_company_active_on_delete"();



CREATE OR REPLACE TRIGGER "trg_reports_active" BEFORE INSERT OR UPDATE ON "public"."checklist_reports" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_settings_active" BEFORE INSERT OR UPDATE ON "public"."company_settings" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_single_primary" BEFORE INSERT OR UPDATE ON "public"."tool_images" FOR EACH ROW EXECUTE FUNCTION "public"."ensure_single_primary"();



CREATE OR REPLACE TRIGGER "trg_tool_group_members_recompute_global_search" AFTER INSERT OR DELETE OR UPDATE ON "public"."tool_group_members" FOR EACH ROW EXECUTE FUNCTION "public"."trg_tool_group_members_recompute_global_search"();



CREATE OR REPLACE TRIGGER "trg_tool_groups_active" BEFORE INSERT OR UPDATE ON "public"."tool_groups" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_tool_groups_log_create" AFTER INSERT ON "public"."tool_groups" FOR EACH ROW EXECUTE FUNCTION "public"."log_group_activity"();



CREATE OR REPLACE TRIGGER "trg_tool_groups_log_delete" AFTER DELETE ON "public"."tool_groups" FOR EACH ROW EXECUTE FUNCTION "public"."log_group_activity"();



CREATE OR REPLACE TRIGGER "trg_tool_groups_recompute_global_search" AFTER UPDATE OF "default_include_in_global_search", "is_deleted" ON "public"."tool_groups" FOR EACH ROW EXECUTE FUNCTION "public"."trg_tool_groups_recompute_global_search"();



CREATE OR REPLACE TRIGGER "trg_tool_search_aliases_active" BEFORE INSERT OR UPDATE ON "public"."tool_search_aliases" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_tools_active" BEFORE INSERT OR UPDATE ON "public"."tools" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "trg_tools_set_search_norm" BEFORE INSERT OR UPDATE OF "name", "description" ON "public"."tools" FOR EACH ROW EXECUTE FUNCTION "public"."tools_set_search_norm"();



CREATE OR REPLACE TRIGGER "trg_tracker_locations_sync_current" AFTER INSERT ON "public"."tracker_locations" FOR EACH ROW EXECUTE FUNCTION "public"."tracker_locations_sync_current"();



CREATE OR REPLACE TRIGGER "trg_tx_active" BEFORE INSERT OR UPDATE ON "public"."tool_transactions" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_company_active"();



CREATE OR REPLACE TRIGGER "update_app_version_control_timestamp" BEFORE UPDATE ON "public"."app_version_control" FOR EACH ROW EXECUTE FUNCTION "public"."update_app_version_control_updated_at"();



ALTER TABLE ONLY "public"."checklist_report_updates"
    ADD CONSTRAINT "checklist_report_updates_actor_id_fkey" FOREIGN KEY ("actor_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."checklist_report_updates"
    ADD CONSTRAINT "checklist_report_updates_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."checklist_report_updates"
    ADD CONSTRAINT "checklist_report_updates_report_id_fkey" FOREIGN KEY ("report_id") REFERENCES "public"."checklist_reports"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."checklist_reports"
    ADD CONSTRAINT "checklist_reports_checklist_item_id_fkey" FOREIGN KEY ("checklist_item_id") REFERENCES "public"."tool_checklists"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."checklist_reports"
    ADD CONSTRAINT "checklist_reports_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."checklist_reports"
    ADD CONSTRAINT "checklist_reports_resolution_updated_by_fkey" FOREIGN KEY ("resolution_updated_by") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."checklist_reports"
    ADD CONSTRAINT "checklist_reports_resolved_by_fkey" FOREIGN KEY ("resolved_by") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."checklist_reports"
    ADD CONSTRAINT "checklist_reports_transaction_id_fkey" FOREIGN KEY ("transaction_id") REFERENCES "public"."tool_transactions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."companies"
    ADD CONSTRAINT "companies_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."company_access_codes"
    ADD CONSTRAINT "company_access_codes_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."company_events"
    ADD CONSTRAINT "company_events_actor_id_fkey" FOREIGN KEY ("actor_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."company_events"
    ADD CONSTRAINT "company_events_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."company_settings"
    ADD CONSTRAINT "company_settings_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."company_settings"
    ADD CONSTRAINT "company_settings_default_owner_id_fkey" FOREIGN KEY ("default_owner_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."group_activity_log"
    ADD CONSTRAINT "group_activity_log_actor_user_id_fkey" FOREIGN KEY ("actor_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."group_activity_log"
    ADD CONSTRAINT "group_activity_log_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."location_aliases"
    ADD CONSTRAINT "location_aliases_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."location_aliases"
    ADD CONSTRAINT "location_aliases_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."personal_inventory_exports"
    ADD CONSTRAINT "personal_inventory_exports_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."personal_tool_images"
    ADD CONSTRAINT "personal_tool_images_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."personal_tool_images"
    ADD CONSTRAINT "personal_tool_images_personal_tool_id_fkey" FOREIGN KEY ("personal_tool_id") REFERENCES "public"."personal_tools"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."personal_tool_transactions"
    ADD CONSTRAINT "personal_tool_transactions_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."personal_tool_transactions"
    ADD CONSTRAINT "personal_tool_transactions_personal_tool_id_fkey" FOREIGN KEY ("personal_tool_id") REFERENCES "public"."personal_tools"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."personal_tool_transactions"
    ADD CONSTRAINT "personal_tool_transactions_to_user_id_fkey" FOREIGN KEY ("to_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."personal_tools"
    ADD CONSTRAINT "personal_tools_lent_to_user_id_fkey" FOREIGN KEY ("lent_to_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."personal_tools"
    ADD CONSTRAINT "personal_tools_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."scheduled_export_runs"
    ADD CONSTRAINT "scheduled_export_runs_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."scheduled_export_runs"
    ADD CONSTRAINT "scheduled_export_runs_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."tool_checklists"
    ADD CONSTRAINT "tool_checklists_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_checklists"
    ADD CONSTRAINT "tool_checklists_tool_id_fkey" FOREIGN KEY ("tool_id") REFERENCES "public"."tools"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_group_members"
    ADD CONSTRAINT "tool_group_members_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."tool_groups"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_group_members"
    ADD CONSTRAINT "tool_group_members_tool_id_fkey" FOREIGN KEY ("tool_id") REFERENCES "public"."tools"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_groups"
    ADD CONSTRAINT "tool_groups_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_groups"
    ADD CONSTRAINT "tool_groups_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."tool_groups"
    ADD CONSTRAINT "tool_groups_default_owner_id_fkey" FOREIGN KEY ("default_owner_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."tool_images"
    ADD CONSTRAINT "tool_images_tool_id_fkey" FOREIGN KEY ("tool_id") REFERENCES "public"."tools"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_search_aliases"
    ADD CONSTRAINT "tool_search_aliases_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_search_aliases"
    ADD CONSTRAINT "tool_search_aliases_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."tool_search_aliases"
    ADD CONSTRAINT "tool_search_aliases_tool_id_fkey" FOREIGN KEY ("tool_id") REFERENCES "public"."tools"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_transactions"
    ADD CONSTRAINT "tool_transactions_batch_id_fkey" FOREIGN KEY ("batch_id") REFERENCES "public"."transaction_batches"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."tool_transactions"
    ADD CONSTRAINT "tool_transactions_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tool_transactions"
    ADD CONSTRAINT "tool_transactions_from_user_id_fkey" FOREIGN KEY ("from_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."tool_transactions"
    ADD CONSTRAINT "tool_transactions_to_user_id_fkey" FOREIGN KEY ("to_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."tool_transactions"
    ADD CONSTRAINT "tool_transactions_tool_id_fkey" FOREIGN KEY ("tool_id") REFERENCES "public"."tools"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."tools"
    ADD CONSTRAINT "tools_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tools"
    ADD CONSTRAINT "tools_current_owner_fkey" FOREIGN KEY ("current_owner") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."tracker_company_assignments"
    ADD CONSTRAINT "tracker_company_assignments_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tracker_company_assignments"
    ADD CONSTRAINT "tracker_company_assignments_serial_fkey" FOREIGN KEY ("serial") REFERENCES "public"."trackers"("serial") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tracker_tool_assignments"
    ADD CONSTRAINT "tracker_tool_assignments_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tracker_tool_assignments"
    ADD CONSTRAINT "tracker_tool_assignments_serial_fkey" FOREIGN KEY ("serial") REFERENCES "public"."trackers"("serial") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tracker_tool_assignments"
    ADD CONSTRAINT "tracker_tool_assignments_tool_id_fkey" FOREIGN KEY ("tool_id") REFERENCES "public"."tools"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."transaction_batches"
    ADD CONSTRAINT "transaction_batches_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."transaction_batches"
    ADD CONSTRAINT "transaction_batches_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."transaction_batches"
    ADD CONSTRAINT "transaction_batches_from_user_id_fkey" FOREIGN KEY ("from_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."transaction_batches"
    ADD CONSTRAINT "transaction_batches_to_user_id_fkey" FOREIGN KEY ("to_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_company_id_fkey" FOREIGN KEY ("company_id") REFERENCES "public"."companies"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



CREATE POLICY "Admins can delete checklist reports even if suspended" ON "public"."checklist_reports" FOR DELETE TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"()))));



CREATE POLICY "Admins can delete tool checklists even if suspended" ON "public"."tool_checklists" FOR DELETE TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"()))));



CREATE POLICY "Admins can delete tools even if suspended" ON "public"."tools" FOR DELETE TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"()))));



CREATE POLICY "Admins can delete transaction batches in their company" ON "public"."transaction_batches" FOR DELETE TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"()))));



CREATE POLICY "Admins can delete users even if suspended" ON "public"."users" FOR DELETE TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"()))));



CREATE POLICY "Admins can manage access codes in their company" ON "public"."company_access_codes" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage checklist report updates in their company" ON "public"."checklist_report_updates" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage checklist reports in their company" ON "public"."checklist_reports" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage checklists in their company" ON "public"."tool_checklists" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage company settings" ON "public"."company_settings" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage images in their company" ON "public"."tool_images" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage location aliases" ON "public"."location_aliases" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage their company's access codes" ON "public"."company_access_codes" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage their own company" ON "public"."companies" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("id")));



CREATE POLICY "Admins can manage tool group members in their company" ON "public"."tool_group_members" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."tool_groups" "g"
  WHERE (("g"."id" = "tool_group_members"."group_id") AND ("g"."company_id" = "public"."get_user_company_id"("auth"."uid"()))))))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."tool_groups" "g"
  WHERE (("g"."id" = "tool_group_members"."group_id") AND ("g"."company_id" = "public"."get_user_company_id"("auth"."uid"())))))));



CREATE POLICY "Admins can manage tool groups in their company" ON "public"."tool_groups" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage tool search aliases" ON "public"."tool_search_aliases" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage tools in their company" ON "public"."tools" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage transactions in their company" ON "public"."tool_transactions" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can manage users in their company" ON "public"."users" TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Admins can update transaction batches in their company" ON "public"."transaction_batches" FOR UPDATE TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"())))) WITH CHECK (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"()))));



CREATE POLICY "Admins can view group activity in their company" ON "public"."group_activity_log" FOR SELECT TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND ("company_id" = "public"."get_user_company_id"("auth"."uid"()))));



CREATE POLICY "Admins view company personal images" ON "public"."personal_tool_images" FOR SELECT TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."users" "u"
  WHERE (("u"."id" = "personal_tool_images"."owner_id") AND ("u"."company_id" = "public"."get_user_company_id"("auth"."uid"())))))));



CREATE POLICY "Admins view company personal tools" ON "public"."personal_tools" FOR SELECT TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."users" "u"
  WHERE (("u"."id" = "personal_tools"."owner_id") AND ("u"."company_id" = "public"."get_user_company_id"("auth"."uid"())))))));



CREATE POLICY "Admins view company personal tx" ON "public"."personal_tool_transactions" FOR SELECT TO "authenticated" USING (("public"."is_admin"("auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."users" "u"
  WHERE (("u"."id" = "personal_tool_transactions"."owner_id") AND ("u"."company_id" = "public"."get_user_company_id"("auth"."uid"())))))));



CREATE POLICY "Allow authenticated users to update version control" ON "public"."app_version_control" TO "authenticated" USING (true) WITH CHECK (true);



CREATE POLICY "Allow public read access to version control" ON "public"."app_version_control" FOR SELECT USING (true);



CREATE POLICY "Company users manage their tool assignments" ON "public"."tracker_tool_assignments" TO "authenticated" USING ((("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id"))) WITH CHECK ((("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND "public"."is_company_active"("company_id")));



CREATE POLICY "Company users view their tool assignments" ON "public"."tracker_tool_assignments" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Company users view their tracker company assignments" ON "public"."tracker_company_assignments" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Owners can delete their personal tool images" ON "public"."personal_tool_images" FOR DELETE TO "authenticated" USING (("owner_id" = "auth"."uid"()));



CREATE POLICY "Owners can delete their personal tool transactions" ON "public"."personal_tool_transactions" FOR DELETE TO "authenticated" USING (("owner_id" = "auth"."uid"()));



CREATE POLICY "Owners can delete their personal tools" ON "public"."personal_tools" FOR DELETE TO "authenticated" USING (("owner_id" = "auth"."uid"()));



CREATE POLICY "Owners manage personal exports" ON "public"."personal_inventory_exports" TO "authenticated" USING (("owner_id" = "auth"."uid"())) WITH CHECK (("owner_id" = "auth"."uid"()));



CREATE POLICY "Owners manage personal tool images" ON "public"."personal_tool_images" TO "authenticated" USING (("owner_id" = "auth"."uid"())) WITH CHECK (("owner_id" = "auth"."uid"()));



CREATE POLICY "Owners manage personal tool tx" ON "public"."personal_tool_transactions" TO "authenticated" USING (("owner_id" = "auth"."uid"())) WITH CHECK (("owner_id" = "auth"."uid"()));



CREATE POLICY "Owners manage personal tools" ON "public"."personal_tools" TO "authenticated" USING (("owner_id" = "auth"."uid"())) WITH CHECK (("owner_id" = "auth"."uid"()));



CREATE POLICY "Service role can do everything on access codes" ON "public"."company_access_codes" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on checklists" ON "public"."tool_checklists" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on companies" ON "public"."companies" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on company_settings" ON "public"."company_settings" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on export_schedule_settings" ON "public"."export_schedule_settings" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on group activity" ON "public"."group_activity_log" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on location_aliases" ON "public"."location_aliases" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on report updates" ON "public"."checklist_report_updates" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on reports" ON "public"."checklist_reports" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on tool_images" ON "public"."tool_images" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on tools" ON "public"."tools" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on transactions" ON "public"."tool_transactions" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role can do everything on users" ON "public"."users" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role manages tracker company assignments" ON "public"."tracker_company_assignments" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role manages tracker tool assignments" ON "public"."tracker_tool_assignments" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role manages trackers" ON "public"."trackers" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role personal exports" ON "public"."personal_inventory_exports" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role personal images" ON "public"."personal_tool_images" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role personal tools" ON "public"."personal_tools" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role personal tx" ON "public"."personal_tool_transactions" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Service role tool_search_aliases" ON "public"."tool_search_aliases" TO "service_role" USING (true) WITH CHECK (true);



CREATE POLICY "Superadmins can create access codes" ON "public"."company_access_codes" FOR INSERT TO "authenticated" WITH CHECK ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins can delete access codes" ON "public"."company_access_codes" FOR DELETE TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins can manage all companies" ON "public"."companies" TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"())) WITH CHECK ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins can view all access codes" ON "public"."company_access_codes" FOR SELECT TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins can view all tools" ON "public"."tools" FOR SELECT TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins can view all transactions" ON "public"."tool_transactions" FOR SELECT TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins can view all users" ON "public"."users" FOR SELECT TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins can view export schedule" ON "public"."export_schedule_settings" FOR SELECT TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins manage company assignments" ON "public"."tracker_company_assignments" TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"())) WITH CHECK ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins manage trackers" ON "public"."trackers" TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"())) WITH CHECK ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Superadmins view all tool assignments" ON "public"."tracker_tool_assignments" FOR SELECT TO "authenticated" USING ("public"."is_superadmin"("auth"."uid"()));



CREATE POLICY "Techs can view tech access codes in their company" ON "public"."company_access_codes" FOR SELECT TO "authenticated" USING (((EXISTS ( SELECT 1
   FROM "public"."users"
  WHERE (("users"."id" = "auth"."uid"()) AND ("users"."role" = 'tech'::"text") AND ("users"."company_id" = "company_access_codes"."company_id")))) AND ("role" = 'tech'::"text")));



CREATE POLICY "Users can create checklist reports in their company" ON "public"."checklist_reports" FOR INSERT TO "authenticated" WITH CHECK (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can create transaction batches in their company" ON "public"."transaction_batches" FOR INSERT TO "authenticated" WITH CHECK (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can create transactions in their company" ON "public"."tool_transactions" FOR INSERT TO "authenticated" WITH CHECK ((("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND (("from_user_id" = "auth"."uid"()) OR ("to_user_id" = "auth"."uid"()) OR ("from_user_id" IS NULL)) AND (EXISTS ( SELECT 1
   FROM "public"."users"
  WHERE (("users"."id" = "tool_transactions"."to_user_id") AND ("users"."company_id" = "public"."get_user_company_id"("auth"."uid"())))))));



CREATE POLICY "Users can delete images in their company" ON "public"."tool_images" FOR DELETE TO "authenticated" USING ((("company_id" = "public"."get_user_company_id"("auth"."uid"())) OR (EXISTS ( SELECT 1
   FROM "public"."tools"
  WHERE (("tools"."id" = "tool_images"."tool_id") AND ("tools"."current_owner" = "auth"."uid"()))))));



CREATE POLICY "Users can insert images in their company" ON "public"."tool_images" FOR INSERT TO "authenticated" WITH CHECK ((("company_id" = "public"."get_user_company_id"("auth"."uid"())) AND (EXISTS ( SELECT 1
   FROM "public"."tools"
  WHERE (("tools"."id" = "tool_images"."tool_id") AND ("tools"."company_id" = "public"."get_user_company_id"("auth"."uid"())))))));



CREATE POLICY "Users can update tool ownership for transfers" ON "public"."tools" FOR UPDATE TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"()))) WITH CHECK (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view checklist report updates in their company" ON "public"."checklist_report_updates" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view checklist reports in their company" ON "public"."checklist_reports" FOR SELECT TO "authenticated" USING ((("company_id" = "public"."get_user_company_id"("auth"."uid"())) OR (EXISTS ( SELECT 1
   FROM "public"."tool_transactions"
  WHERE (("tool_transactions"."id" = "checklist_reports"."transaction_id") AND (("tool_transactions"."from_user_id" = "auth"."uid"()) OR ("tool_transactions"."to_user_id" = "auth"."uid"())))))));



CREATE POLICY "Users can view checklists in their company" ON "public"."tool_checklists" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view images in their company" ON "public"."tool_images" FOR SELECT TO "authenticated" USING ((("company_id" = "public"."get_user_company_id"("auth"."uid"())) OR (EXISTS ( SELECT 1
   FROM "public"."tools"
  WHERE (("tools"."id" = "tool_images"."tool_id") AND ("tools"."current_owner" = "auth"."uid"()))))));



CREATE POLICY "Users can view other users in their company" ON "public"."users" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view their company aliases" ON "public"."location_aliases" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view their company settings" ON "public"."company_settings" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view their own company" ON "public"."companies" FOR SELECT TO "authenticated" USING (("id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view their own record" ON "public"."users" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "id"));



CREATE POLICY "Users can view tool group members in their company" ON "public"."tool_group_members" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."tool_groups" "g"
  WHERE (("g"."id" = "tool_group_members"."group_id") AND ("g"."company_id" = "public"."get_user_company_id"("auth"."uid"()))))));



CREATE POLICY "Users can view tool groups in their company" ON "public"."tool_groups" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view tool search aliases in their company" ON "public"."tool_search_aliases" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view tools in their company" ON "public"."tools" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view transaction batches in their company" ON "public"."transaction_batches" FOR SELECT TO "authenticated" USING (("company_id" = "public"."get_user_company_id"("auth"."uid"())));



CREATE POLICY "Users can view transactions in their company" ON "public"."tool_transactions" FOR SELECT TO "authenticated" USING ((("company_id" = "public"."get_user_company_id"("auth"."uid"())) OR ("from_user_id" = "auth"."uid"()) OR ("to_user_id" = "auth"."uid"())));



ALTER TABLE "public"."app_version_control" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."checklist_report_updates" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."checklist_reports" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."companies" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."company_access_codes" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."company_events" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "company_events_insert" ON "public"."company_events" FOR INSERT WITH CHECK (("company_id" IN ( SELECT "users"."company_id"
   FROM "public"."users"
  WHERE (("users"."id" = "auth"."uid"()) AND ("users"."role" = 'admin'::"text")))));



CREATE POLICY "company_events_select" ON "public"."company_events" FOR SELECT USING (("company_id" IN ( SELECT "users"."company_id"
   FROM "public"."users"
  WHERE ("users"."id" = "auth"."uid"()))));



ALTER TABLE "public"."company_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."export_schedule_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."group_activity_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."location_aliases" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."personal_inventory_exports" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."personal_tool_images" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."personal_tool_transactions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."personal_tools" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."scheduled_export_runs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tool_checklists" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tool_group_members" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tool_groups" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tool_images" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tool_search_aliases" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tool_transactions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tools" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tracker_company_assignments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tracker_locations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tracker_tool_assignments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."trackers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."transaction_batches" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."users" ENABLE ROW LEVEL SECURITY;




ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";









REVOKE USAGE ON SCHEMA "public" FROM PUBLIC;
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";














































































































































































GRANT ALL ON FUNCTION "public"."assign_personal_tool_number"() TO "anon";
GRANT ALL ON FUNCTION "public"."assign_personal_tool_number"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."assign_personal_tool_number"() TO "service_role";



GRANT ALL ON FUNCTION "public"."assign_tracker_to_company"("p_serial" "text", "p_company_id" "uuid", "p_notes" "text", "p_company_number" integer) TO "anon";
GRANT ALL ON FUNCTION "public"."assign_tracker_to_company"("p_serial" "text", "p_company_id" "uuid", "p_notes" "text", "p_company_number" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."assign_tracker_to_company"("p_serial" "text", "p_company_id" "uuid", "p_notes" "text", "p_company_number" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."attach_tracker_to_tool"("p_serial" "text", "p_tool_id" "uuid", "p_mount_type" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."attach_tracker_to_tool"("p_serial" "text", "p_tool_id" "uuid", "p_mount_type" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."attach_tracker_to_tool"("p_serial" "text", "p_tool_id" "uuid", "p_mount_type" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."check_company_limits"("p_company_id" "uuid", "p_kind" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."check_company_limits"("p_company_id" "uuid", "p_kind" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."check_company_limits"("p_company_id" "uuid", "p_kind" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."company_tracked_tools_map"() TO "anon";
GRANT ALL ON FUNCTION "public"."company_tracked_tools_map"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."company_tracked_tools_map"() TO "service_role";



GRANT ALL ON FUNCTION "public"."company_tracker_pool"() TO "anon";
GRANT ALL ON FUNCTION "public"."company_tracker_pool"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."company_tracker_pool"() TO "service_role";



GRANT ALL ON FUNCTION "public"."create_group_tool_with_checklist"("p_group_id" "uuid", "p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_owner_id" "uuid", "p_location" "text", "p_include_in_global_search" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."create_group_tool_with_checklist"("p_group_id" "uuid", "p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_owner_id" "uuid", "p_location" "text", "p_include_in_global_search" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_group_tool_with_checklist"("p_group_id" "uuid", "p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_owner_id" "uuid", "p_location" "text", "p_include_in_global_search" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_location" "text", "p_owner_id" "uuid", "p_owner_specified" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_location" "text", "p_owner_id" "uuid", "p_owner_specified" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_tool_with_checklist"("p_number" "text", "p_name" "text", "p_description" "text", "p_photo_url" "text", "p_company_id" "uuid", "p_checklist" "jsonb", "p_location" "text", "p_owner_id" "uuid", "p_owner_specified" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."delete_location_alias"("p_alias_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."delete_location_alias"("p_alias_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."delete_location_alias"("p_alias_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."delete_tool"("p_tool_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."delete_tool"("p_tool_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."delete_tool"("p_tool_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."delete_tool_search_alias"("p_alias_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."delete_tool_search_alias"("p_alias_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."delete_tool_search_alias"("p_alias_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."delete_user"("user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."delete_user"("user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."delete_user"("user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."detach_tracker_from_tool"("p_tool_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."detach_tracker_from_tool"("p_tool_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."detach_tracker_from_tool"("p_tool_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."duplicate_tools"("p_source_tool_id" "uuid", "p_company_id" "uuid", "p_actor_id" "uuid", "p_actor_name" "text", "p_copies" "jsonb", "p_location" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."duplicate_tools"("p_source_tool_id" "uuid", "p_company_id" "uuid", "p_actor_id" "uuid", "p_actor_name" "text", "p_copies" "jsonb", "p_location" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."duplicate_tools"("p_source_tool_id" "uuid", "p_company_id" "uuid", "p_actor_id" "uuid", "p_actor_name" "text", "p_copies" "jsonb", "p_location" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."enforce_company_active"() TO "anon";
GRANT ALL ON FUNCTION "public"."enforce_company_active"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."enforce_company_active"() TO "service_role";



GRANT ALL ON FUNCTION "public"."enforce_tool_limit"() TO "anon";
GRANT ALL ON FUNCTION "public"."enforce_tool_limit"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."enforce_tool_limit"() TO "service_role";



GRANT ALL ON FUNCTION "public"."enforce_user_limit"() TO "anon";
GRANT ALL ON FUNCTION "public"."enforce_user_limit"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."enforce_user_limit"() TO "service_role";



GRANT ALL ON FUNCTION "public"."ensure_single_primary"() TO "anon";
GRANT ALL ON FUNCTION "public"."ensure_single_primary"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."ensure_single_primary"() TO "service_role";



GRANT ALL ON FUNCTION "public"."extract_tool_number"("text_number" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."extract_tool_number"("text_number" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."extract_tool_number"("text_number" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_companies_overview"() TO "anon";
GRANT ALL ON FUNCTION "public"."get_companies_overview"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_companies_overview"() TO "service_role";



GRANT ALL ON FUNCTION "public"."get_company_aliases"("p_company_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_company_aliases"("p_company_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_company_aliases"("p_company_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_company_settings"("p_company_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_company_settings"("p_company_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_company_settings"("p_company_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_my_company_settings"() TO "anon";
GRANT ALL ON FUNCTION "public"."get_my_company_settings"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_my_company_settings"() TO "service_role";



GRANT ALL ON FUNCTION "public"."get_user_company_id"("user_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_user_company_id"("user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_user_company_id"("user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "anon";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "service_role";



GRANT ALL ON FUNCTION "public"."is_admin"("uid" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."is_admin"("uid" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_admin"("uid" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."is_company_active"("cid" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."is_company_active"("cid" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_company_active"("cid" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."is_superadmin"("uid" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."is_superadmin"("uid" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_superadmin"("uid" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."join_company_with_code"("p_user_id" "uuid", "p_code" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."join_company_with_code"("p_user_id" "uuid", "p_code" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."join_company_with_code"("p_user_id" "uuid", "p_code" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."join_company_with_code"("p_user_id" "uuid", "p_code" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."list_admin_activity_feed"("p_query" "text", "p_limit" integer, "p_offset" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."list_admin_activity_feed"("p_query" "text", "p_limit" integer, "p_offset" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."list_admin_activity_feed"("p_query" "text", "p_limit" integer, "p_offset" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."list_tool_search_aliases"("p_tool_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."list_tool_search_aliases"("p_tool_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."list_tool_search_aliases"("p_tool_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."log_group_activity"() TO "anon";
GRANT ALL ON FUNCTION "public"."log_group_activity"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."log_group_activity"() TO "service_role";



GRANT ALL ON FUNCTION "public"."maybe_queue_weekly_export_runs"() TO "anon";
GRANT ALL ON FUNCTION "public"."maybe_queue_weekly_export_runs"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."maybe_queue_weekly_export_runs"() TO "service_role";



GRANT ALL ON FUNCTION "public"."next_company_tracker_number"("p_company_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."next_company_tracker_number"("p_company_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."next_company_tracker_number"("p_company_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."normalize_location"("p_company_id" "uuid", "p_input_location" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."normalize_location"("p_company_id" "uuid", "p_input_location" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."normalize_location"("p_company_id" "uuid", "p_input_location" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."normalize_search_text"("p_input" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."normalize_search_text"("p_input" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."normalize_search_text"("p_input" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."reclaim_tracker_to_global"("p_serial" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."reclaim_tracker_to_global"("p_serial" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."reclaim_tracker_to_global"("p_serial" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."recompute_company_active_on_delete"() TO "anon";
GRANT ALL ON FUNCTION "public"."recompute_company_active_on_delete"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."recompute_company_active_on_delete"() TO "service_role";



GRANT ALL ON FUNCTION "public"."recompute_group_members_global_search"("p_group_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."recompute_group_members_global_search"("p_group_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."recompute_group_members_global_search"("p_group_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."recompute_tool_include_in_global_search"("p_tool_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."recompute_tool_include_in_global_search"("p_tool_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."recompute_tool_include_in_global_search"("p_tool_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."refresh_tool_current_location"("p_tool_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."refresh_tool_current_location"("p_tool_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."refresh_tool_current_location"("p_tool_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."remove_user_from_company"("p_user_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."remove_user_from_company"("p_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."replace_tool_ai_aliases"("p_tool_id" "uuid", "p_aliases" "text"[]) TO "anon";
GRANT ALL ON FUNCTION "public"."replace_tool_ai_aliases"("p_tool_id" "uuid", "p_aliases" "text"[]) TO "authenticated";
GRANT ALL ON FUNCTION "public"."replace_tool_ai_aliases"("p_tool_id" "uuid", "p_aliases" "text"[]) TO "service_role";



GRANT ALL ON FUNCTION "public"."search_tools"("p_company_id" "uuid", "p_term" "text", "p_limit" integer, "p_offset" integer, "p_scope" "text", "p_group_id" "uuid", "p_owner_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."search_tools"("p_company_id" "uuid", "p_term" "text", "p_limit" integer, "p_offset" integer, "p_scope" "text", "p_group_id" "uuid", "p_owner_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."search_tools"("p_company_id" "uuid", "p_term" "text", "p_limit" integer, "p_offset" integer, "p_scope" "text", "p_group_id" "uuid", "p_owner_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_checklist_items"("items" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."set_checklist_items"("items" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_checklist_items"("items" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_group_include_members_in_global_search"("p_group_id" "uuid", "p_include" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."set_group_include_members_in_global_search"("p_group_id" "uuid", "p_include" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_group_include_members_in_global_search"("p_group_id" "uuid", "p_include" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."set_tool_include_in_global_search"("p_tool_id" "uuid", "p_include" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."set_tool_include_in_global_search"("p_tool_id" "uuid", "p_include" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_tool_include_in_global_search"("p_tool_id" "uuid", "p_include" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."store_deleted_user_name"() TO "anon";
GRANT ALL ON FUNCTION "public"."store_deleted_user_name"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."store_deleted_user_name"() TO "service_role";



GRANT ALL ON FUNCTION "public"."superadmin_company_tracker_history"("p_company_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."superadmin_company_tracker_history"("p_company_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."superadmin_company_tracker_history"("p_company_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."superadmin_company_trackers"() TO "anon";
GRANT ALL ON FUNCTION "public"."superadmin_company_trackers"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."superadmin_company_trackers"() TO "service_role";



GRANT ALL ON FUNCTION "public"."superadmin_global_tracker_pool"() TO "anon";
GRANT ALL ON FUNCTION "public"."superadmin_global_tracker_pool"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."superadmin_global_tracker_pool"() TO "service_role";



GRANT ALL ON FUNCTION "public"."tool_breadcrumb"("p_tool_id" "uuid", "p_since" timestamp with time zone, "p_until" timestamp with time zone) TO "anon";
GRANT ALL ON FUNCTION "public"."tool_breadcrumb"("p_tool_id" "uuid", "p_since" timestamp with time zone, "p_until" timestamp with time zone) TO "authenticated";
GRANT ALL ON FUNCTION "public"."tool_breadcrumb"("p_tool_id" "uuid", "p_since" timestamp with time zone, "p_until" timestamp with time zone) TO "service_role";



GRANT ALL ON FUNCTION "public"."tool_current_location"("p_tool_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."tool_current_location"("p_tool_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."tool_current_location"("p_tool_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."tool_tracker_history"("p_tool_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."tool_tracker_history"("p_tool_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."tool_tracker_history"("p_tool_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."tools_set_search_norm"() TO "anon";
GRANT ALL ON FUNCTION "public"."tools_set_search_norm"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."tools_set_search_norm"() TO "service_role";



GRANT ALL ON FUNCTION "public"."tracker_display_name"("p_serial" "text", "p_company_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."tracker_display_name"("p_serial" "text", "p_company_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."tracker_display_name"("p_serial" "text", "p_company_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."tracker_latest_fix"("p_serial" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."tracker_latest_fix"("p_serial" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."tracker_latest_fix"("p_serial" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."tracker_locations_sync_current"() TO "anon";
GRANT ALL ON FUNCTION "public"."tracker_locations_sync_current"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."tracker_locations_sync_current"() TO "service_role";



GRANT ALL ON FUNCTION "public"."trg_tool_group_members_recompute_global_search"() TO "anon";
GRANT ALL ON FUNCTION "public"."trg_tool_group_members_recompute_global_search"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."trg_tool_group_members_recompute_global_search"() TO "service_role";



GRANT ALL ON FUNCTION "public"."trg_tool_groups_recompute_global_search"() TO "anon";
GRANT ALL ON FUNCTION "public"."trg_tool_groups_recompute_global_search"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."trg_tool_groups_recompute_global_search"() TO "service_role";



GRANT ALL ON FUNCTION "public"."update_app_version_control_updated_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."update_app_version_control_updated_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_app_version_control_updated_at"() TO "service_role";



GRANT ALL ON TABLE "public"."export_schedule_settings" TO "anon";
GRANT ALL ON TABLE "public"."export_schedule_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."export_schedule_settings" TO "service_role";



GRANT ALL ON FUNCTION "public"."update_export_schedule"("p_weekday" smallint, "p_hour" smallint, "p_minute" smallint) TO "anon";
GRANT ALL ON FUNCTION "public"."update_export_schedule"("p_weekday" smallint, "p_hour" smallint, "p_minute" smallint) TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_export_schedule"("p_weekday" smallint, "p_hour" smallint, "p_minute" smallint) TO "service_role";



GRANT ALL ON FUNCTION "public"."upsert_company_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."upsert_company_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."upsert_company_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid", "p_use_default_location" boolean, "p_use_default_owner" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid", "p_use_default_location" boolean, "p_use_default_owner" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."upsert_company_settings"("p_company_id" "uuid", "p_default_location" "text", "p_default_owner_id" "uuid", "p_use_default_location" boolean, "p_use_default_owner" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."upsert_company_tools_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."upsert_company_tools_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."upsert_company_tools_export_settings"("p_company_id" "uuid", "p_enabled" boolean, "p_recipients" "text"[], "p_frequency" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."upsert_location_alias"("p_company_id" "uuid", "p_alias" "text", "p_normalized_location" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."upsert_location_alias"("p_company_id" "uuid", "p_alias" "text", "p_normalized_location" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."upsert_location_alias"("p_company_id" "uuid", "p_alias" "text", "p_normalized_location" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."upsert_tool_search_alias"("p_tool_id" "uuid", "p_alias" "text", "p_source" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."upsert_tool_search_alias"("p_tool_id" "uuid", "p_alias" "text", "p_source" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."upsert_tool_search_alias"("p_tool_id" "uuid", "p_alias" "text", "p_source" "text") TO "service_role";
























GRANT ALL ON TABLE "public"."app_version_control" TO "anon";
GRANT ALL ON TABLE "public"."app_version_control" TO "authenticated";
GRANT ALL ON TABLE "public"."app_version_control" TO "service_role";



GRANT ALL ON TABLE "public"."checklist_report_updates" TO "anon";
GRANT ALL ON TABLE "public"."checklist_report_updates" TO "authenticated";
GRANT ALL ON TABLE "public"."checklist_report_updates" TO "service_role";



GRANT ALL ON TABLE "public"."checklist_reports" TO "anon";
GRANT ALL ON TABLE "public"."checklist_reports" TO "authenticated";
GRANT ALL ON TABLE "public"."checklist_reports" TO "service_role";



GRANT ALL ON TABLE "public"."companies" TO "anon";
GRANT ALL ON TABLE "public"."companies" TO "authenticated";
GRANT ALL ON TABLE "public"."companies" TO "service_role";



GRANT ALL ON TABLE "public"."company_access_codes" TO "anon";
GRANT ALL ON TABLE "public"."company_access_codes" TO "authenticated";
GRANT ALL ON TABLE "public"."company_access_codes" TO "service_role";



GRANT ALL ON TABLE "public"."company_events" TO "anon";
GRANT ALL ON TABLE "public"."company_events" TO "authenticated";
GRANT ALL ON TABLE "public"."company_events" TO "service_role";



GRANT ALL ON TABLE "public"."company_settings" TO "anon";
GRANT ALL ON TABLE "public"."company_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."company_settings" TO "service_role";



GRANT ALL ON TABLE "public"."group_activity_log" TO "anon";
GRANT ALL ON TABLE "public"."group_activity_log" TO "authenticated";
GRANT ALL ON TABLE "public"."group_activity_log" TO "service_role";



GRANT ALL ON TABLE "public"."location_aliases" TO "anon";
GRANT ALL ON TABLE "public"."location_aliases" TO "authenticated";
GRANT ALL ON TABLE "public"."location_aliases" TO "service_role";



GRANT ALL ON TABLE "public"."personal_inventory_exports" TO "anon";
GRANT ALL ON TABLE "public"."personal_inventory_exports" TO "authenticated";
GRANT ALL ON TABLE "public"."personal_inventory_exports" TO "service_role";



GRANT ALL ON TABLE "public"."personal_tool_images" TO "anon";
GRANT ALL ON TABLE "public"."personal_tool_images" TO "authenticated";
GRANT ALL ON TABLE "public"."personal_tool_images" TO "service_role";



GRANT ALL ON TABLE "public"."personal_tool_transactions" TO "anon";
GRANT ALL ON TABLE "public"."personal_tool_transactions" TO "authenticated";
GRANT ALL ON TABLE "public"."personal_tool_transactions" TO "service_role";



GRANT ALL ON TABLE "public"."personal_tools" TO "anon";
GRANT ALL ON TABLE "public"."personal_tools" TO "authenticated";
GRANT ALL ON TABLE "public"."personal_tools" TO "service_role";



GRANT ALL ON TABLE "public"."scheduled_export_runs" TO "anon";
GRANT ALL ON TABLE "public"."scheduled_export_runs" TO "authenticated";
GRANT ALL ON TABLE "public"."scheduled_export_runs" TO "service_role";



GRANT ALL ON TABLE "public"."tool_checklists" TO "anon";
GRANT ALL ON TABLE "public"."tool_checklists" TO "authenticated";
GRANT ALL ON TABLE "public"."tool_checklists" TO "service_role";



GRANT ALL ON TABLE "public"."tool_group_members" TO "anon";
GRANT ALL ON TABLE "public"."tool_group_members" TO "authenticated";
GRANT ALL ON TABLE "public"."tool_group_members" TO "service_role";



GRANT ALL ON TABLE "public"."tool_groups" TO "anon";
GRANT ALL ON TABLE "public"."tool_groups" TO "authenticated";
GRANT ALL ON TABLE "public"."tool_groups" TO "service_role";



GRANT ALL ON TABLE "public"."tool_images" TO "anon";
GRANT ALL ON TABLE "public"."tool_images" TO "authenticated";
GRANT ALL ON TABLE "public"."tool_images" TO "service_role";



GRANT ALL ON TABLE "public"."tool_search_aliases" TO "anon";
GRANT ALL ON TABLE "public"."tool_search_aliases" TO "authenticated";
GRANT ALL ON TABLE "public"."tool_search_aliases" TO "service_role";



GRANT ALL ON TABLE "public"."tool_transactions" TO "anon";
GRANT ALL ON TABLE "public"."tool_transactions" TO "authenticated";
GRANT ALL ON TABLE "public"."tool_transactions" TO "service_role";



GRANT ALL ON TABLE "public"."tools" TO "anon";
GRANT ALL ON TABLE "public"."tools" TO "authenticated";
GRANT ALL ON TABLE "public"."tools" TO "service_role";



GRANT ALL ON TABLE "public"."tracker_company_assignments" TO "anon";
GRANT ALL ON TABLE "public"."tracker_company_assignments" TO "authenticated";
GRANT ALL ON TABLE "public"."tracker_company_assignments" TO "service_role";



GRANT ALL ON TABLE "public"."tracker_locations" TO "anon";
GRANT ALL ON TABLE "public"."tracker_locations" TO "authenticated";
GRANT ALL ON TABLE "public"."tracker_locations" TO "service_role";



GRANT ALL ON SEQUENCE "public"."tracker_locations_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."tracker_locations_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."tracker_locations_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."tracker_tool_assignments" TO "anon";
GRANT ALL ON TABLE "public"."tracker_tool_assignments" TO "authenticated";
GRANT ALL ON TABLE "public"."tracker_tool_assignments" TO "service_role";



GRANT ALL ON TABLE "public"."trackers" TO "anon";
GRANT ALL ON TABLE "public"."trackers" TO "authenticated";
GRANT ALL ON TABLE "public"."trackers" TO "service_role";



GRANT ALL ON TABLE "public"."transaction_batches" TO "anon";
GRANT ALL ON TABLE "public"."transaction_batches" TO "authenticated";
GRANT ALL ON TABLE "public"."transaction_batches" TO "service_role";



GRANT ALL ON TABLE "public"."users" TO "anon";
GRANT ALL ON TABLE "public"."users" TO "authenticated";
GRANT ALL ON TABLE "public"."users" TO "service_role";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES  TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES  TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES  TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES  TO "service_role";



ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS  TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS  TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS  TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS  TO "service_role";



ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES  TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES  TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES  TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES  TO "service_role";



























