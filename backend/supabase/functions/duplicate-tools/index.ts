import { serve } from 'https://deno.land/std@0.168.0/http/server.ts'
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { triggerAliasGeneration } from '../_shared/triggerAliasGeneration.ts'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
}

serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }

  try {
    const supabaseClient = createClient(
      Deno.env.get('SUPABASE_URL') ?? '',
      Deno.env.get('SERVICE_KEY') ?? ''
    )

    const authHeader = req.headers.get('Authorization')
    if (!authHeader) {
      return new Response(
        JSON.stringify({ error: 'No authorization header' }),
        { status: 401, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      )
    }

    const token = authHeader.replace('Bearer ', '')
    const { data: { user }, error: authError } = await supabaseClient.auth.getUser(token)
    if (authError || !user) {
      return new Response(
        JSON.stringify({ error: 'Invalid token' }),
        { status: 401, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      )
    }

    const { data: userData, error: userError } = await supabaseClient
      .from('users')
      .select('role, company_id, name')
      .eq('id', user.id)
      .single()

    if (userError || !userData) {
      return new Response(
        JSON.stringify({ error: 'User not found' }),
        { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      )
    }

    if (userData.role !== 'admin') {
      return new Response(
        JSON.stringify({ error: 'Only admins can duplicate tools' }),
        { status: 403, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      )
    }

    const body = await req.json()
    const sourceToolId = body?.source_tool_id
    const rawCopies = body?.copies

    if (typeof sourceToolId !== 'string' || !sourceToolId) {
      return new Response(
        JSON.stringify({ error: 'Choose a tool to duplicate' }),
        { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      )
    }

    if (!Array.isArray(rawCopies) || rawCopies.length < 1 || rawCopies.length > 200) {
      return new Response(
        JSON.stringify({ error: 'Quantity must be between 1 and 200' }),
        { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      )
    }

    const copies = rawCopies.map((item: { owner_id?: string | null; location?: unknown }) => {
      const ownerId = item?.owner_id
      const location = typeof item?.location === 'string' ? item.location.trim() : ''
      return {
        owner_id: typeof ownerId === 'string' && ownerId ? ownerId : null,
        location,
      }
    })

    const location = typeof body?.location === 'string' ? body.location.trim() : ''

    const { data, error } = await supabaseClient.rpc('duplicate_tools', {
      p_source_tool_id: sourceToolId,
      p_company_id: userData.company_id,
      p_actor_id: user.id,
      p_actor_name: userData.name || user.email || 'An admin',
      p_copies: copies,
      p_location: location || null,
    })

    if (error) {
      return new Response(
        JSON.stringify({ error: error.message }),
        { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      )
    }

    const supabaseUrl = Deno.env.get('SUPABASE_URL') ?? ''
    const serviceKey = Deno.env.get('SERVICE_KEY') ?? Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? ''
    const result = typeof data === 'string' ? JSON.parse(data) : (data ?? {})
    const created = Array.isArray(result?.tools) ? result.tools : []
    for (const tool of created) {
      if (tool?.tool_id) {
        triggerAliasGeneration(supabaseUrl, serviceKey, token, tool.tool_id)
      }
    }

    return new Response(
      JSON.stringify({ success: true, ...result }),
      { status: 200, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
    )
  } catch (error) {
    return new Response(
      JSON.stringify({ error: error.message }),
      { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
    )
  }
})
