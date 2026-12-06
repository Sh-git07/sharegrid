import { PageContainer } from '../components/PageContainer'
import React, { useState, useEffect } from 'react'
import { useQuery } from '@tanstack/react-query'
import { useSearchParams } from 'react-router-dom'
import { supabase } from '../lib/supabase'
import { ResourceCard } from '../components/ResourceCard'
import { EmptyState } from '../components/EmptyState'
import { Input } from '../components/ui/input'
import { Button } from '../components/ui/button'
import { Card } from '../components/ui/card'
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '../components/ui/select'
import { Search, Filter, X, AlertTriangle, ChevronLeft, ChevronRight } from 'lucide-react'

const PAGE_SIZE = 12

export function MarketplacePage() {
  const [searchParams, setSearchParams] = useSearchParams()

  const initialSearch = searchParams.get('q') || ''
  const initialCategory = searchParams.get('category') || 'ALL'

  const [search, setSearch] = useState(initialSearch)
  const [debouncedSearch, setDebouncedSearch] = useState(initialSearch)
  const [selectedCategory, setSelectedCategory] = useState(initialCategory)
  const [selectedStatus, setSelectedStatus] = useState<string>('ALL')
  const [selectedType, setSelectedType] = useState<string>('ALL')
  const [sortBy, setSortBy] = useState<string>('relevance')
  const [page, setPage] = useState(0)

  // Debounce search input (300ms) before querying server
  useEffect(() => {
    const timer = setTimeout(() => {
      setDebouncedSearch(search)
      setPage(0)
    }, 300)
    return () => clearTimeout(timer)
  }, [search])

  // Fetch Categories
  const { data: categories = [] } = useQuery({
    queryKey: ['categories'],
    queryFn: async () => {
      const { data, error } = await supabase
        .from('categories')
        .select('id, name, slug')
        .order('name')
      if (error) throw error
      return data || []
    },
  })

  // Server-side search, filter, sort, and .range() pagination
  const {
    data: resourcePage,
    isLoading,
    isError,
    error,
    refetch,
  } = useQuery({
    queryKey: [
      'resources_marketplace',
      debouncedSearch,
      selectedCategory,
      selectedStatus,
      selectedType,
      sortBy,
      page,
    ],
    queryFn: async () => {
      let query = supabase
        .from('public_resources')
        .select(
          'id, title, description, category_name, location_name, status, owner_name, min_duration_minutes, max_duration_minutes, requires_supervision, deposit_amount',
          { count: 'exact' }
        )

      if (debouncedSearch.trim()) {
        const sanitized = debouncedSearch.trim().replace(/[,()%_\\]/g, ' ').trim()
        if (sanitized) {
          query = query.or(
            `title.ilike.%${sanitized}%,description.ilike.%${sanitized}%,location_name.ilike.%${sanitized}%,category_name.ilike.%${sanitized}%`
          )
        }
      }

      if (selectedCategory !== 'ALL') {
        query = query.eq('category_slug', selectedCategory)
      }

      if (selectedStatus !== 'ALL') {
        query = query.eq('status', selectedStatus)
      }

      if (selectedType !== 'ALL') {
        query = query.eq('resource_type', selectedType)
      }

      if (sortBy === 'title') {
        query = query.order('title', { ascending: true })
      } else if (sortBy === 'available') {
        query = query.order('status', { ascending: true }).order('created_at', { ascending: false })
      } else if (sortBy === 'deposit') {
        query = query
          .order('deposit_amount', { ascending: true })
          .order('created_at', { ascending: false })
      } else {
        query = query.order('created_at', { ascending: false })
      }

      const from = page * PAGE_SIZE
      const to = from + PAGE_SIZE - 1
      const { data: rows, count, error: resErr } = await query.range(from, to)
      if (resErr) throw resErr

      const items = rows || []
      const resourceIds = items.map((r) => r.id).filter(Boolean) as string[]

      const imagesByRes = new Map<string, string>()
      if (resourceIds.length > 0) {
        const { data: imgs, error: imgErr } = await supabase
          .from('resource_images')
          .select('resource_id, url, is_primary')
          .in('resource_id', resourceIds)
        if (imgErr) throw imgErr

        ;(imgs || []).forEach((img) => {
          if (!imagesByRes.has(img.resource_id) || img.is_primary) {
            imagesByRes.set(img.resource_id, img.url)
          }
        })
      }

      return {
        items: items.map((item) => ({
          ...item,
          primaryImage: item.id ? imagesByRes.get(item.id) : undefined,
        })),
        totalCount: count || 0,
      }
    },
  })

  const items = resourcePage?.items || []
  const totalCount = resourcePage?.totalCount || 0
  const totalPages = Math.max(1, Math.ceil(totalCount / PAGE_SIZE))

  const resetFilters = () => {
    setSearch('')
    setDebouncedSearch('')
    setSelectedCategory('ALL')
    setSelectedStatus('ALL')
    setSelectedType('ALL')
    setSortBy('relevance')
    setPage(0)
    setSearchParams({})
  }

  const hasActiveFilters =
    search || selectedCategory !== 'ALL' || selectedStatus !== 'ALL' || selectedType !== 'ALL'

  return (
    <PageContainer
      title="Campus Resource Marketplace"
      description="Discover and reserve specialized engineering, media, prototyping, and scientific facilities."
      action={
        <span className="text-xs font-medium text-navy bg-navy-50 px-3 py-1.5 rounded-full border border-navy-200">
          {totalCount} {totalCount === 1 ? 'Resource' : 'Resources'} Available
        </span>
      }
    >
      <div className="space-y-6">
        {/* Filter and Search Bar */}
        <div className="bg-card rounded-xl border border-border p-4 shadow-2xs space-y-4">
          <div className="grid grid-cols-1 md:grid-cols-4 gap-3">
            {/* Search Input */}
            <div className="relative md:col-span-2">
              <Search className="absolute left-3 top-2.5 h-4 w-4 text-muted-foreground" />
              <Input
                type="text"
                placeholder="Search equipment, labs, 3D printers, locations..."
                className="pl-9 text-xs h-9 bg-background"
                value={search}
                onChange={(e) => {
                  setSearch(e.target.value)
                  setSearchParams((prev) => {
                    if (e.target.value) prev.set('q', e.target.value)
                    else prev.delete('q')
                    return prev
                  })
                }}
              />
              {search && (
                <button
                  onClick={() => {
                    setSearch('')
                    setDebouncedSearch('')
                    setPage(0)
                    setSearchParams((prev) => {
                      prev.delete('q')
                      return prev
                    })
                  }}
                  className="absolute right-3 top-2.5 text-muted-foreground hover:text-navy"
                  aria-label="Clear search"
                >
                  <X className="h-4 w-4" />
                </button>
              )}
            </div>

            {/* Category Select */}
            <div>
              <Select
                value={selectedCategory}
                onValueChange={(val) => {
                  setSelectedCategory(val)
                  setPage(0)
                  setSearchParams((prev) => {
                    if (val !== 'ALL') prev.set('category', val)
                    else prev.delete('category')
                    return prev
                  })
                }}
              >
                <SelectTrigger className="h-9 text-xs">
                  <SelectValue placeholder="All Categories" />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="ALL">All Categories</SelectItem>
                  {categories.map((c: any) => (
                    <SelectItem key={c.id} value={c.slug}>
                      {c.name}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
            </div>

            {/* Sort By */}
            <div>
              <Select
                value={sortBy}
                onValueChange={(val) => {
                  setSortBy(val)
                  setPage(0)
                }}
              >
                <SelectTrigger className="h-9 text-xs">
                  <SelectValue placeholder="Sort By" />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="relevance">Sort: Most Relevant</SelectItem>
                  <SelectItem value="available">Sort: Available First</SelectItem>
                  <SelectItem value="title">Sort: Alphabetical (A-Z)</SelectItem>
                  <SelectItem value="deposit">Sort: Lowest Deposit</SelectItem>
                </SelectContent>
              </Select>
            </div>
          </div>

          {/* Secondary Filter Chips */}
          <div className="flex flex-wrap items-center justify-between gap-3 pt-2 border-t border-border/50 text-xs">
            <div className="flex flex-wrap items-center gap-2">
              <span className="text-muted-foreground font-medium flex items-center gap-1">
                <Filter className="h-3 w-3" /> Quick Filter:
              </span>

              {/* Status pills */}
              {['ALL', 'AVAILABLE', 'RESTRICTED', 'MAINTENANCE'].map((st) => (
                <button
                  key={st}
                  onClick={() => {
                    setSelectedStatus(st)
                    setPage(0)
                  }}
                  className={`px-2.5 py-1 rounded-md text-xs font-medium transition-colors ${
                    selectedStatus === st
                      ? 'bg-navy-700 text-white'
                      : 'bg-muted/60 text-muted-foreground hover:bg-muted hover:text-navy'
                  }`}
                >
                  {st === 'ALL' ? 'All Statuses' : st.replace('_', ' ')}
                </button>
              ))}

              {/* Type pills */}
              <span className="text-border mx-1">|</span>
              {['ALL', 'EQUIPMENT', 'SPACE'].map((tp) => (
                <button
                  key={tp}
                  onClick={() => {
                    setSelectedType(tp)
                    setPage(0)
                  }}
                  className={`px-2.5 py-1 rounded-md text-xs font-medium transition-colors ${
                    selectedType === tp
                      ? 'bg-teal-700 text-white'
                      : 'bg-muted/60 text-muted-foreground hover:bg-muted hover:text-navy'
                  }`}
                >
                  {tp === 'ALL' ? 'All Types' : tp}
                </button>
              ))}
            </div>

            {hasActiveFilters && (
              <Button
                onClick={resetFilters}
                variant="ghost"
                size="sm"
                className="text-xs text-rose-700 hover:bg-rose-50 h-7 px-2.5 gap-1"
              >
                <X className="h-3 w-3" /> Clear Filters
              </Button>
            )}
          </div>
        </div>

        {/* Grid of Resources */}
        {isError ? (
          <Card className="p-8 border-rose-200 bg-rose-50/50 text-center space-y-3">
            <AlertTriangle className="h-8 w-8 text-rose-600 mx-auto" />
            <p className="text-sm font-semibold text-rose-900">Unable to load campus resources</p>
            <p className="text-xs text-rose-800">{(error as Error)?.message}</p>
            <Button variant="outline" size="sm" onClick={() => refetch()}>
              Retry
            </Button>
          </Card>
        ) : isLoading ? (
          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-6">
            {[1, 2, 3, 4, 5, 6].map((i) => (
              <div key={i} className="h-80 rounded-xl border skeleton" />
            ))}
          </div>
        ) : items.length === 0 ? (
          <EmptyState
            title="No resources match your search"
            description="Try broadening your keywords or removing some filters to explore other campus equipment."
            actionLabel="Clear all filters"
            onAction={resetFilters}
          />
        ) : (
          <>
            <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-6">
              {items.map((item) => (
                <ResourceCard
                  key={item.id!}
                  id={item.id!}
                  title={item.title || ''}
                  description={item.description || ''}
                  categoryName={item.category_name || undefined}
                  locationName={item.location_name || ''}
                  status={item.status || 'AVAILABLE'}
                  imageUrl={item.primaryImage}
                  ownerName={item.owner_name || undefined}
                  minDurationMinutes={item.min_duration_minutes || undefined}
                  maxDurationMinutes={item.max_duration_minutes || undefined}
                  requiresSupervision={Boolean(item.requires_supervision)}
                  depositAmount={item.deposit_amount ?? undefined}
                />
              ))}
            </div>

            {totalPages > 1 && (
              <div className="flex items-center justify-between pt-4 border-t border-border text-xs">
                <span className="text-muted-foreground">
                  Page {page + 1} of {totalPages} ({totalCount} total)
                </span>
                <div className="flex items-center gap-2">
                  <Button
                    variant="outline"
                    size="sm"
                    disabled={page === 0}
                    onClick={() => setPage((p) => Math.max(0, p - 1))}
                    className="h-8 gap-1 text-xs"
                  >
                    <ChevronLeft className="h-3.5 w-3.5" /> Previous
                  </Button>
                  <Button
                    variant="outline"
                    size="sm"
                    disabled={page + 1 >= totalPages}
                    onClick={() => setPage((p) => p + 1)}
                    className="h-8 gap-1 text-xs"
                  >
                    Next <ChevronRight className="h-3.5 w-3.5" />
                  </Button>
                </div>
              </div>
            )}
          </>
        )}
      </div>
    </PageContainer>
  )
}
