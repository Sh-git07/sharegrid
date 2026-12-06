import React, { useState, useEffect } from 'react'
import { Link, useNavigate, useLocation } from 'react-router-dom'
import { useAuth } from '../features/auth/AuthContext'
import { supabase } from '../lib/supabase'
import { DemoLoginPanel } from './DemoLoginPanel'
import { Footer } from './Footer'
import { Button } from './ui/button'
import { toast } from 'sonner'
import {
  Grid,
  Calendar,
  Inbox,
  AlertTriangle,
  LayoutDashboard,
  Shield,
  User,
  PlusCircle,
  LogOut,
  Bell,
  Check,
  ChevronRight,
  Menu,
  X,
} from 'lucide-react'

interface NotificationItem {
  id: string
  title: string
  message: string
  is_read: boolean
  created_at: string
}

interface AppShellProps {
  children: React.ReactNode
}

interface NavItem {
  label: string
  path: string
  icon: React.ComponentType<{ className?: string }>
}

export function AppShell({ children }: AppShellProps) {
  const { user, profile, roles, loading, signOut, isOwner, isManager, isAdmin } = useAuth()
  const navigate = useNavigate()
  const location = useLocation()

  const [unreadCount, setUnreadCount] = useState(0)
  const [notifications, setNotifications] = useState<NotificationItem[]>([])
  const [showNotifMenu, setShowNotifMenu] = useState(false)
  const [mobileNavOpen, setMobileNavOpen] = useState(false)

  // Close mobile drawer on route change
  useEffect(() => {
    setMobileNavOpen(false)
    setShowNotifMenu(false)
  }, [location.pathname])

  // Fetch notifications for logged-in user
  useEffect(() => {
    if (!user) {
      setUnreadCount(0)
      setNotifications([])
      return
    }

    const fetchNotifications = async () => {
      const { data, error } = await supabase
        .from('notifications')
        .select('*')
        .eq('recipient_id', user.id)
        .order('created_at', { ascending: false })
        .limit(10)

      if (error) {
        console.error('Failed to load notifications:', error.message)
        return
      }

      if (data) {
        setNotifications(data as NotificationItem[])
        setUnreadCount(data.filter((n) => !n.is_read).length)
      }
    }

    fetchNotifications()

    const channel = supabase
      .channel(`public:notifications:${user.id}`)
      .on(
        'postgres_changes',
        { event: 'INSERT', schema: 'public', table: 'notifications', filter: `recipient_id=eq.${user.id}` },
        (payload) => {
          setNotifications((prev) => [payload.new as NotificationItem, ...prev.slice(0, 9)])
          setUnreadCount((c) => c + 1)
        }
      )
      .subscribe()

    return () => {
      supabase.removeChannel(channel)
    }
  }, [user])

  const markAllRead = async () => {
    if (!user) return
    const { error } = await supabase
      .from('notifications')
      .update({ is_read: true })
      .eq('recipient_id', user.id)
    if (error) {
      toast.error(error.message || 'Failed to mark notifications as read')
      return
    }
    setNotifications((prev) => prev.map((n) => ({ ...n, is_read: true })))
    setUnreadCount(0)
  }

  const handleLogout = async () => {
    await signOut()
    navigate('/login')
  }

  const primaryRole = roles.includes('ADMIN')
    ? 'ADMIN'
    : roles.includes('MANAGER')
    ? 'MANAGER'
    : roles.includes('RESOURCE_OWNER')
    ? 'RESOURCE_OWNER'
    : 'REQUESTER'

  const formatRoleTitle = (role: string) => {
    switch (role) {
      case 'RESOURCE_OWNER':
        return 'Resource Owner'
      case 'MANAGER':
        return 'Facility Manager'
      case 'ADMIN':
        return 'Campus Admin'
      default:
        return 'Requester'
    }
  }

  const navItems: NavItem[] = [
    { label: 'Marketplace', path: '/resources', icon: Grid },
    { label: 'My Bookings', path: '/bookings', icon: Calendar },
  ]

  if (isOwner || isManager || isAdmin) {
    navItems.push({ label: 'Review Inbox', path: '/review', icon: Inbox })
  }

  if (isOwner || isAdmin) {
    navItems.push({ label: 'List Resource', path: '/owner/resources/new', icon: PlusCircle })
  }

  if (isManager || isAdmin) {
    navItems.push({ label: 'Admin & Queue', path: '/admin', icon: Shield })
  }

  navItems.push(
    { label: 'Incidents', path: '/incidents', icon: AlertTriangle },
    { label: 'Analytics Dashboard', path: '/dashboard', icon: LayoutDashboard },
    { label: 'Profile & Safety', path: '/profile', icon: User }
  )

  const isDemoMode = import.meta.env.DEV && import.meta.env.VITE_DEMO_MODE === 'true'
  const showSidebar = Boolean(user || isDemoMode)

  const renderSidebarBody = () => (
    <>
      <div className="p-4 space-y-4">
        {/* Active Role Card */}
        <div className="px-3.5 py-3 rounded-xl bg-navy-50/80 border border-navy-100 h-[68px] flex flex-col justify-between">
          <div className="flex items-center justify-between">
            <span className="text-[10px] font-bold uppercase tracking-wider text-muted-foreground">
              Active Session
            </span>
            <span className="h-2 w-2 rounded-full bg-teal-500 animate-pulse" />
          </div>
          <p className="text-xs font-bold text-navy truncate">{formatRoleTitle(primaryRole)}</p>
          <p className="text-[11px] text-muted-foreground truncate">
            {profile?.full_name || user?.email || 'Guest / Demo'}
          </p>
        </div>

        {/* Mobile/Tablet Demo Switcher inside drawer */}
        {isDemoMode && (
          <div className="lg:hidden">
            <DemoLoginPanel compact />
          </div>
        )}

        {/* Navigation Items */}
        <nav className="space-y-1">
          {navItems.map((item) => {
            const Icon = item.icon
            const active =
              location.pathname === item.path ||
              (item.path !== '/' && location.pathname.startsWith(item.path + '/'))
            return (
              <Link
                key={item.path}
                to={item.path}
                onClick={() => setMobileNavOpen(false)}
                className={`h-10 flex items-center justify-between px-3 rounded-lg text-xs font-semibold transition-colors ${
                  active
                    ? 'bg-navy text-white shadow-2xs'
                    : 'text-muted-foreground hover:text-navy hover:bg-navy-50/60'
                }`}
              >
                <div className="flex items-center gap-2.5 min-w-0">
                  <Icon className={`h-4 w-4 shrink-0 ${active ? 'text-teal-300' : 'text-muted-foreground'}`} />
                  <span className="truncate">{item.label}</span>
                </div>
                {active && <ChevronRight className="h-3 w-3 text-teal-300 shrink-0" />}
              </Link>
            )
          })}
        </nav>
      </div>

      {/* Sidebar Bottom: Tenant Badge */}
      <div className="p-4 border-t border-border bg-muted/20 h-16 flex flex-col justify-center">
        <div className="flex items-center justify-between mb-1">
          <span className="text-[11px] font-bold text-navy">Tenant</span>
          <span className="text-[10px] bg-teal-100 text-teal-800 font-semibold px-2 py-0.5 rounded-full">
            Active
          </span>
        </div>
        <p className="text-[11px] text-muted-foreground truncate">Shikha's Organisation</p>
      </div>
    </>
  )

  return (
    <div className="min-h-screen flex flex-col bg-cream" data-testid="app-shell">
      {/* Top Header: fixed h-16, responsive slots with no horizontal overflow */}
      <header
        className="sticky top-0 z-40 w-full border-b border-border bg-white/95 backdrop-blur-sm shadow-2xs h-16 shrink-0 flex items-center"
        data-testid="app-header"
      >
        <div className="w-full px-3 sm:px-6 lg:px-8 flex items-center justify-between gap-2 max-w-7xl mx-auto min-w-0">
          {/* Left: Mobile Hamburger + Brand */}
          <div className="flex items-center gap-2 sm:gap-3 min-w-0">
            {showSidebar && (
              <button
                type="button"
                onClick={() => setMobileNavOpen((prev) => !prev)}
                className="md:hidden p-2 -ml-1 rounded-lg text-navy hover:bg-muted/60 transition-colors shrink-0"
                aria-label="Toggle navigation menu"
                data-testid="mobile-menu-toggle"
              >
                {mobileNavOpen ? <X className="h-5 w-5" /> : <Menu className="h-5 w-5" />}
              </button>
            )}

            <Link to="/" className="flex items-center gap-2 group min-w-0">
              <div className="h-8 w-8 sm:h-9 sm:w-9 rounded-lg bg-navy flex items-center justify-center text-white shadow-xs group-hover:bg-teal-700 transition-colors shrink-0">
                <Grid className="h-4 w-4 sm:h-5 sm:w-5" />
              </div>
              <div className="flex items-center min-w-0">
                <span className="text-lg sm:text-xl font-bold tracking-tight text-navy truncate">
                  ShareGrid
                </span>
                <span className="hidden sm:inline-block ml-2 text-[11px] font-medium text-teal-700 bg-teal-50 px-2 py-0.5 rounded-full border border-teal-200 whitespace-nowrap">
                  Shikha's Organisation
                </span>
              </div>
            </Link>
          </div>

          {/* Right Section: responsive on mobile, fixed slots on desktop */}
          <div className="flex items-center gap-1.5 sm:gap-3 shrink-0">
            {user || isDemoMode ? (
              <>
                {/* Desktop Demo Switcher Slot (collapses into drawer below lg) */}
                <div className="hidden lg:block shrink-0 min-w-[280px]">
                  <DemoLoginPanel compact />
                </div>

                {/* Role Badge Slot (hidden on < sm, fixed w-40 on md+) */}
                <div className="hidden sm:flex sm:w-36 md:w-40 shrink-0 items-center justify-end">
                  <span
                    className="w-full truncate text-xs font-semibold px-2.5 py-1 rounded-full bg-navy-50 text-navy border border-navy-200 text-center"
                    title={formatRoleTitle(primaryRole)}
                  >
                    {formatRoleTitle(primaryRole)}
                  </span>
                </div>

                {/* Notification Bell Slot with Absolute Overlay Badge */}
                <div className="w-9 h-9 shrink-0 relative flex items-center justify-center">
                  <button
                    onClick={() => setShowNotifMenu(!showNotifMenu)}
                    className="p-2 rounded-lg text-muted-foreground hover:text-navy hover:bg-muted/60 transition-colors focus:outline-none"
                    aria-label="Notifications"
                  >
                    <Bell className="h-5 w-5" />
                  </button>
                  {unreadCount > 0 && (
                    <span className="absolute -top-1 -right-1 flex h-4 w-4 items-center justify-center rounded-full bg-rose-500 text-[10px] font-bold text-white ring-2 ring-white pointer-events-none">
                      {unreadCount}
                    </span>
                  )}

                  {showNotifMenu && (
                    <div className="absolute right-0 top-10 w-[calc(100vw-2rem)] max-w-sm sm:w-96 rounded-xl border bg-card p-3 shadow-lg z-50 animate-in fade-in-50">
                      <div className="flex items-center justify-between pb-2 mb-2 border-b border-border">
                        <span className="text-sm font-semibold text-navy">Notifications</span>
                        {unreadCount > 0 && (
                          <button
                            onClick={markAllRead}
                            className="text-xs text-teal-700 hover:underline flex items-center gap-1"
                          >
                            <Check className="h-3 w-3" /> Mark all read
                          </button>
                        )}
                      </div>

                      <div className="max-h-72 overflow-y-auto space-y-2">
                        {notifications.length === 0 ? (
                          <p className="text-xs text-muted-foreground text-center py-6">No notifications yet</p>
                        ) : (
                          notifications.map((n) => (
                            <div
                              key={n.id}
                              className={`p-2.5 rounded-lg text-xs transition-colors ${
                                n.is_read ? 'bg-muted/30 text-muted-foreground' : 'bg-navy-50/70 text-navy font-medium'
                              }`}
                            >
                              <p className="font-semibold">{n.title}</p>
                              <p className="mt-0.5 text-[11px] leading-relaxed">{n.message}</p>
                            </div>
                          ))
                        )}
                      </div>
                    </div>
                  )}
                </div>

                {/* User Menu Slot */}
                <div className="w-10 md:w-36 shrink-0 flex items-center gap-2 justify-end">
                  <Link
                    to="/profile"
                    className="flex items-center gap-2 p-1 rounded-lg hover:bg-muted/60 transition-colors"
                    title={profile?.full_name || user?.email || 'Profile'}
                  >
                    <div className="h-8 w-8 rounded-full bg-navy-100 border border-navy-200 flex items-center justify-center text-xs font-bold text-navy-800 shrink-0">
                      {profile?.full_name?.charAt(0) || user?.email?.charAt(0).toUpperCase() || 'U'}
                    </div>
                    <span className="truncate max-w-[84px] text-xs font-medium text-navy hidden md:inline-block">
                      {profile?.full_name?.split(' ')[0] || user?.email?.split('@')[0] || 'Member'}
                    </span>
                  </Link>
                </div>

                {/* Logout Button Slot */}
                {user && (
                  <div className="w-8 h-8 shrink-0 flex items-center justify-center">
                    <button
                      onClick={handleLogout}
                      className="p-1.5 rounded-lg text-muted-foreground hover:text-rose-600 hover:bg-rose-50 transition-colors"
                      title="Sign Out"
                    >
                      <LogOut className="h-4 w-4" />
                    </button>
                  </div>
                )}
              </>
            ) : (
              <div className="flex items-center gap-1.5 sm:gap-2 shrink-0">
                <Link
                  to="/resources"
                  className="hidden sm:inline-block text-xs font-semibold text-muted-foreground hover:text-navy px-2.5 py-1.5"
                >
                  Marketplace
                </Link>
                <Link to="/login">
                  <Button size="sm" variant="outline" className="text-xs h-8 px-2.5 sm:px-3">
                    Sign In
                  </Button>
                </Link>
                <Link to="/register">
                  <Button size="sm" className="bg-navy hover:bg-navy-800 text-xs h-8 px-2.5 sm:px-3">
                    Register
                  </Button>
                </Link>
              </div>
            )}
          </div>
        </div>
      </header>

      {/* Mobile Slide-over Drawer (under md) */}
      {showSidebar && mobileNavOpen && (
        <div className="fixed inset-0 z-50 md:hidden flex" data-testid="mobile-drawer">
          <div
            className="fixed inset-0 bg-black/40 backdrop-blur-[1px]"
            onClick={() => setMobileNavOpen(false)}
          />
          <aside className="relative z-10 w-64 max-w-[85vw] bg-white border-r border-border flex flex-col justify-between h-full overflow-y-auto shadow-xl">
            <div className="h-16 px-4 border-b border-border flex items-center justify-between shrink-0">
              <span className="text-sm font-bold text-navy">Navigation</span>
              <button
                type="button"
                onClick={() => setMobileNavOpen(false)}
                className="p-1.5 rounded-lg text-muted-foreground hover:text-navy"
                aria-label="Close navigation menu"
                data-testid="mobile-drawer-close"
              >
                <X className="h-4 w-4" />
              </button>
            </div>
            <div className="flex-1 flex flex-col justify-between">{renderSidebarBody()}</div>
          </aside>
        </div>
      )}

      {/* Main Shell Container */}
      <div className="flex flex-1 min-h-0">
        {/* Desktop Sidebar: hidden on mobile, fixed w-64 shrink-0 on md+ */}
        {showSidebar && (
          <aside
            className="hidden md:flex w-64 shrink-0 border-r border-border bg-white flex-col justify-between"
            data-testid="app-sidebar"
          >
            {renderSidebarBody()}
          </aside>
        )}

        {/* Main Content Area (min-w-0 flex-1) */}
        <main className="min-w-0 flex-1 flex flex-col bg-cream" data-testid="app-main">
          <div className="flex-1">
            {loading && !user ? (
              <div className="w-full max-w-7xl mx-auto px-4 sm:px-8 py-8 space-y-6 animate-pulse">
                <div className="h-14 bg-muted/60 rounded-xl" />
                <div className="grid grid-cols-1 sm:grid-cols-4 gap-4">
                  {[1, 2, 3, 4].map((i) => (
                    <div key={i} className="h-28 bg-muted/40 rounded-xl" />
                  ))}
                </div>
                <div className="h-64 bg-muted/30 rounded-xl" />
              </div>
            ) : (
              children
            )}
          </div>
          <Footer />
        </main>
      </div>
    </div>
  )
}
