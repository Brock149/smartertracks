-- Each duplicate copy can carry its own location. An empty copy location
-- still falls back to p_location, then the source tool's latest location.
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
    v_locations text[] := '{}'::text[];
    v_item jsonb;
    v_owner_text text;
    v_owner_id uuid;
    v_owner_name text;
    v_candidate text;
    v_tool_id uuid;
    v_inserted boolean;
    v_attempt integer;
    v_location text;
    v_location_text text;
    v_fallback text;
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
        v_locations := array_append(v_locations, btrim(coalesce(v_item->>'location', '')));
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
        v_fallback := btrim(p_location);
    else
        select tx.location into v_fallback
        from tool_transactions tx
        where tx.tool_id = p_source_tool_id
        order by tx.timestamp desc nulls last, tx.created_at desc
        limit 1;

        if v_fallback is null or btrim(v_fallback) = '' then
            v_fallback := 'Not specified';
        end if;
    end if;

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

        v_location_text := v_locations[i];
        if v_location_text is null or btrim(v_location_text) = '' then
            v_location_text := v_fallback;
        end if;
        v_location := normalize_location(p_company_id, v_location_text);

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
            'owner_name', v_owner_name,
            'location', v_location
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
