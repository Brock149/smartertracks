-- Duplicate tools in one transaction, assign an owner when creating a single
-- tool, and keep a duplication batch as one activity-log line.
-- Paste this whole file into the Supabase SQL editor.

ALTER TABLE public.tool_transactions
  ADD COLUMN IF NOT EXISTS suppress_activity_feed boolean NOT NULL DEFAULT false;

COMMENT ON COLUMN public.tool_transactions.suppress_activity_feed IS
  'When true, the row is real custody history for the tool but is omitted from the admin activity feed.';

ALTER TABLE public.company_events
  ADD COLUMN IF NOT EXISTS payload jsonb;

COMMENT ON COLUMN public.company_events.payload IS
  'Optional structured detail for an event. tools_duplicated stores one object per copy.';

CREATE INDEX IF NOT EXISTS idx_tool_transactions_feed_timestamp
  ON public.tool_transactions ("timestamp" DESC, id DESC)
  WHERE suppress_activity_feed = false;

-- Replace the 7-arg create function with one that can take an explicit owner.
-- The older 6-arg overload is left in place.
DROP FUNCTION IF EXISTS public.create_tool_with_checklist(text, text, text, text, uuid, jsonb, text);

CREATE OR REPLACE FUNCTION public.create_tool_with_checklist(
  p_number text,
  p_name text,
  p_description text,
  p_photo_url text,
  p_company_id uuid,
  p_checklist jsonb,
  p_location text DEFAULT NULL,
  p_owner_id uuid DEFAULT NULL,
  p_owner_specified boolean DEFAULT false
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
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

ALTER FUNCTION public.create_tool_with_checklist(text, text, text, text, uuid, jsonb, text, uuid, boolean) OWNER TO postgres;

GRANT ALL ON FUNCTION public.create_tool_with_checklist(text, text, text, text, uuid, jsonb, text, uuid, boolean) TO anon;
GRANT ALL ON FUNCTION public.create_tool_with_checklist(text, text, text, text, uuid, jsonb, text, uuid, boolean) TO authenticated;
GRANT ALL ON FUNCTION public.create_tool_with_checklist(text, text, text, text, uuid, jsonb, text, uuid, boolean) TO service_role;

-- p_copies is an ordered array of { "owner_id": "<uuid>" | null }.
-- Numbers are "{name} #{n}", with a trailing " #123" stripped from the name
-- so the base stays stable. Owners are applied in array order.
-- p_location, when set, is the location stored on every copy. Empty uses the
-- source tool's latest location.
DROP FUNCTION IF EXISTS public.duplicate_tools(uuid, uuid, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.duplicate_tools(uuid, uuid, uuid, text, jsonb, text);

CREATE OR REPLACE FUNCTION public.duplicate_tools(
  p_source_tool_id uuid,
  p_company_id uuid,
  p_actor_id uuid,
  p_actor_name text,
  p_copies jsonb,
  p_location text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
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
$$;

ALTER FUNCTION public.duplicate_tools(uuid, uuid, uuid, text, jsonb, text) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.duplicate_tools(uuid, uuid, uuid, text, jsonb, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.duplicate_tools(uuid, uuid, uuid, text, jsonb, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.duplicate_tools(uuid, uuid, uuid, text, jsonb, text) TO service_role;

CREATE OR REPLACE FUNCTION public.list_admin_activity_feed(
  p_query text DEFAULT '',
  p_limit integer DEFAULT 10,
  p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path = public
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

COMMENT ON FUNCTION public.list_admin_activity_feed(text, integer, integer) IS
  'Paged admin activity feed (tool transactions + company events). Duplicate-batch assignments are hidden; their detail lives on the tools_duplicated event.';

REVOKE ALL ON FUNCTION public.list_admin_activity_feed(text, integer, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_admin_activity_feed(text, integer, integer) FROM anon;
GRANT EXECUTE ON FUNCTION public.list_admin_activity_feed(text, integer, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_admin_activity_feed(text, integer, integer) TO service_role;

NOTIFY pgrst, 'reload schema';
