import { useEffect, useMemo, useState } from 'react'

export type PickerUser = {
  id: string
  name: string
}

export default function UserPicker({
  users,
  value,
  onChange,
  allowUnassigned = true,
  placeholder = 'Unassigned',
  inputClassName = 'w-full border rounded-lg px-3 py-2 text-sm focus:outline-none focus:ring-2 focus:ring-blue-500',
}: {
  users: PickerUser[]
  value: string | null
  onChange: (userId: string | null) => void
  allowUnassigned?: boolean
  placeholder?: string
  inputClassName?: string
}) {
  const selected = users.find((user) => user.id === value) || null
  const [query, setQuery] = useState(selected?.name ?? '')
  const [open, setOpen] = useState(false)

  useEffect(() => {
    setQuery(selected?.name ?? '')
  }, [value, selected?.name])

  const filtered = useMemo(() => {
    const term = query.trim().toLowerCase()
    const showingSelected = !!selected && query === selected.name
    const list = !term || showingSelected
      ? users
      : users.filter((user) => user.name.toLowerCase().includes(term))
    return list.slice(0, 50)
  }, [users, query, selected])

  return (
    <div className="relative">
      <input
        type="text"
        value={query}
        placeholder={placeholder}
        autoComplete="off"
        onChange={(e) => {
          setQuery(e.target.value)
          setOpen(true)
        }}
        onKeyDown={(e) => {
          if (e.key === 'Enter') e.preventDefault()
        }}
        onFocus={() => setOpen(true)}
        onBlur={() => {
          window.setTimeout(() => {
            setOpen(false)
            setQuery(selected?.name ?? '')
          }, 150)
        }}
        className={inputClassName}
      />
      {open && (
        <div className="absolute z-30 mt-1 w-full bg-white border border-gray-200 rounded-lg shadow max-h-48 overflow-y-auto">
          {allowUnassigned && (
            <button
              type="button"
              className="w-full text-left px-3 py-2 text-sm text-gray-600 hover:bg-gray-50"
              onMouseDown={(e) => e.preventDefault()}
              onClick={() => {
                onChange(null)
                setQuery('')
                setOpen(false)
              }}
            >
              Unassigned
            </button>
          )}
          {filtered.length === 0 ? (
            <div className="px-3 py-2 text-sm text-gray-500">No users found</div>
          ) : (
            filtered.map((user) => (
              <button
                type="button"
                key={user.id}
                className="w-full text-left px-3 py-2 text-sm hover:bg-gray-50"
                onMouseDown={(e) => e.preventDefault()}
                onClick={() => {
                  onChange(user.id)
                  setQuery(user.name)
                  setOpen(false)
                }}
              >
                {user.name}
              </button>
            ))
          )}
        </div>
      )}
    </div>
  )
}
