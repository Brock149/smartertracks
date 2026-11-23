import { useEffect, useRef, useState } from 'react'
import { supabase } from '../lib/supabaseClient'
import { fetchToolImages } from '../lib/uploadImage'
import UserPicker, { type PickerUser } from './UserPicker'

type SourceTool = {
  id: string
  number: string
  name: string
  description: string | null
  photo_url?: string | null
}

type CopyRow = {
  number: string
  ownerId: string | null
  selected: boolean
}

/** Strip a trailing " #123" so copies number as "{name} #N", matching duplicate_tools. */
export function duplicateNumberBase(name: string): string {
  const trimmed = name.trim().replace(/\s+#\d+$/, '').trim()
  return trimmed || 'Tool'
}

export function buildDuplicateNumbers(base: string, existingNumbers: string[], count: number): string[] {
  const prefix = `${base} #`
  let max = 0
  for (const number of existingNumbers) {
    if (!number.startsWith(prefix)) continue
    const rest = number.slice(prefix.length)
    if (!/^\d{1,9}$/.test(rest)) continue
    const value = parseInt(rest, 10)
    if (value > max) max = value
  }
  return Array.from({ length: count }, (_, index) => `${base} #${max + index + 1}`)
}

function escapeLike(value: string): string {
  return value.replace(/[\\%_]/g, (char) => `\\${char}`)
}

export default function DuplicateToolModal({
  onClose,
  onCreated,
  users,
  defaultOwnerId,
}: {
  onClose: () => void
  onCreated: () => void
  users: PickerUser[]
  defaultOwnerId: string | null
}) {
  const [toolQuery, setToolQuery] = useState('')
  const [showToolResults, setShowToolResults] = useState(false)
  const [sourceTools, setSourceTools] = useState<SourceTool[]>([])
  const [loadingTools, setLoadingTools] = useState(true)
  const [selected, setSelected] = useState<SourceTool | null>(null)
  const [previewImage, setPreviewImage] = useState<string | null>(null)
  const [previewLocation, setPreviewLocation] = useState<string | null>(null)
  const [quantity, setQuantity] = useState(1)
  const [rows, setRows] = useState<CopyRow[]>([])
  const [preparing, setPreparing] = useState(false)
  const [creating, setCreating] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [bulkKey, setBulkKey] = useState(0)
  const sourceIdRef = useRef<string | null>(null)

  useEffect(() => {
    let cancelled = false
    async function loadTools() {
      setLoadingTools(true)
      const { data, error: loadError } = await supabase
        .from('tools')
        .select('id, number, name, description, photo_url')
        .or('is_deleted.eq.false,is_deleted.is.null')
        .order('name')
      if (cancelled) return
      if (loadError) {
        setError(loadError.message)
        setSourceTools([])
      } else {
        setSourceTools((data || []) as SourceTool[])
      }
      setLoadingTools(false)
    }
    loadTools()
    return () => {
      cancelled = true
    }
  }, [])

  useEffect(() => {
    if (!selected) {
      setRows([])
      setPreviewImage(null)
      setPreviewLocation(null)
      return
    }

    let cancelled = false
    const tool = selected
    async function loadPreview() {
      setPreparing(true)
      const base = duplicateNumberBase(tool.name)
      const [images, locationRes, numberRes] = await Promise.all([
        fetchToolImages(tool.id),
        supabase
          .from('tool_transactions')
          .select('location')
          .eq('tool_id', tool.id)
          .order('timestamp', { ascending: false })
          .limit(1),
        supabase
          .from('tools')
          .select('number')
          .or('is_deleted.eq.false,is_deleted.is.null')
          .like('number', `${escapeLike(base)} #%`)
          .limit(5000),
      ])
      if (cancelled) return

      const image = images[0]
      setPreviewImage(image?.thumb_url || image?.image_url || tool.photo_url || null)
      setPreviewLocation(locationRes.data?.[0]?.location || null)

      const numbers = buildDuplicateNumbers(
        base,
        (numberRes.data || []).map((row) => String(row.number)),
        quantity
      )
      const keepOwners = sourceIdRef.current === tool.id
      sourceIdRef.current = tool.id
      setRows((prev) => numbers.map((number, index) => {
        const previous = keepOwners ? prev[index] : undefined
        return {
          number,
          ownerId: previous ? previous.ownerId : defaultOwnerId,
          selected: previous ? previous.selected : false,
        }
      }))
      setPreparing(false)
    }

    loadPreview()
    return () => {
      cancelled = true
    }
  }, [selected, quantity, defaultOwnerId])

  const term = toolQuery.trim().toLowerCase()
  const filteredTools = sourceTools.filter((tool) => {
    if (!term) return true
    return tool.name.toLowerCase().includes(term) || tool.number.toLowerCase().includes(term)
  }).slice(0, 30)

  const allSelected = rows.length > 0 && rows.every((row) => row.selected)
  const selectedCount = rows.filter((row) => row.selected).length
  const previewText = rows.map((row) => row.number).join(', ')

  async function handleCreate() {
    if (!selected || rows.length === 0 || creating) return
    setCreating(true)
    setError(null)
    try {
      const response = await fetch(
        `${import.meta.env.VITE_SUPABASE_URL}/functions/v1/duplicate-tools`,
        {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'Authorization': `Bearer ${(await supabase.auth.getSession()).data.session?.access_token}`,
          },
          body: JSON.stringify({
            source_tool_id: selected.id,
            copies: rows.map((row) => ({ owner_id: row.ownerId })),
          }),
        }
      )
      const data = await response.json()
      if (!response.ok) {
        throw new Error(data.error || 'Failed to duplicate tool')
      }
      onCreated()
      onClose()
    } catch (err: any) {
      setError(err.message || 'Failed to duplicate tool')
    } finally {
      setCreating(false)
    }
  }

  return (
    <div className="admin-sheet-overlay">
      <div className="bg-white rounded-lg shadow-lg w-full max-w-3xl relative max-h-[90vh] admin-sheet-panel flex flex-col">
        <div className="p-4 md:p-6 border-b">
          <button
            className="absolute top-4 right-4 text-gray-400 hover:text-gray-700 text-2xl"
            onClick={onClose}
            aria-label="Close"
            type="button"
          >
            ×
          </button>
          <h3 className="text-xl md:text-2xl font-semibold">Duplicate Tool</h3>
          <p className="text-sm text-gray-500 mt-1">
            Copies the name, description, cost, checklist, and photos. Numbers are assigned automatically.
          </p>
        </div>

        <div className="flex-1 overflow-y-auto p-4 md:p-6 space-y-5">
          <div className="relative">
            <label className="block font-medium mb-2">Tool to duplicate</label>
            <input
              type="text"
              value={selected && !showToolResults ? `#${selected.number} - ${selected.name}` : toolQuery}
              placeholder={loadingTools ? 'Loading tools...' : 'Search by name or number'}
              onChange={(e) => {
                setSelected(null)
                setToolQuery(e.target.value)
                setShowToolResults(true)
              }}
              onFocus={() => setShowToolResults(true)}
              onBlur={() => {
                window.setTimeout(() => setShowToolResults(false), 150)
              }}
              className="w-full border rounded-lg px-3 py-2 focus:outline-none focus:ring-2 focus:ring-blue-500"
            />
            {showToolResults && (
              <div className="absolute z-20 mt-1 w-full bg-white border border-gray-200 rounded-lg shadow max-h-60 overflow-y-auto">
                {filteredTools.length === 0 ? (
                  <div className="px-3 py-2 text-sm text-gray-500">No tools found</div>
                ) : (
                  filteredTools.map((tool) => (
                    <button
                      type="button"
                      key={tool.id}
                      className="w-full text-left px-3 py-2 hover:bg-gray-50"
                      onMouseDown={(e) => e.preventDefault()}
                      onClick={() => {
                        setSelected(tool)
                        setToolQuery('')
                        setShowToolResults(false)
                        setError(null)
                      }}
                    >
                      <span className="font-medium text-gray-900">#{tool.number}</span>
                      <span className="text-gray-600"> - {tool.name}</span>
                    </button>
                  ))
                )}
              </div>
            )}
          </div>

          {selected && (
            <div className="rounded-lg border border-gray-200 bg-gray-50 p-4 flex gap-4">
              {previewImage ? (
                <img src={previewImage} alt="" className="w-20 h-20 rounded-lg object-cover bg-white border" />
              ) : (
                <div className="w-20 h-20 rounded-lg bg-white border flex items-center justify-center text-xs text-gray-400">
                  No photo
                </div>
              )}
              <div className="min-w-0 text-sm text-gray-700 space-y-1">
                <div><span className="font-medium text-gray-900">Number:</span> #{selected.number}</div>
                <div><span className="font-medium text-gray-900">Name:</span> {selected.name}</div>
                {selected.description && (
                  <div className="break-words"><span className="font-medium text-gray-900">Description:</span> {selected.description}</div>
                )}
                <div><span className="font-medium text-gray-900">Location:</span> {previewLocation || 'Not set'}</div>
              </div>
            </div>
          )}

          <div>
            <label className="block font-medium mb-2" htmlFor="duplicate-quantity">How many duplicates</label>
            <input
              id="duplicate-quantity"
              type="number"
              min={1}
              max={200}
              value={quantity}
              onChange={(e) => {
                const next = parseInt(e.target.value, 10)
                if (Number.isNaN(next)) return
                setQuantity(Math.min(200, Math.max(1, next)))
              }}
              className="w-32 border rounded-lg px-3 py-2 focus:outline-none focus:ring-2 focus:ring-blue-500"
            />
            <p className="text-xs text-gray-500 mt-1">Up to 200 at a time. Each copy gets the next number.</p>
          </div>

          {selected && (
            <div className="space-y-3">
              <div>
                <div className="font-medium mb-1">Preview</div>
                <p className="text-sm text-gray-700 whitespace-pre-wrap break-words max-h-24 overflow-y-auto">
                  {preparing ? 'Preparing numbers...' : previewText}
                </p>
              </div>

              <div className="flex flex-col md:flex-row md:items-end gap-3">
                <label className="flex items-center gap-2 text-sm text-gray-700">
                  <input
                    type="checkbox"
                    checked={allSelected}
                    onChange={(e) => {
                      const checked = e.target.checked
                      setRows((prev) => prev.map((row) => ({ ...row, selected: checked })))
                    }}
                    className="rounded border-gray-300 text-blue-500 focus:ring-blue-500 w-4 h-4"
                  />
                  Select all
                </label>
                <div className="flex-1">
                  <label className="block text-sm font-medium text-gray-700 mb-1">
                    Assign selected to{selectedCount > 0 ? ` (${selectedCount})` : ''}
                  </label>
                  <UserPicker
                    key={bulkKey}
                    users={users}
                    value={null}
                    placeholder="Search users..."
                    onChange={(ownerId) => {
                      setRows((prev) => prev.map((row) => row.selected ? { ...row, ownerId } : row))
                      setBulkKey((key) => key + 1)
                    }}
                  />
                </div>
              </div>

              <div className="border rounded-lg divide-y">
                {rows.map((row, index) => (
                  <div key={row.number} className="p-3 flex flex-col sm:flex-row sm:items-center gap-3">
                    <label className="flex items-center gap-2 sm:w-1/2 min-w-0">
                      <input
                        type="checkbox"
                        checked={row.selected}
                        onChange={(e) => {
                          const checked = e.target.checked
                          setRows((prev) => prev.map((item, itemIndex) => (
                            itemIndex === index ? { ...item, selected: checked } : item
                          )))
                        }}
                        className="rounded border-gray-300 text-blue-500 focus:ring-blue-500 w-4 h-4"
                      />
                      <span className="text-sm font-medium text-gray-900 break-words">{row.number}</span>
                    </label>
                    <div className="sm:w-1/2">
                      <UserPicker
                        users={users}
                        value={row.ownerId}
                        onChange={(ownerId) => {
                          setRows((prev) => prev.map((item, itemIndex) => (
                            itemIndex === index ? { ...item, ownerId } : item
                          )))
                        }}
                      />
                    </div>
                  </div>
                ))}
              </div>
            </div>
          )}

          {error && (
            <div className="bg-red-50 border border-red-200 text-red-600 px-4 py-3 rounded-lg">
              {error}
            </div>
          )}
        </div>

        <div className="p-4 md:p-6 border-t bg-gray-50 flex justify-end gap-3">
          <button
            type="button"
            className="px-5 py-2.5 rounded-lg border hover:bg-gray-50"
            onClick={onClose}
            disabled={creating}
          >
            Cancel
          </button>
          <button
            type="button"
            className="bg-blue-600 text-white px-5 py-2.5 rounded-lg hover:bg-blue-700 disabled:bg-gray-400 disabled:cursor-not-allowed"
            onClick={handleCreate}
            disabled={!selected || preparing || creating || rows.length === 0}
          >
            {creating ? 'Creating...' : `Create ${rows.length} duplicate${rows.length === 1 ? '' : 's'}`}
          </button>
        </div>
      </div>
    </div>
  )
}
