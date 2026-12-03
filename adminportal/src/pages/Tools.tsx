import { useEffect, useMemo, useRef, useState } from 'react'
import { useSearchParams } from 'react-router-dom'
import { supabase } from '../lib/supabaseClient'
import { ToolImageUpload } from '../components/ToolImageUpload'
import { ToolImageGallery } from '../components/ToolImageGallery'
import {
  fetchToolImages,
  deleteToolImageRecord,
  uploadToolImageToStorage,
  insertToolImageRecord,
  removeStorageObject,
  MAX_ORIGINAL_BYTES,
} from '../lib/uploadImage'
import { useCompanyFeatures } from '../hooks/useCompanyFeatures'
import { getMyCompanySettings } from '../lib/companySettingsApi'
import {
  searchTools,
  listToolSearchAliases,
  upsertToolSearchAlias,
  deleteToolSearchAlias,
  setToolIncludeInGlobalSearch,
  regenerateToolAliases,
  type ToolSearchAlias,
  type ToolSearchResult,
} from '../lib/toolSearch'
import ReportDamageModal from '../components/ReportDamageModal'
import UpdateLocationModal from '../components/UpdateLocationModal'
import UserPicker from '../components/UserPicker'
import DuplicateToolModal from '../components/DuplicateToolModal'

interface Tool {
  id: string
  number: string
  name: string
  description: string
  created_at: string
  company_id: string
  current_owner: string | null
  deleted_owner_name?: string | null
  photo_url?: string
  estimated_cost?: number | null
  include_in_global_search?: boolean
  match_rank?: number
  owner?: {
    name: string
  }
  latest_transaction?: Array<{
    location: string
    stored_at: string
    timestamp: string
  }>
  checklist?: Array<{
    item_name: string
    required: boolean
  }>
}

interface ChecklistItem {
  id: string
  tool_id: string
  item_name: string
  required: boolean
}

function mapSearchResults(results: ToolSearchResult[]): Tool[] {
  return results.map((t) => ({
    id: t.id,
    number: t.number,
    name: t.name,
    description: t.description || '',
    created_at: '',
    company_id: t.company_id || '',
    current_owner: t.current_owner ?? null,
    include_in_global_search: t.include_in_global_search,
    match_rank: t.match_rank ?? 0,
    owner: t.owner_name ? { name: t.owner_name } : undefined,
    latest_transaction: t.location
      ? [{ location: t.location, stored_at: t.stored_at || '', timestamp: '' }]
      : [],
    photo_url: t.photo_url || undefined,
  }))
}

export default function Tools() {
  const { features } = useCompanyFeatures()
  const [tools, setTools] = useState<Tool[]>([])
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<string | null>(null)
  const [searchParams, setSearchParams] = useSearchParams()
  const searchTerm = searchParams.get('q') ?? ''
  const searchTermRef = useRef(searchTerm)
  searchTermRef.current = searchTerm
  const searchRequestRef = useRef(0)
  const toolsFetchRef = useRef(0)
  const locationOverridesRef = useRef(new Map<string, { location: string; storedAt: string }>())
  const [remoteSearchResults, setRemoteSearchResults] = useState<Tool[] | null>(null)
  const [searchingRemote, setSearchingRemote] = useState(false)
  const [editAliases, setEditAliases] = useState<ToolSearchAlias[]>([])
  const [newAliasText, setNewAliasText] = useState('')
  const [aliasesLoading, setAliasesLoading] = useState(false)
  const [regenAliasesLoading, setRegenAliasesLoading] = useState(false)
  const [showKeywords, setShowKeywords] = useState(false)
  const [selectedTool, setSelectedTool] = useState<Tool | null>(null)
  const [checklistItems, setChecklistItems] = useState<ChecklistItem[]>([])
  const [isChecklistModalOpen, setIsChecklistModalOpen] = useState(false)
  const [loadingChecklist, setLoadingChecklist] = useState(false)
  const [isCreateModalOpen, setIsCreateModalOpen] = useState(false)
  const [isDuplicateOpen, setIsDuplicateOpen] = useState(false)
  const [companyUsers, setCompanyUsers] = useState<Array<{ id: string; name: string }>>([])
  const [useDefaultOwner, setUseDefaultOwner] = useState(false)
  const [defaultOwnerId, setDefaultOwnerId] = useState<string | null>(null)
  const [createOwnerId, setCreateOwnerId] = useState<string | null>(null)
  const [custodyTool, setCustodyTool] = useState<{ id: string; label: string; mode: 'report' | 'location' } | null>(null)
  const [sortMode, setSortMode] = useState<'number' | 'name' | 'created_at'>('number')
  const [newTool, setNewTool] = useState({
    number: '',
    name: '',
    description: '',
    location: '',
    estimated_cost: null as number | null,
    checklist: [] as Array<ChecklistItem | { item_name: string; required: boolean }>
  })
  const [defaultLocation, setDefaultLocation] = useState('')
  const [locationIsDefault, setLocationIsDefault] = useState(true)
  const [newChecklistItem, setNewChecklistItem] = useState({
    item_name: '',
    required: true
  })
  const [isAddingItem, setIsAddingItem] = useState(false)
  const [editingTool, setEditingTool] = useState<Tool | null>(null)


  const [currentPage, setCurrentPage] = useState(1)
  const itemsPerPage = 10
  const [newToolImages, setNewToolImages] = useState<Array<{ id: string; image_url: string }>>([])
  const [newToolImagesAdded, setNewToolImagesAdded] = useState<Array<{ id: string; image_url: string }>>([])
  // Photos taken during creation, before the tool row exists. Stored in the
  // bucket and attached to the tool once it's created (or cleaned up on cancel).
  const [pendingCreateImages, setPendingCreateImages] = useState<Array<{ filePath: string; publicUrl: string; previewUrl: string }>>([])
  const [uploadingCreateImage, setUploadingCreateImage] = useState(false)
  const [createImageError, setCreateImageError] = useState<string | null>(null)
  const [editToolImages, setEditToolImages] = useState<Array<{ id: string; image_url: string }>>([])
  const [editImagesToDelete, setEditImagesToDelete] = useState<Array<{ id: string; image_url: string }>>([])
  const [editImagesAdded, setEditImagesAdded] = useState<Array<{ id: string; image_url: string }>>([])
  const [toolsWithImages, setToolsWithImages] = useState<{ [toolId: string]: boolean }>({})
  const [editingChecklistItemId, setEditingChecklistItemId] = useState<string | null>(null)
  const [editingChecklistItem, setEditingChecklistItem] = useState<{
    item_name: string
    required: boolean
    tool_id: string
  }>({
    item_name: '',
    required: true,
    tool_id: ''
  })
  const [editChecklistLoading, setEditChecklistLoading] = useState(false)
  const [editChecklistError, setEditChecklistError] = useState<string | null>(null)
  const [deleteChecklistLoading] = useState(false)
  const [confirmingDeleteId, setConfirmingDeleteId] = useState<string | null>(null)
  const [deleteLoading, setDeleteLoading] = useState(false)
  const [deleteError, setDeleteError] = useState<string | null>(null)
  const [deleteTool, setDeleteTool] = useState<Tool | null>(null)
  const [isEditModalOpen, setIsEditModalOpen] = useState(false)
  const [editLoading] = useState(false)
  const [deleteModalOpen, setDeleteModalOpen] = useState(false)

  useEffect(() => {
    console.log('Tools component mounted')
    fetchTools()
    getMyCompanySettings()
      .then((settings) => {
        setDefaultLocation(settings?.default_location || '')
        const ownerOn = !!settings?.use_default_owner && !!settings?.default_owner_id
        setUseDefaultOwner(ownerOn)
        setDefaultOwnerId(ownerOn ? settings?.default_owner_id || null : null)
      })
      .catch(() => setDefaultLocation(''))

    // Subscribe to changes in tool_transactions
    const subscription = supabase
      .channel('tool_transactions_changes')
      .on(
        'postgres_changes',
        {
          event: '*',
          schema: 'public',
          table: 'tool_transactions'
        },
        () => {
          refreshToolsInBackground()
        }
      )
      .subscribe()

    const handleReconnectRefresh = () => {
      refreshToolsInBackground()
    }

    // Refresh data when the browser regains connectivity or focus
    window.addEventListener('online', handleReconnectRefresh)
    window.addEventListener('focus', handleReconnectRefresh)

    // Cleanup subscription on unmount
    return () => {
      window.removeEventListener('online', handleReconnectRefresh)
      window.removeEventListener('focus', handleReconnectRefresh)
      subscription.unsubscribe()
    }
  }, [])

  useEffect(() => {
    async function checkImages() {
      // Run all fetches in parallel for speed
      const entries = await Promise.all(tools.map(async (tool) => {
        const imgs = await fetchToolImages(tool.id);
        return [tool.id, imgs.length > 0] as [string, boolean];
      }));
      setToolsWithImages(Object.fromEntries(entries));
    }
    if (tools.length > 0) checkImages();
  }, [tools]);

  function setSearchTerm(value: string) {
    setSearchParams((prev) => {
      const next = new URLSearchParams(prev)
      if (value) next.set('q', value)
      else next.delete('q')
      return next
    }, { replace: true })
  }

  function withLocationOverrides(list: Tool[]): Tool[] {
    const overrides = locationOverridesRef.current
    if (overrides.size === 0) return list
    return list.map((tool) => {
      const override = overrides.get(tool.id)
      if (!override) return tool
      const current = tool.latest_transaction?.[0]
      if ((current?.location || '') === override.location) {
        overrides.delete(tool.id)
        return tool
      }
      return {
        ...tool,
        latest_transaction: [{
          location: override.location,
          stored_at: override.storedAt,
          timestamp: current?.timestamp || new Date().toISOString(),
        }],
      }
    })
  }

  function applyLocationUpdate(toolId: string, location: string, storedAt: string) {
    locationOverridesRef.current.set(toolId, { location, storedAt })
    const patch = (tool: Tool): Tool => {
      if (tool.id !== toolId) return tool
      return {
        ...tool,
        latest_transaction: [{
          location,
          stored_at: storedAt,
          timestamp: new Date().toISOString(),
        }],
      }
    }
    setTools((prev) => prev.map(patch))
    setRemoteSearchResults((prev) => (prev ? prev.map(patch) : prev))
  }

  async function refreshActiveSearch() {
    const term = searchTermRef.current.trim()
    if (!term) return
    const requestId = ++searchRequestRef.current
    try {
      const results = await searchTools({ q: term, limit: 100, scope: 'global' })
      if (requestId !== searchRequestRef.current) return
      if (searchTermRef.current.trim() !== term) return
      setRemoteSearchResults(withLocationOverrides(mapSearchResults(results)))
    } catch (err) {
      console.error('Remote tool search failed', err)
    } finally {
      if (requestId === searchRequestRef.current) setSearchingRemote(false)
    }
  }

  function refreshToolsInBackground() {
    void fetchTools({ silent: true })
    void refreshActiveSearch()
  }

  async function fetchTools(options?: { silent?: boolean }) {
    const silent = options?.silent === true
    const requestId = ++toolsFetchRef.current
    try {
      if (!silent) {
        setLoading(true)
        setError(null)
      }
      console.log('Fetching tools...')
      
      // Browse list matches global search: hide tools opted out via group / flag
      const { data: toolsData, error: toolsError } = await supabase
        .from('tools')
        .select('*')
        .eq('is_deleted', false)
        .eq('include_in_global_search', true)
        .order('number_numeric', { ascending: true })

      if (toolsError) throw toolsError

      // Get users data separately to avoid foreign key cache issues
      const { data: usersData, error: usersError } = await supabase
        .from('users')
        .select('id, name')

      if (usersError) throw usersError

      const sortedUsers = (usersData || [])
        .slice()
        .sort((a, b) => a.name.localeCompare(b.name))
      setCompanyUsers(sortedUsers)

      // Create a map of users for quick lookup
      const usersMap = new Map(sortedUsers.map(user => [user.id, user]))

      // Then get the latest transaction for each tool
      const { data: transactionsData, error: transactionsError } = await supabase
        .from('tool_transactions')
        .select('tool_id, location, stored_at, timestamp')
        .order('timestamp', { ascending: false })

      if (transactionsError) throw transactionsError

      // Create a map of the latest transaction for each tool
      const latestTransactions = new Map()
      transactionsData?.forEach(transaction => {
        if (!latestTransactions.has(transaction.tool_id)) {
          latestTransactions.set(transaction.tool_id, transaction)
        }
      })

      // Combine the data
      let toolsWithTransactions = toolsData?.map(tool => ({
        ...tool,
        owner: tool.current_owner ? usersMap.get(tool.current_owner) : null,
        latest_transaction: latestTransactions.get(tool.id) ? [latestTransactions.get(tool.id)] : []
      })) || []

      // Ensure numeric sort by tool number
      toolsWithTransactions.sort((a, b) => {
        const an = parseInt(String(a.number), 10)
        const bn = parseInt(String(b.number), 10)
        if (Number.isNaN(an) && Number.isNaN(bn)) return String(a.number).localeCompare(String(b.number))
        if (Number.isNaN(an)) return 1
        if (Number.isNaN(bn)) return -1
        return an - bn
      })

      if (requestId !== toolsFetchRef.current) return
      setTools(withLocationOverrides(toolsWithTransactions))
      console.log('Tools state updated:', toolsWithTransactions)
    } catch (error: any) {
      console.error('Error fetching tools:', error)
      if (requestId === toolsFetchRef.current && !silent) setError(error.message)
    } finally {
      if (requestId === toolsFetchRef.current) setLoading(false)
    }
  }

  async function fetchChecklist(toolId: string) {
    try {
      setLoadingChecklist(true)
      const { data, error } = await supabase
        .from('tool_checklists')
        .select('*')
        .eq('tool_id', toolId)
        .order('item_name', { ascending: true })

      if (error) throw error
      setChecklistItems(data || [])
    } catch (error: any) {
      setError(error.message)
    } finally {
      setLoadingChecklist(false)
    }
  }



  async function handleCreateTool() {
    try {
      const baseChecklist = newTool.checklist ? [...newTool.checklist] : []
      const hasOverall = baseChecklist.some(
        (it) => it.item_name.trim().toLowerCase() === 'overall tool condition'
      )
      const checklistToSend = hasOverall
        ? baseChecklist
        : [...baseChecklist, { item_name: 'Overall Tool Condition', required: true }]

      const response = await fetch(
        `${import.meta.env.VITE_SUPABASE_URL}/functions/v1/create-tool`,
        {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'Authorization': `Bearer ${(await supabase.auth.getSession()).data.session?.access_token}`
          },
          body: JSON.stringify({
            ...newTool,
            location: newTool.location.trim(),
            checklist: checklistToSend,
            owner_id: createOwnerId,
            owner_specified: true,
          })
        }
      )
      const data = await response.json()
      if (!response.ok) {
        throw new Error(data.error || 'Failed to create tool')
      }

      // Attach any photos that were uploaded during creation now that the tool
      // (and its company_id) exist.
      const createdToolId = data.id || data.tool?.id
      const createdCompanyId = data.tool?.company_id
      if (createdToolId && createdCompanyId && pendingCreateImages.length > 0) {
        for (const img of pendingCreateImages) {
          if (!img.publicUrl) continue
          await insertToolImageRecord(createdToolId, createdCompanyId, img.publicUrl, img.filePath)
        }
      }

      for (const img of pendingCreateImages) {
        URL.revokeObjectURL(img.previewUrl)
      }

      setNewTool({
        number: '',
        name: '',
        description: '',
        location: '',
        estimated_cost: null,
        checklist: []
      });
      setLocationIsDefault(true);
      setCreateOwnerId(useDefaultOwner ? defaultOwnerId : null);
      setNewToolImages([]);
      setNewToolImagesAdded([]);
      setPendingCreateImages([]);
      setCreateImageError(null);
      setIsCreateModalOpen(false)
      setSortMode('created_at')
      setCurrentPage(1)
      fetchTools();
    } catch (error: any) {
      setError(error.message || 'An unexpected error occurred')
    }
  }

  const handleCreateImageUpload = async (event: React.ChangeEvent<HTMLInputElement>) => {
    const files = Array.from(event.target.files || [])
    // Reset the input so the same file can be re-picked later if needed.
    event.target.value = ''
    if (files.length === 0) return

    setCreateImageError(null)
    setUploadingCreateImage(true)
    try {
      for (const file of files) {
        if (!file.type.startsWith('image/')) {
          setCreateImageError('Please choose an image file.')
          continue
        }
        if (file.size > MAX_ORIGINAL_BYTES) {
          setCreateImageError('Image must be less than 25MB.')
          continue
        }

        const previewUrl = URL.createObjectURL(file)
        const localId = `local-${crypto.randomUUID()}`
        setPendingCreateImages((prev) => [...prev, { filePath: localId, publicUrl: '', previewUrl }])

        const uploaded = await uploadToolImageToStorage(file)
        if (!uploaded) {
          URL.revokeObjectURL(previewUrl)
          setPendingCreateImages((prev) => prev.filter((img) => img.filePath !== localId))
          setCreateImageError('Failed to upload image. Please try again.')
          continue
        }
        setPendingCreateImages((prev) => {
          if (!prev.some((img) => img.filePath === localId)) {
            URL.revokeObjectURL(previewUrl)
            void removeStorageObject(uploaded.filePath)
            return prev
          }
          return prev.map((img) => (img.filePath === localId ? { ...uploaded, previewUrl } : img))
        })
      }
    } finally {
      setUploadingCreateImage(false)
    }
  }

  const handleRemoveCreateImage = async (filePath: string, previewUrl?: string) => {
    if (previewUrl) URL.revokeObjectURL(previewUrl)
    if (!filePath.startsWith('local-')) {
      await removeStorageObject(filePath)
    }
    setPendingCreateImages((prev) => prev.filter((img) => img.filePath !== filePath))
  }





  async function handleAddChecklistItem(e: React.FormEvent) {
    e.preventDefault(); // Prevent default form submission
    if (!selectedTool || !newChecklistItem.item_name.trim()) return;

    try {
      setIsAddingItem(true);
      const session = await supabase.auth.getSession();
      console.log('Current session:', session);
      console.log('Access token:', session.data.session?.access_token);
      console.log('User ID:', session.data.session?.user.id);

      if (!session.data.session?.access_token) {
        throw new Error('No access token found. Please log in again.');
      }

      const response = await fetch(
        `${import.meta.env.VITE_SUPABASE_URL}/functions/v1/add-checklist-item`,
        {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'Authorization': `Bearer ${session.data.session.access_token}`
          },
          body: JSON.stringify({
            tool_id: selectedTool.id,
            item_name: newChecklistItem.item_name,
            required: newChecklistItem.required
          })
        }
      );

      const data = await response.json();
      console.log('Response data:', data);

      if (!response.ok) {
        throw new Error(data.error || 'Failed to add checklist item');
      }

      // Reset form but keep modal open
      setNewChecklistItem({ item_name: '', required: true });
      await fetchChecklist(selectedTool.id);
    } catch (error: any) {
      console.error('Error adding checklist item:', error);
      setError(error.message);
    } finally {
      setIsAddingItem(false);
    }
  }

  const handleEditTool = (tool: Tool) => {
    setEditingTool(tool)
    setSelectedTool(tool)
    setEditToolImages([])
    setEditImagesToDelete([])
    setEditImagesAdded([])
    setEditAliases([])
    setNewAliasText('')
    setShowKeywords(false)
    fetchToolImages(tool.id).then(setEditToolImages)
    fetchChecklist(tool.id)
    setAliasesLoading(true)
    listToolSearchAliases(tool.id)
      .then(setEditAliases)
      .catch((err) => console.error('Failed to load keywords', err))
      .finally(() => setAliasesLoading(false))
    setIsEditModalOpen(true)
  }

  const handleSaveEdit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!editingTool) return;
    try {
      setEditChecklistLoading(true)
      setEditChecklistError(null)
      // Actually delete staged images
      for (const img of editImagesToDelete) {
        await deleteToolImageRecord(img.id, img.image_url);
      }
      // Clear added images tracker (they are now kept)
      setEditImagesAdded([]);
      const response = await fetch(
        `${import.meta.env.VITE_SUPABASE_URL}/functions/v1/edit-tool`,
        {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'Authorization': `Bearer ${(await supabase.auth.getSession()).data.session?.access_token}`
          },
          body: JSON.stringify(editingTool)
        }
      );
      const data = await response.json();
      if (!response.ok) {
        alert(data.error || 'Failed to update tool');
        return;
      }
      if (typeof editingTool.include_in_global_search === 'boolean') {
        await setToolIncludeInGlobalSearch(editingTool.id, editingTool.include_in_global_search)
      }
      setIsEditModalOpen(false);
      setEditingTool(null);
      setSelectedTool(null);
      setChecklistItems([]);
      setEditImagesToDelete([]);
      setEditImagesAdded([]);
      setEditAliases([]);
      setShowKeywords(false);
      fetchTools();
    } catch (error: any) {
      alert(error.message || 'An unexpected error occurred');
    } finally {
      setEditChecklistLoading(false)
    }
  };

  const handleEditModalClose = async () => {
    // Delete all newly added images
    for (const img of editImagesAdded) {
      await deleteToolImageRecord(img.id, img.image_url);
    }
    setIsEditModalOpen(false);
    setEditingTool(null);
    setSelectedTool(null);
    setChecklistItems([]);
    setEditImagesToDelete([]);
    setEditImagesAdded([]);
    setEditAliases([]);
    setShowKeywords(false);
    setIsAddingItem(false);
    setNewChecklistItem({ item_name: '', required: true });
  };





  const resetNewTool = async () => {
    // Delete all uploaded images for this new tool (not yet saved in DB)
    for (const img of newToolImages) {
      await deleteToolImageRecord(img.id, img.image_url);
    }
    // Also delete staged new images
    for (const img of newToolImagesAdded) {
      await deleteToolImageRecord(img.id, img.image_url);
    }
    // Clean up any photos uploaded during this (cancelled) creation.
    for (const img of pendingCreateImages) {
      URL.revokeObjectURL(img.previewUrl)
      if (img.filePath && !img.filePath.startsWith('local-')) {
        await removeStorageObject(img.filePath);
      }
    }
    setNewTool({
      number: '',
      name: '',
      description: '',
      location: '',
      estimated_cost: null,
      checklist: []
    });
    setLocationIsDefault(true);
    setCreateOwnerId(useDefaultOwner ? defaultOwnerId : null);
    setNewToolImages([]);
    setNewToolImagesAdded([]);
    setPendingCreateImages([]);
    setCreateImageError(null);
  };

  const handleDeleteTool = async () => {
    if (!deleteTool) return

    try {
      setDeleteLoading(true)
      setDeleteError(null)

      const { error } = await supabase
        .rpc('delete_tool', {
          p_tool_id: deleteTool.id
        })

      if (error) throw error

      setDeleteModalOpen(false)
      fetchTools() // Refresh the tools list
    } catch (error: any) {
      console.error('Error deleting tool:', error)
      setDeleteError(error.message || 'Failed to delete tool')
    } finally {
      setDeleteLoading(false)
    }
  }







  const handleEditChecklistOpen = (item: ChecklistItem) => {
    setEditingChecklistItemId(item.id)
    setEditingChecklistItem({
      item_name: item.item_name,
      required: item.required,
      tool_id: item.tool_id
    })
  }



  async function handleEditChecklistSave() {
    setEditChecklistLoading(true)
    setEditChecklistError(null)
    try {
      const { data: { session } } = await supabase.auth.getSession()
      if (!session) {
        setEditChecklistError('You must be logged in to edit checklist items')
        setEditChecklistLoading(false)
        return
      }
      const res = await fetch(`${import.meta.env.VITE_SUPABASE_URL}/functions/v1/edit-checklist-item`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${session.access_token}`
        },
        body: JSON.stringify({
          id: editingChecklistItemId,
          item_name: editingChecklistItem.item_name,
          required: editingChecklistItem.required
        })
      })
      const result = await res.json()
      if (!res.ok || result.error) {
        setEditChecklistError(result.error || 'Failed to update checklist item')
        setEditChecklistLoading(false)
        return
      }
      setEditingChecklistItemId(null)
      setEditingChecklistItem({
        item_name: '',
        required: true,
        tool_id: ''
      })
      await fetchChecklist(editingChecklistItem.tool_id)
    } catch (err: any) {
      setEditChecklistError(err.message || 'Failed to update checklist item')
    } finally {
      setEditChecklistLoading(false)
    }
  }

  const handleDeleteChecklistItem = async (itemId: string) => {
    try {
      setLoadingChecklist(true)
      const { error } = await supabase
        .from('tool_checklists')
        .delete()
        .eq('id', itemId)

      if (error) throw error

      // Refresh the checklist items
      await fetchChecklist(selectedTool!.id)
    } catch (error) {
      console.error('Error deleting checklist item:', error)
    } finally {
      setLoadingChecklist(false)
    }
  }

  function handleDeleteChecklistConfirm(item: ChecklistItem) {
    setConfirmingDeleteId(item.id)
  }

  function handleDeleteChecklistCancel() {
    setConfirmingDeleteId(null)
  }







  // Add pagination function
  useEffect(() => {
    const term = searchTerm.trim()
    if (!term) {
      setRemoteSearchResults(null)
      setSearchingRemote(false)
      return
    }

    let cancelled = false
    setSearchingRemote(true)
    const requestId = ++searchRequestRef.current
    const handle = setTimeout(async () => {
      try {
        const results = await searchTools({ q: term, limit: 100, scope: 'global' })
        if (cancelled || requestId !== searchRequestRef.current) return
        setRemoteSearchResults(withLocationOverrides(mapSearchResults(results)))
      } catch (err: any) {
        console.error('Remote tool search failed', err)
        if (!cancelled && requestId === searchRequestRef.current) setRemoteSearchResults([])
      } finally {
        if (!cancelled && requestId === searchRequestRef.current) setSearchingRemote(false)
      }
    }, 300)

    return () => {
      cancelled = true
      clearTimeout(handle)
    }
  }, [searchTerm])

  const filteredTools = useMemo(() => {
    if (searchTerm.trim()) {
      return remoteSearchResults ?? []
    }
    return tools
  }, [tools, searchTerm, remoteSearchResults])

  const sortedTools = useMemo(() => {
    // While searching, keep server relevance order (do not re-sort by number/name).
    if (searchTerm.trim()) {
      // Prefer match_rank when present; otherwise keep API order as returned.
      const hasRanks = filteredTools.some((t) => (t.match_rank ?? 0) > 0)
      if (!hasRanks) return filteredTools
      return filteredTools
        .map((t, i) => ({ t, i }))
        .sort((a, b) => {
          const ar = a.t.match_rank ?? 0
          const br = b.t.match_rank ?? 0
          if (br !== ar) return br - ar
          return a.i - b.i
        })
        .map(({ t }) => t)
    }

    return [...filteredTools].sort((a, b) => {
      if (sortMode === 'number') {
        const an = parseInt(String(a.number), 10)
        const bn = parseInt(String(b.number), 10)
        if (Number.isNaN(an) && Number.isNaN(bn)) return String(a.number).localeCompare(String(b.number))
        if (Number.isNaN(an)) return 1
        if (Number.isNaN(bn)) return -1
        return an - bn
      }
      if (sortMode === 'created_at') {
        const at = a.created_at ? new Date(a.created_at).getTime() : 0
        const bt = b.created_at ? new Date(b.created_at).getTime() : 0
        // Newest first
        if (bt !== at) return bt - at
        const an = parseInt(String(a.number), 10)
        const bn = parseInt(String(b.number), 10)
        if (Number.isNaN(an) && Number.isNaN(bn)) return String(a.number).localeCompare(String(b.number))
        if (Number.isNaN(an)) return 1
        if (Number.isNaN(bn)) return -1
        return an - bn
      }
      const nameCompare = (a.name || '').localeCompare(b.name || '', undefined, { sensitivity: 'base' })
      if (nameCompare !== 0) return nameCompare
      const an = parseInt(String(a.number), 10)
      const bn = parseInt(String(b.number), 10)
      if (Number.isNaN(an) && Number.isNaN(bn)) return String(a.number).localeCompare(String(b.number))
      if (Number.isNaN(an)) return 1
      if (Number.isNaN(bn)) return -1
      return an - bn
    })
  }, [filteredTools, sortMode, searchTerm])

  const totalPages = useMemo(
    () => Math.max(Math.ceil(sortedTools.length / itemsPerPage), 1),
    [sortedTools.length]
  )

  useEffect(() => {
    if (currentPage > totalPages) {
      setCurrentPage(totalPages)
    }
  }, [currentPage, totalPages])

  const paginationRange = useMemo<(number | string)[]>(() => {
    const siblingCount = 1
    const totalPageNumbers = siblingCount * 2 + 5
    if (totalPages <= totalPageNumbers) {
      return Array.from({ length: totalPages }, (_, i) => i + 1)
    }
    const leftSibling = Math.max(currentPage - siblingCount, 1)
    const rightSibling = Math.min(currentPage + siblingCount, totalPages)
    const showLeftEllipsis = leftSibling > 2
    const showRightEllipsis = rightSibling < totalPages - 1
    if (!showLeftEllipsis && showRightEllipsis) {
      const leftRange = Array.from({ length: 4 }, (_, i) => i + 1)
      return [...leftRange, '…', totalPages]
    }
    if (showLeftEllipsis && !showRightEllipsis) {
      const rightRange = Array.from({ length: 4 }, (_, i) => totalPages - 3 + i)
      return [1, '…', ...rightRange]
    }
    const middleRange = Array.from({ length: rightSibling - leftSibling + 1 }, (_, i) => leftSibling + i)
    return [1, '…', ...middleRange, '…', totalPages]
  }, [currentPage, totalPages])

  const handleToolsPageJump = () => {
    const input = window.prompt(`Go to page (1-${totalPages})`)
    if (!input) return
    const parsed = parseInt(input, 10)
    if (Number.isNaN(parsed)) return
    const clamped = Math.min(Math.max(1, parsed), totalPages)
    setCurrentPage(clamped)
  }

  const getPaginatedTools = () => {
    const startIndex = (currentPage - 1) * itemsPerPage
    const endIndex = startIndex + itemsPerPage
    return sortedTools.slice(startIndex, endIndex)
  }


  // Ensure default checklist item present when opening create modal
  const openCreateModal = () => {
    setNewTool(prev => {
      const existing = prev.checklist || []
      const hasOverall = existing.some(
        (it) => it.item_name.trim().toLowerCase() === 'overall tool condition'
      )
      const withChecklist = hasOverall
        ? existing
        : [...existing, { item_name: 'Overall Tool Condition', required: true }]
      return { ...prev, checklist: withChecklist, location: defaultLocation }
    })
    setLocationIsDefault(!!defaultLocation)
    setCreateOwnerId(useDefaultOwner ? defaultOwnerId : null)
    setIsCreateModalOpen(true)
  }

  return (
    <div className="container mx-auto px-2 md:px-4 py-4 md:py-8">
      {loading ? (
        <div className="flex justify-center items-center h-64">
          <div className="animate-spin rounded-full h-12 w-12 border-b-2 border-blue-500"></div>
        </div>
      ) : (
        <>
          <div className="flex flex-col sm:flex-row sm:justify-between sm:items-center mb-6 gap-4">
            <h1 className="text-xl md:text-2xl font-bold text-gray-900">Tools</h1>
            <div className="flex flex-wrap items-center gap-3">
              <div className="flex items-center gap-2">
                <span className="text-sm text-gray-600">Sort by:</span>
                <div className="inline-flex rounded-md shadow-sm overflow-hidden border border-gray-200">
                  {searchTerm.trim() ? (
                    <span className="px-3 py-1 text-sm font-medium bg-blue-600 text-white">
                      Relevance
                    </span>
                  ) : (
                    <>
                  <button
                    type="button"
                    onClick={() => { setSortMode('number'); setCurrentPage(1); }}
                    className={`px-3 py-1 text-sm font-medium ${
                      sortMode === 'number'
                        ? 'bg-blue-600 text-white'
                        : 'bg-white text-gray-700 hover:bg-gray-50'
                    }`}
                  >
                    Number
                  </button>
                  <button
                    type="button"
                    onClick={() => { setSortMode('name'); setCurrentPage(1); }}
                    className={`px-3 py-1 text-sm font-medium border-l border-gray-200 ${
                      sortMode === 'name'
                        ? 'bg-blue-600 text-white'
                        : 'bg-white text-gray-700 hover:bg-gray-50'
                    }`}
                  >
                    Name
                  </button>
                  <button
                    type="button"
                    onClick={() => { setSortMode('created_at'); setCurrentPage(1); }}
                    className={`px-3 py-1 text-sm font-medium border-l border-gray-200 ${
                      sortMode === 'created_at'
                        ? 'bg-blue-600 text-white'
                        : 'bg-white text-gray-700 hover:bg-gray-50'
                    }`}
                  >
                    Newest
                  </button>
                    </>
                  )}
                </div>
              </div>
              <button
                onClick={() => setIsDuplicateOpen(true)}
                className="border border-blue-600 text-blue-700 px-4 py-2 rounded-lg hover:bg-blue-50 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:ring-offset-2 text-sm md:text-base"
              >
                Duplicate Tool
              </button>
              <button
                onClick={openCreateModal}
                className="bg-blue-600 text-white px-4 py-2 rounded-lg hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:ring-offset-2 text-sm md:text-base"
              >
                Add Tool
              </button>
            </div>
          </div>

          {/* Search Bar */}
          <div className="mb-6">
            <input
              type="text"
              placeholder="Search tools..."
              value={searchTerm}
              onChange={(e) => setSearchTerm(e.target.value)}
              className="w-full px-4 py-2 border border-gray-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-transparent"
            />
            {searchingRemote && (
              <p className="text-xs text-gray-500 mt-1">Searching…</p>
            )}
          </div>

          {error && (
            <div className="bg-red-50 border border-red-200 text-red-600 px-4 py-3 rounded-lg mb-4">
              {error}
            </div>
          )}

          {/* Desktop Table View */}
          <div className="hidden md:block bg-white shadow rounded-lg overflow-hidden">
            <div className="overflow-x-auto">
              <table className="min-w-full divide-y divide-gray-200">
                <thead className="bg-gray-50">
                  <tr>
                    <th className="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Number</th>
                    <th className="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Name</th>
                    <th className="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Description</th>
                    <th className="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Current Owner</th>
                    <th className="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Location</th>
                    <th className="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Image</th>
                    <th className="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Actions</th>
                  </tr>
                </thead>
                <tbody className="bg-white divide-y divide-gray-200">
                  {getPaginatedTools().map((tool) => (
                    <tr key={tool.id}>
                      <td className="px-6 py-4 whitespace-nowrap text-sm text-gray-900">{tool.number}</td>
                      <td className="px-6 py-4 text-sm text-gray-900 max-w-[16rem] break-words whitespace-normal">
                        {tool.name}
                      </td>
                      <td className="px-6 py-4 text-sm text-gray-900 max-w-[20rem] break-words whitespace-normal">
                        {tool.description}
                      </td>
                      <td className="px-6 py-4 whitespace-nowrap text-sm text-gray-900">
                        {tool.owner?.name || (tool.deleted_owner_name ? `${tool.deleted_owner_name} (removed)` : 'None')}
                      </td>
                      <td className="px-6 py-4 whitespace-nowrap text-sm text-gray-900">
                        {tool.latest_transaction && tool.latest_transaction.length > 0 
                          ? tool.latest_transaction[0].location 
                          : 'No Location'}
                      </td>
                      <td className="px-6 py-4 whitespace-nowrap text-sm text-gray-900">
                        {toolsWithImages[tool.id] === undefined ? (
                          <span className="text-gray-500">Loading image…</span>
                        ) : toolsWithImages[tool.id] ? (
                          <ToolImageGallery toolId={tool.id} />
                        ) : (
                          <button
                            onClick={() => handleEditTool(tool)}
                            className="text-blue-600 hover:text-blue-800 underline"
                          >
                            Upload Image
                          </button>
                        )}
                      </td>
                      <td className="px-6 py-4 text-sm font-medium">
                        <div className="flex flex-wrap gap-x-3 gap-y-1">
                          <button
                            onClick={() => handleEditTool(tool)}
                            className="text-blue-600 hover:text-blue-900"
                          >
                            Edit
                          </button>
                          <button
                            onClick={() => setCustodyTool({ id: tool.id, label: `#${tool.number} ${tool.name}`, mode: 'report' })}
                            className="text-amber-700 hover:text-amber-900"
                          >
                            Report
                          </button>
                          <button
                            onClick={() => setCustodyTool({ id: tool.id, label: `#${tool.number} ${tool.name}`, mode: 'location' })}
                            className="text-blue-600 hover:text-blue-900"
                          >
                            Location
                          </button>
                          <button
                            onClick={() => {
                              setDeleteTool(tool)
                              setDeleteModalOpen(true)
                            }}
                            className="text-red-600 hover:text-red-900"
                          >
                            Delete
                          </button>
                        </div>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>

          {/* Mobile Card View */}
          <div className="md:hidden space-y-4">
            {getPaginatedTools().map((tool) => (
              <div key={tool.id} className="bg-white shadow rounded-lg p-4 border border-gray-200">
                <div className="flex justify-between items-start mb-3">
                  <div>
                    <h3 className="font-semibold text-lg text-gray-900">{tool.name}</h3>
                    <p className="text-sm text-gray-500">#{tool.number}</p>
                  </div>
                  <div className="flex flex-wrap gap-2">
                    <button
                      onClick={() => handleEditTool(tool)}
                      className="text-blue-600 hover:text-blue-900 text-sm font-medium"
                    >
                      Edit
                    </button>
                    <button
                      onClick={() => setCustodyTool({ id: tool.id, label: `#${tool.number} ${tool.name}`, mode: 'report' })}
                      className="text-amber-700 hover:text-amber-900 text-sm font-medium"
                    >
                      Report
                    </button>
                    <button
                      onClick={() => setCustodyTool({ id: tool.id, label: `#${tool.number} ${tool.name}`, mode: 'location' })}
                      className="text-blue-600 hover:text-blue-900 text-sm font-medium"
                    >
                      Location
                    </button>
                    <button
                      onClick={() => {
                        setDeleteTool(tool)
                        setDeleteModalOpen(true)
                      }}
                      className="text-red-600 hover:text-red-900 text-sm font-medium"
                    >
                      Delete
                    </button>
                  </div>
                </div>
                
                <div className="space-y-2 text-sm">
                  <p className="text-gray-700">{tool.description}</p>
                  
                  <div className="flex justify-between">
                    <span className="text-gray-500">Owner:</span>
                    <span className="text-gray-900">{tool.owner?.name || (tool.deleted_owner_name ? `${tool.deleted_owner_name} (removed)` : 'None')}</span>
                  </div>
                  
                  <div className="flex justify-between">
                    <span className="text-gray-500">Location:</span>
                    <span className="text-gray-900">
                      {tool.latest_transaction && tool.latest_transaction.length > 0 
                        ? tool.latest_transaction[0].location 
                        : 'No Location'}
                    </span>
                  </div>
                  
                  <div className="flex justify-between items-center">
                    <span className="text-gray-500">Image:</span>
                    <div>
                      {toolsWithImages[tool.id] === undefined ? (
                        <span className="text-gray-500">Loading image…</span>
                      ) : toolsWithImages[tool.id] ? (
                        <ToolImageGallery toolId={tool.id} />
                      ) : (
                        <button
                          onClick={() => handleEditTool(tool)}
                          className="text-blue-600 hover:text-blue-800 underline text-sm"
                        >
                          Upload Image
                        </button>
                      )}
                    </div>
                  </div>
                </div>
              </div>
            ))}
          </div>

          {/* Pagination */}
          <div className="bg-white px-4 py-3 flex items-center justify-between border-t border-gray-200 sm:px-6 mt-4 rounded-lg shadow md:shadow-none">
            <div className="flex-1 flex justify-between sm:hidden">
              <button
                onClick={() => setCurrentPage(prev => Math.max(prev - 1, 1))}
                disabled={currentPage === 1}
                className="relative inline-flex items-center px-4 py-2 border border-gray-300 text-sm font-medium rounded-md text-gray-700 bg-white hover:bg-gray-50 disabled:opacity-50"
              >
                Previous
              </button>
              <button
                onClick={() => setCurrentPage(prev => Math.min(prev + 1, totalPages))}
                disabled={currentPage === totalPages}
                className="ml-3 relative inline-flex items-center px-4 py-2 border border-gray-300 text-sm font-medium rounded-md text-gray-700 bg-white hover:bg-gray-50 disabled:opacity-50"
              >
                Next
              </button>
            </div>
            <div className="hidden sm:flex-1 sm:flex sm:items-center sm:justify-between">
              <div>
                <p className="text-sm text-gray-700">
                  Showing <span className="font-medium">{(currentPage - 1) * itemsPerPage + 1}</span> to{' '}
                  <span className="font-medium">
                    {Math.min(currentPage * itemsPerPage, sortedTools.length)}
                  </span>{' '}
                  of <span className="font-medium">{sortedTools.length}</span> tools
                </p>
              </div>
              <div>
                <nav className="relative z-0 inline-flex rounded-md shadow-sm -space-x-px" aria-label="Pagination">
                  <button
                    onClick={() => setCurrentPage(prev => Math.max(prev - 1, 1))}
                    disabled={currentPage === 1}
                    className="relative inline-flex items-center px-2 py-2 rounded-l-md border border-gray-300 bg-white text-sm font-medium text-gray-500 hover:bg-gray-50 disabled:opacity-50"
                  >
                    Previous
                  </button>
                  {paginationRange.map((item, idx) =>
                    item === '…' ? (
                      <button
                        key={`ellipsis-${idx}`}
                        type="button"
                        onClick={handleToolsPageJump}
                        className="relative inline-flex items-center px-4 py-2 border border-gray-300 bg-white text-sm font-medium text-gray-500 hover:bg-gray-50"
                        title="Jump to page"
                      >
                        …
                      </button>
                    ) : (
                      <button
                        key={item}
                        onClick={() => setCurrentPage(Number(item))}
                        className={`relative inline-flex items-center px-4 py-2 border text-sm font-medium ${
                          currentPage === item
                            ? 'z-10 bg-blue-50 border-blue-500 text-blue-600'
                            : 'bg-white border-gray-300 text-gray-500 hover:bg-gray-50'
                        }`}
                      >
                        {item}
                      </button>
                    )
                  )}
                  <button
                    onClick={() => setCurrentPage(prev => Math.min(prev + 1, totalPages))}
                    disabled={currentPage === totalPages}
                    className="relative inline-flex items-center px-2 py-2 rounded-r-md border border-gray-300 bg-white text-sm font-medium text-gray-500 hover:bg-gray-50 disabled:opacity-50"
                  >
                    Next
                  </button>
                </nav>
              </div>
            </div>
          </div>
        </>
      )}

      {/* Add Tool Modal */}
      {isCreateModalOpen && (
        <div className="admin-sheet-overlay">
          <div className="bg-white rounded-lg shadow-lg w-full max-w-2xl relative max-h-[90vh] admin-sheet-panel flex flex-col">
            <div className="p-4 md:p-8 border-b">
              <button
                className="absolute top-4 right-4 text-gray-400 hover:text-gray-700 text-2xl"
                onClick={async () => { setIsCreateModalOpen(false); await resetNewTool(); }}
                aria-label="Close"
              >
                ×
              </button>
              <h3 className="text-xl md:text-2xl font-semibold">Add New Tool</h3>
            </div>
            <div className="flex-1 overflow-y-auto p-4 md:p-8">
              <form onSubmit={handleCreateTool} className="space-y-4 md:space-y-5">
                <div>
                  <label className="block font-medium mb-2 text-base md:text-lg">Tool Number</label>
                  <input
                    type="text"
                    value={newTool.number}
                    onChange={(e) => setNewTool(prev => ({ ...prev, number: e.target.value }))}
                    required
                    placeholder="Enter tool number"
                    className="w-full border rounded-lg px-3 md:px-5 py-2 md:py-3 text-base md:text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                  />
                </div>

                <div>
                  <label className="block font-medium mb-2 text-base md:text-lg">Name</label>
                  <input
                    type="text"
                    value={newTool.name}
                    onChange={(e) => setNewTool(prev => ({ ...prev, name: e.target.value }))}
                    required
                    placeholder="Enter tool name"
                    className="w-full border rounded-lg px-3 md:px-5 py-2 md:py-3 text-base md:text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                  />
                </div>

                <div>
                  <label className="block font-medium mb-2 text-base md:text-lg">Description</label>
                  <textarea
                    value={newTool.description}
                    onChange={(e) => setNewTool(prev => ({ ...prev, description: e.target.value }))}
                    placeholder="Enter tool description (optional)"
                    className="w-full border rounded-lg px-3 md:px-5 py-2 md:py-3 text-base md:text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                    rows={3}
                  />
                </div>

                <div>
                  <label className="block font-medium mb-2 text-base md:text-lg">
                    Location
                    {locationIsDefault && newTool.location && (
                      <span className="ml-2 text-sm font-normal text-gray-400">(default)</span>
                    )}
                  </label>
                  <input
                    type="text"
                    value={newTool.location}
                    onChange={(e) => {
                      setLocationIsDefault(false)
                      setNewTool(prev => ({ ...prev, location: e.target.value }))
                    }}
                    onFocus={() => setLocationIsDefault(false)}
                    placeholder="Enter tool location"
                    className="w-full border rounded-lg px-3 md:px-5 py-2 md:py-3 text-base md:text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                  />
                  <p className="text-xs text-gray-500 mt-1">
                    Pre-filled with your company's default location. Edit or clear it to set something else.
                  </p>
                </div>

                <div>
                  <label className="block font-medium mb-2 text-base md:text-lg">
                    Assign tool to
                    {useDefaultOwner && createOwnerId && createOwnerId === defaultOwnerId && (
                      <span className="ml-2 text-sm font-normal text-gray-400">(default owner)</span>
                    )}
                  </label>
                  <UserPicker
                    users={companyUsers}
                    value={createOwnerId}
                    onChange={setCreateOwnerId}
                    placeholder="Unassigned"
                    inputClassName="w-full border rounded-lg px-3 md:px-5 py-2 md:py-3 text-base md:text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                  />
                  <p className="text-xs text-gray-500 mt-1">
                    Pre-filled with your company's default owner. Search to assign someone else, or choose Unassigned.
                  </p>
                </div>

                {features.toolCostingEnabled && (
                <div>
                  <label className="block font-medium mb-2 text-base md:text-lg">Estimated Cost (optional)</label>
                  <div className="relative">
                    <span className="absolute left-3 md:left-5 top-1/2 -translate-y-1/2 text-gray-500 text-base md:text-lg">$</span>
                    <input
                      type="number"
                      min="0"
                      step="1"
                      value={newTool.estimated_cost ?? ''}
                      onChange={(e) => {
                        const val = e.target.value
                        setNewTool(prev => ({ ...prev, estimated_cost: val === '' ? null : Math.round(Number(val)) }))
                      }}
                      placeholder="e.g. 450"
                      className="w-full border rounded-lg pl-8 md:pl-12 pr-3 md:pr-5 py-2 md:py-3 text-base md:text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                    />
                  </div>
                </div>
                )}

                <div>
                  <label className="block font-medium mb-2 text-base md:text-lg">Tool Images</label>
                  <div className="space-y-3">
                    <div>
                      <label className={`inline-block cursor-pointer px-4 py-2 rounded-lg transition-colors text-white ${
                        uploadingCreateImage ? 'bg-gray-400 cursor-not-allowed' : 'bg-blue-500 hover:bg-blue-600'
                      }`}>
                        {uploadingCreateImage ? 'Uploading...' : 'Upload Images'}
                        <input
                          type="file"
                          accept="image/*"
                          multiple
                          onChange={handleCreateImageUpload}
                          className="hidden"
                          disabled={uploadingCreateImage}
                        />
                      </label>
                      <p className="text-xs text-gray-500 mt-1">
                        Add photos now — they'll be saved with the tool. If you cancel, they're discarded.
                        You can select several at once; previews show immediately.
                      </p>
                    </div>
                    {createImageError && (
                      <p className="text-red-500 text-sm">{createImageError}</p>
                    )}
                    {pendingCreateImages.length > 0 && (
                      <div className="flex flex-wrap gap-4">
                        {pendingCreateImages.map((img) => (
                          <div key={img.filePath} className="relative w-28 h-28 border rounded-lg overflow-hidden group">
                            <img src={img.previewUrl} alt="Tool" className="w-full h-full object-cover" />
                            {!img.publicUrl && (
                              <div className="absolute inset-0 bg-black/40 flex items-center justify-center">
                                <span className="text-white text-xs">Uploading…</span>
                              </div>
                            )}
                            <button
                              type="button"
                              className="absolute top-1 right-1 bg-red-600 text-white rounded-full w-6 h-6 flex items-center justify-center opacity-80 group-hover:opacity-100"
                              onClick={() => handleRemoveCreateImage(img.filePath, img.previewUrl)}
                              title="Remove image"
                            >
                              ×
                            </button>
                          </div>
                        ))}
                      </div>
                    )}
                  </div>
                </div>

                <div>
                  <label className="block font-medium mb-2 text-base md:text-lg">Checklist Items</label>
                  <div className="space-y-3">
                    {newTool.checklist.map((item, index) => (
                      <div key={index} className="flex items-center gap-3">
                        <input
                          type="text"
                          value={item.item_name}
                          onChange={(e) => {
                            const newChecklist = [...newTool.checklist]
                            newChecklist[index] = { ...item, item_name: e.target.value }
                            setNewTool(prev => ({ ...prev, checklist: newChecklist }))
                          }}
                          placeholder="Item name"
                          className="flex-1 border rounded-lg px-3 md:px-5 py-2 md:py-3 text-base md:text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                        />
                        <label className="flex items-center gap-2 text-base md:text-lg">
                          <input
                            type="checkbox"
                            checked={item.required}
                            onChange={(e) => {
                              const newChecklist = [...newTool.checklist]
                              newChecklist[index] = { ...item, required: e.target.checked }
                              setNewTool(prev => ({ ...prev, checklist: newChecklist }))
                            }}
                            className="rounded border-gray-300 text-blue-500 focus:ring-blue-500 w-5 h-5"
                          />
                          Required
                        </label>
                        <button
                          type="button"
                          onClick={() => {
                            const newChecklist = newTool.checklist.filter((_, i) => i !== index)
                            setNewTool(prev => ({ ...prev, checklist: newChecklist }))
                          }}
                          className="text-red-600 hover:text-red-900 text-base md:text-lg"
                        >
                          Remove
                        </button>
                      </div>
                    ))}
                    <button
                      type="button"
                      onClick={() => {
                        setNewTool(prev => ({
                          ...prev,
                          checklist: [...prev.checklist, { item_name: '', required: true }]
                        }))
                      }}
                      className="text-blue-600 hover:text-blue-900 text-base md:text-lg"
                    >
                      + Add Checklist Item
                    </button>
                  </div>
                </div>
              </form>
            </div>
            <div className="p-4 md:p-8 border-t bg-gray-50">
              <div className="flex justify-end gap-3">
                <button
                  type="button"
                  className="px-6 py-3 rounded-lg border text-base md:text-lg hover:bg-gray-50 transition-colors"
                  onClick={async () => { setIsCreateModalOpen(false); await resetNewTool(); }}
                >
                  Cancel
                </button>
                <button
                  type="submit"
                  className="bg-blue-600 text-white px-6 py-3 rounded-lg text-base md:text-lg hover:bg-blue-700 transition-colors disabled:bg-gray-400 disabled:cursor-not-allowed"
                  onClick={handleCreateTool}
                  disabled={uploadingCreateImage}
                >
                  Create Tool
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* Edit Tool Modal */}
      {isEditModalOpen && editingTool && (
        <div className="admin-sheet-overlay">
          <div className="bg-white rounded-lg shadow-lg w-full max-w-2xl relative max-h-[90vh] admin-sheet-panel flex flex-col">
            <div className="p-8 border-b">
              <button
                className="absolute top-4 right-4 text-gray-400 hover:text-gray-700 text-2xl"
                onClick={handleEditModalClose}
                aria-label="Close"
              >
                ×
              </button>
              <h3 className="text-2xl font-semibold">Edit Tool</h3>
            </div>
            <div className="flex-1 overflow-y-auto p-8">
              <form onSubmit={handleSaveEdit} className="space-y-5">
                <div>
                  <label className="block font-medium mb-2 text-lg">Tool Number</label>
                  <input
                    type="text"
                    value={editingTool.number}
                    onChange={(e) => setEditingTool({ ...editingTool, number: e.target.value })}
                    required
                    className="w-full border rounded-lg px-5 py-3 text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                  />
                </div>

                <div>
                  <label className="block font-medium mb-2 text-lg">Name</label>
                  <input
                    type="text"
                    value={editingTool.name}
                    onChange={(e) => setEditingTool({ ...editingTool, name: e.target.value })}
                    required
                    className="w-full border rounded-lg px-5 py-3 text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                  />
                </div>

                <div>
                  <label className="block font-medium mb-2 text-lg">Description</label>
                  <textarea
                    value={editingTool.description}
                    onChange={(e) => setEditingTool({ ...editingTool, description: e.target.value })}
                    className="w-full border rounded-lg px-5 py-3 text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                    rows={3}
                  />
                </div>

                <label className="flex items-start gap-3 text-base">
                  <input
                    type="checkbox"
                    className="mt-1 rounded border-gray-300"
                    checked={editingTool.include_in_global_search !== false}
                    onChange={(e) =>
                      setEditingTool({
                        ...editingTool,
                        include_in_global_search: e.target.checked,
                      })
                    }
                  />
                  <span>
                    <span className="font-medium">Include in global search</span>
                    <span className="block text-sm text-gray-500">
                      When off, this tool stays out of All Tools / Transfer search. Group membership can override this: a tool in any group marked “appear in global search” stays visible; if it only sits in hidden groups, it becomes hidden.
                    </span>
                  </span>
                </label>

                <div>
                  {aliasesLoading ? (
                    <p className="text-sm text-gray-500">Loading keywords…</p>
                  ) : !showKeywords ? (
                    <button
                      type="button"
                      onClick={() => setShowKeywords(true)}
                      className="text-blue-600 hover:text-blue-800 text-base font-medium underline-offset-2 hover:underline"
                    >
                      Click here to show {editAliases.length} keyword
                      {editAliases.length === 1 ? '' : 's'}
                    </button>
                  ) : (
                    <div className="space-y-3">
                      <div className="flex items-center justify-between gap-3">
                        <label className="block font-medium text-lg">Keywords</label>
                        <div className="flex items-center gap-3 shrink-0">
                          <button
                            type="button"
                            disabled={regenAliasesLoading}
                            onClick={async () => {
                              if (!editingTool) return
                              try {
                                setRegenAliasesLoading(true)
                                await regenerateToolAliases(editingTool.id)
                                const refreshed = await listToolSearchAliases(editingTool.id)
                                setEditAliases(refreshed)
                              } catch (err: any) {
                                alert(err.message || 'Failed to regenerate keywords')
                              } finally {
                                setRegenAliasesLoading(false)
                              }
                            }}
                            className="text-sm text-blue-600 hover:text-blue-800 disabled:opacity-50"
                          >
                            {regenAliasesLoading ? 'Generating…' : 'Regenerate AI keywords'}
                          </button>
                          <button
                            type="button"
                            onClick={() => setShowKeywords(false)}
                            className="text-sm text-gray-500 hover:text-gray-700"
                          >
                            Hide
                          </button>
                        </div>
                      </div>
                      <p className="text-sm text-gray-600">
                        This tool will show up whenever any of these keywords are searched. If you
                        would like it to pop up for other nicknames, slang, etc., add those keywords.
                      </p>
                      <div className="space-y-2">
                        {editAliases.length === 0 && (
                          <p className="text-sm text-gray-500">No keywords yet.</p>
                        )}
                        {editAliases.map((a) => (
                          <div
                            key={a.id}
                            className="flex items-center justify-between gap-2 border rounded px-3 py-2 text-sm"
                          >
                            <span>
                              {a.alias}{' '}
                              <span className="text-gray-400">({a.source})</span>
                            </span>
                            <button
                              type="button"
                              className="text-red-600 hover:text-red-800"
                              onClick={async () => {
                                try {
                                  await deleteToolSearchAlias(a.id)
                                  setEditAliases((prev) => prev.filter((x) => x.id !== a.id))
                                } catch (err: any) {
                                  alert(err.message || 'Failed to delete keyword')
                                }
                              }}
                            >
                              Remove
                            </button>
                          </div>
                        ))}
                        <div className="flex gap-2">
                          <input
                            type="text"
                            value={newAliasText}
                            onChange={(e) => setNewAliasText(e.target.value)}
                            placeholder="Add keyword"
                            className="flex-1 border rounded-lg px-3 py-2 text-sm focus:outline-none focus:ring-2 focus:ring-blue-500"
                          />
                          <button
                            type="button"
                            className="px-3 py-2 bg-gray-100 rounded-lg text-sm hover:bg-gray-200"
                            onClick={async () => {
                              if (!editingTool || !newAliasText.trim()) return
                              try {
                                await upsertToolSearchAlias(editingTool.id, newAliasText.trim())
                                const refreshed = await listToolSearchAliases(editingTool.id)
                                setEditAliases(refreshed)
                                setNewAliasText('')
                              } catch (err: any) {
                                alert(err.message || 'Failed to add keyword')
                              }
                            }}
                          >
                            Add
                          </button>
                        </div>
                      </div>
                    </div>
                  )}
                </div>

                {features.toolCostingEnabled && (
                <div>
                  <label className="block font-medium mb-2 text-lg">Estimated Cost (optional)</label>
                  <div className="relative">
                    <span className="absolute left-5 top-1/2 -translate-y-1/2 text-gray-500 text-lg">$</span>
                    <input
                      type="number"
                      min="0"
                      step="1"
                      value={editingTool.estimated_cost ?? ''}
                      onChange={(e) => {
                        const val = e.target.value
                        setEditingTool({ ...editingTool, estimated_cost: val === '' ? null : Math.round(Number(val)) })
                      }}
                      placeholder="e.g. 450"
                      className="w-full border rounded-lg pl-12 pr-5 py-3 text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                    />
                  </div>
                </div>
                )}

                <div>
                  <label className="block font-medium mb-2 text-lg">Tool Images</label>
                  <ToolImageUpload
                    toolId={editingTool.id}
                    images={editToolImages}
                    setImages={setEditToolImages}
                    disabled={false}
                    onRemoveImage={(img) => {
                      setEditToolImages(editToolImages.filter(i => i.id !== img.id));
                      setEditImagesToDelete([...editImagesToDelete, img]);
                    }}
                    onAddImage={(img) => {
                      setEditImagesAdded([...editImagesAdded, img]);
                    }}
                  />
                </div>

                <div>
                  <label className="block font-medium mb-2 text-lg">Checklist Items</label>
                  {loadingChecklist ? (
                    <div className="text-center py-4 text-lg">Loading checklist...</div>
                  ) : (
                    <div className="space-y-3">
                      {checklistItems.map((item) => (
                        <div
                          key={item.id}
                          className="flex items-center justify-between bg-gray-50 p-4 rounded-lg border"
                        >
                          <div className="flex items-center gap-3">
                            <span className="text-lg">{item.item_name}</span>
                            {item.required && (
                              <span className="text-base bg-blue-100 text-blue-800 px-3 py-1 rounded">Required</span>
                            )}
                          </div>
                          <div className="flex items-center gap-3">
                            <button
                              type="button"
                              onClick={() => handleEditChecklistOpen(item)}
                              className="text-blue-600 hover:text-blue-900 text-lg"
                            >
                              Edit
                            </button>
                            {confirmingDeleteId === item.id ? (
                              <>
                                <button
                                  type="button"
                                  onClick={handleDeleteChecklistCancel}
                                  className="text-gray-600 hover:text-gray-900 text-lg"
                                  disabled={deleteChecklistLoading}
                                >
                                  Cancel
                                </button>
                                <button
                                  type="button"
                                  onClick={() => handleDeleteChecklistItem(item.id)}
                                  className="text-red-600 hover:text-red-900 text-lg"
                                  disabled={deleteChecklistLoading}
                                >
                                  {deleteChecklistLoading ? 'Deleting...' : 'Confirm Delete'}
                                </button>
                              </>
                            ) : (
                              <button
                                type="button"
                                onClick={() => handleDeleteChecklistConfirm(item)}
                                className="text-red-600 hover:text-red-900 text-lg"
                              >
                                Delete
                              </button>
                            )}
                          </div>
                        </div>
                      ))}
                      
                      {/* Add New Checklist Item Form */}
                      {isAddingItem ? (
                        <div className="bg-blue-50 p-4 rounded-lg border border-blue-200">
                          <div className="space-y-3">
                            <input
                              type="text"
                              value={newChecklistItem.item_name}
                              onChange={(e) => setNewChecklistItem(prev => ({ ...prev, item_name: e.target.value }))}
                              placeholder="Enter checklist item name"
                              className="w-full border rounded-lg px-3 py-2 text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                              autoFocus
                            />
                            <div className="flex items-center gap-2">
                              <input
                                type="checkbox"
                                id="required-checkbox"
                                checked={newChecklistItem.required}
                                onChange={(e) => setNewChecklistItem(prev => ({ ...prev, required: e.target.checked }))}
                                className="rounded border-gray-300 text-blue-500 focus:ring-blue-500 w-5 h-5"
                              />
                              <label htmlFor="required-checkbox" className="text-lg">Required</label>
                            </div>
                            <div className="flex justify-end gap-3">
                              <button
                                type="button"
                                onClick={() => {
                                  setIsAddingItem(false)
                                  setNewChecklistItem({ item_name: '', required: true })
                                }}
                                className="px-4 py-2 rounded-lg border text-lg hover:bg-gray-50 transition-colors"
                              >
                                Cancel
                              </button>
                              <button
                                type="button"
                                onClick={handleAddChecklistItem}
                                className="bg-blue-600 text-white px-4 py-2 rounded-lg text-lg hover:bg-blue-700 transition-colors"
                                disabled={!newChecklistItem.item_name.trim()}
                              >
                                Add Item
                              </button>
                            </div>
                          </div>
                        </div>
                      ) : (
                        <button
                          type="button"
                          onClick={() => setIsAddingItem(true)}
                          className="w-full border-2 border-dashed border-gray-300 rounded-lg p-4 text-lg text-gray-600 hover:border-blue-400 hover:text-blue-600 transition-colors"
                        >
                          + Add Checklist Item
                        </button>
                      )}
                    </div>
                  )}
                </div>
              </form>
            </div>
            <div className="p-8 border-t bg-gray-50">
              <div className="flex justify-end gap-3">
                <button
                  type="button"
                  className="px-6 py-3 rounded-lg border text-lg hover:bg-gray-50 transition-colors"
                  onClick={handleEditModalClose}
                  disabled={editLoading}
                >
                  Cancel
                </button>
                <button
                  type="button"
                  className="bg-blue-600 text-white px-6 py-3 rounded-lg text-lg hover:bg-blue-700 transition-colors disabled:opacity-50"
                  onClick={handleSaveEdit}
                  disabled={editLoading}
                >
                  {editLoading ? 'Saving...' : 'Save Changes'}
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* Delete Tool Modal */}
      {deleteModalOpen && deleteTool && (
        <div className="admin-sheet-overlay">
          <div className="bg-white rounded-lg shadow-lg p-8 w-full max-w-md relative">
            <button
              className="absolute top-4 right-4 text-gray-400 hover:text-gray-700 text-2xl"
              onClick={() => setDeleteModalOpen(false)}
              aria-label="Close"
            >
              ×
            </button>
            <h3 className="text-2xl font-semibold mb-6 text-red-600">Delete Tool</h3>
            <div className="space-y-5">
              <p className="text-lg text-gray-700">
                Are you sure you want to delete {deleteTool.name} (#{deleteTool.number})? This action cannot be undone.
              </p>
              {deleteError && (
                <div className="bg-red-50 border border-red-200 text-red-600 px-5 py-3 rounded-lg text-lg">
                  {deleteError}
                </div>
              )}
              <div className="flex justify-end gap-3 pt-5">
                <button
                  type="button"
                  className="px-6 py-3 rounded-lg border text-lg hover:bg-gray-50 transition-colors"
                  onClick={() => setDeleteModalOpen(false)}
                  disabled={deleteLoading}
                >
                  Cancel
                </button>
                <button
                  type="button"
                  className="bg-red-600 text-white px-6 py-3 rounded-lg text-lg hover:bg-red-700 transition-colors disabled:opacity-50"
                  onClick={handleDeleteTool}
                  disabled={deleteLoading}
                >
                  {deleteLoading ? 'Deleting...' : 'Delete Tool'}
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* Checklist Modal */}
      {isChecklistModalOpen && selectedTool && (
        <div className="admin-sheet-overlay">
          <div className="bg-white rounded-lg shadow-lg w-full max-w-2xl relative max-h-[90vh] admin-sheet-panel flex flex-col">
            <div className="p-8 border-b">
              <button
                className="absolute top-4 right-4 text-gray-400 hover:text-gray-700 text-2xl"
                onClick={() => {
                  setIsChecklistModalOpen(false)
                  setSelectedTool(null)
                  setChecklistItems([])
                }}
                aria-label="Close"
              >
                ×
              </button>
              <h3 className="text-2xl font-semibold">
                Checklist for {selectedTool.name} (#{selectedTool.number})
              </h3>
            </div>
            <div className="flex-1 overflow-y-auto p-8">
              {loadingChecklist ? (
                <div className="text-center py-4 text-lg">Loading checklist...</div>
              ) : checklistItems.length > 0 ? (
                <div className="space-y-3">
                  {checklistItems.map((item) => (
                    <div
                      key={item.id}
                      className="flex items-center justify-between bg-gray-50 p-4 rounded-lg border"
                    >
                      <div className="flex items-center gap-3">
                        <span className="text-lg">{item.item_name}</span>
                        {item.required && (
                          <span className="text-base bg-blue-100 text-blue-800 px-3 py-1 rounded">Required</span>
                        )}
                      </div>
                      <div className="flex items-center gap-3">
                        <button
                          onClick={() => handleEditChecklistOpen(item)}
                          className="text-blue-600 hover:text-blue-900 text-lg"
                        >
                          Edit
                        </button>
                        {confirmingDeleteId === item.id ? (
                          <>
                            <button
                              onClick={handleDeleteChecklistCancel}
                              className="text-gray-600 hover:text-gray-900 text-lg"
                              disabled={deleteChecklistLoading}
                            >
                              Cancel
                            </button>
                            <button
                              onClick={() => handleDeleteChecklistItem(item.id)}
                              className="text-red-600 hover:text-red-900 text-lg"
                              disabled={deleteChecklistLoading}
                            >
                              {deleteChecklistLoading ? 'Deleting...' : 'Confirm Delete'}
                            </button>
                          </>
                        ) : (
                          <button
                            onClick={() => handleDeleteChecklistConfirm(item)}
                            className="text-red-600 hover:text-red-900 text-lg"
                          >
                            Delete
                          </button>
                        )}
                      </div>
                    </div>
                  ))}
                </div>
              ) : (
                <div className="text-center py-4 text-lg text-gray-500">No checklist items found.</div>
              )}
            </div>
            <div className="p-8 border-t bg-gray-50">
              <div className="flex justify-between items-center">
                <button
                  type="button"
                  onClick={() => setIsAddingItem(true)}
                  className="text-blue-600 hover:text-blue-900 text-lg"
                >
                  + Add Checklist Item
                </button>
                <button
                  type="button"
                  className="px-6 py-3 rounded-lg border text-lg hover:bg-gray-50 transition-colors"
                  onClick={() => {
                    setIsChecklistModalOpen(false)
                    setSelectedTool(null)
                    setChecklistItems([])
                  }}
                >
                  Close
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* Add Checklist Item Modal */}
      {isAddingItem && selectedTool && (
        <div className="admin-sheet-overlay">
          <div className="bg-white rounded-lg shadow-lg p-8 w-full max-w-md relative">
            <button
              className="absolute top-4 right-4 text-gray-400 hover:text-gray-700 text-2xl"
              onClick={() => setIsAddingItem(false)}
              aria-label="Close"
            >
              ×
            </button>
            <h3 className="text-2xl font-semibold mb-6">Add Checklist Item</h3>
            <form onSubmit={handleAddChecklistItem} className="space-y-5">
              <div>
                <label className="block font-medium mb-2 text-lg">Item Name</label>
                <input
                  type="text"
                  value={newChecklistItem.item_name}
                  onChange={(e) => setNewChecklistItem(prev => ({ ...prev, item_name: e.target.value }))}
                  required
                  className="w-full border rounded-lg px-5 py-3 text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                />
              </div>
              <div className="flex items-center gap-2">
                <input
                  type="checkbox"
                  id="required"
                  checked={newChecklistItem.required}
                  onChange={(e) => setNewChecklistItem(prev => ({ ...prev, required: e.target.checked }))}
                  className="rounded border-gray-300 text-blue-500 focus:ring-blue-500 w-5 h-5"
                />
                <label htmlFor="required" className="text-lg">Required</label>
              </div>
              <div className="flex justify-end gap-3 pt-5">
                <button
                  type="button"
                  className="px-6 py-3 rounded-lg border text-lg hover:bg-gray-50 transition-colors"
                  onClick={() => setIsAddingItem(false)}
                >
                  Cancel
                </button>
                <button
                  type="submit"
                  className="bg-blue-600 text-white px-6 py-3 rounded-lg text-lg hover:bg-blue-700 transition-colors"
                >
                  Add Item
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Edit Checklist Item Modal */}
      {editingChecklistItemId && (
        <div className="admin-sheet-overlay">
          <div className="bg-white rounded-lg shadow-lg p-8 w-full max-w-md relative">
            <button
              className="absolute top-4 right-4 text-gray-400 hover:text-gray-700 text-2xl"
              onClick={() => {
                setEditingChecklistItemId(null)
                setEditingChecklistItem({
                  item_name: '',
                  required: true,
                  tool_id: ''
                })
              }}
              aria-label="Close"
            >
              ×
            </button>
            <h3 className="text-2xl font-semibold mb-6">Edit Checklist Item</h3>
            <form onSubmit={(e) => { e.preventDefault(); handleEditChecklistSave(); }} className="space-y-5">
              <div>
                <label className="block font-medium mb-2 text-lg">Item Name</label>
                <input
                  type="text"
                  value={editingChecklistItem.item_name}
                  onChange={(e) => setEditingChecklistItem(prev => ({ ...prev, item_name: e.target.value }))}
                  required
                  className="w-full border rounded-lg px-5 py-3 text-lg focus:outline-none focus:ring-2 focus:ring-blue-500"
                />
              </div>
              <div className="flex items-center gap-2">
                <input
                  type="checkbox"
                  id="edit-required"
                  checked={editingChecklistItem.required}
                  onChange={(e) => setEditingChecklistItem(prev => ({ ...prev, required: e.target.checked }))}
                  className="rounded border-gray-300 text-blue-500 focus:ring-blue-500 w-5 h-5"
                />
                <label htmlFor="edit-required" className="text-lg">Required</label>
              </div>
              {editChecklistError && (
                <div className="bg-red-50 border border-red-200 text-red-600 px-5 py-3 rounded-lg text-lg">
                  {editChecklistError}
                </div>
              )}
              <div className="flex justify-end gap-3 pt-5">
                <button
                  type="button"
                  className="px-6 py-3 rounded-lg border text-lg hover:bg-gray-50 transition-colors"
                  onClick={() => {
                    setEditingChecklistItemId(null)
                    setEditingChecklistItem({
                      item_name: '',
                      required: true,
                      tool_id: ''
                    })
                  }}
                  disabled={editChecklistLoading}
                >
                  Cancel
                </button>
                <button
                  type="submit"
                  className="bg-blue-600 text-white px-6 py-3 rounded-lg text-lg hover:bg-blue-700 transition-colors disabled:opacity-50"
                  disabled={editChecklistLoading}
                >
                  {editChecklistLoading ? 'Saving...' : 'Save Changes'}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {custodyTool?.mode === 'report' && (
        <ReportDamageModal
          toolId={custodyTool.id}
          toolLabel={custodyTool.label}
          onClose={() => setCustodyTool(null)}
          onSubmitted={() => {
            setCustodyTool(null)
            fetchTools()
          }}
        />
      )}
      {custodyTool?.mode === 'location' && (
        <UpdateLocationModal
          toolId={custodyTool.id}
          toolLabel={custodyTool.label}
          onClose={() => setCustodyTool(null)}
          onSubmitted={(saved) => {
            const toolId = custodyTool.id
            setCustodyTool(null)
            applyLocationUpdate(toolId, saved.location, saved.storedAt)
            void refreshActiveSearch()
          }}
        />
      )}
      {isDuplicateOpen && (
        <DuplicateToolModal
          users={companyUsers}
          defaultOwnerId={useDefaultOwner ? defaultOwnerId : null}
          defaultLocation={defaultLocation}
          onClose={() => setIsDuplicateOpen(false)}
          onCreated={() => {
            setSortMode('created_at')
            setCurrentPage(1)
            fetchTools()
            void refreshActiveSearch()
          }}
        />
      )}
    </div>
  )
} 