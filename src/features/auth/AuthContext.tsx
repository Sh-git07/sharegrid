import React, { createContext, useContext, useEffect, useState, useMemo, useRef, useCallback } from 'react'
import type { User, Session } from '@supabase/supabase-js'
import { supabase } from '../../lib/supabase'
import type { Database } from '../../lib/database.types'

type Profile = Database['public']['Tables']['profiles']['Row']

interface AuthContextType {
  user: User | null
  session: Session | null
  profile: Profile | null
  roles: string[]
  rolesError: string | null
  loading: boolean
  isRequester: boolean
  isOwner: boolean
  isManager: boolean
  isAdmin: boolean
  signIn: (email: string, password: string) => Promise<{ error: Error | null }>
  signOut: () => Promise<void>
  switchDemoUser: (role: 'requester' | 'owner' | 'manager' | 'admin') => Promise<void>
  refreshProfile: () => Promise<void>
}

const AuthContext = createContext<AuthContextType | undefined>(undefined)

const IS_DEMO_BUILD = import.meta.env.DEV && import.meta.env.VITE_DEMO_MODE === 'true'

export function AuthProvider({ children }: { children: React.ReactNode }) {
  const [user, setUser] = useState<User | null>(null)
  const [session, setSession] = useState<Session | null>(null)
  const [profile, setProfile] = useState<Profile | null>(null)
  const [roles, setRoles] = useState<string[]>([])
  const [rolesError, setRolesError] = useState<string | null>(null)
  const [loading, setLoading] = useState(true)

  const switchingRef = useRef(false)
  const inFlightFetchRef = useRef<{ key: string; promise: Promise<void> } | null>(null)
  const completedFetchKeyRef = useRef<string | null>(null)

  const fetchUserData = useCallback(
    async (currentUser: User | null, accessToken?: string | null, force = false) => {
      if (!currentUser) {
        inFlightFetchRef.current = null
        completedFetchKeyRef.current = null
        setProfile(null)
        setRoles([])
        setRolesError(null)
        setLoading(false)
        return
      }

      const fetchKey = `${currentUser.id}:${accessToken || 'session'}`

      if (!force) {
        if (completedFetchKeyRef.current === fetchKey) {
          setLoading(false)
          return
        }
        if (inFlightFetchRef.current && inFlightFetchRef.current.key === fetchKey) {
          await inFlightFetchRef.current.promise
          return
        }
      }

      const run = (async () => {
        try {
          const [
            { data: prof, error: profErr },
            { data: userRoles, error: rolesErr },
          ] = await Promise.all([
            supabase.from('profiles').select('*').eq('id', currentUser.id).maybeSingle(),
            supabase.from('user_roles').select('role').eq('user_id', currentUser.id),
          ])

          if (profErr) {
            console.error('Error fetching profile:', profErr.message)
          } else {
            setProfile(prof || null)
          }

          if (rolesErr) {
            console.error('Error fetching user roles:', rolesErr.message)
            setRoles([])
            setRolesError(rolesErr.message)
          } else {
            setRoles((userRoles || []).map((r) => r.role))
            setRolesError(null)
            if (!profErr) {
              completedFetchKeyRef.current = fetchKey
            }
          }
        } catch (err: any) {
          console.error('Error fetching user data:', err)
          setRoles([])
          setRolesError(err?.message || 'Failed to load user permissions')
        } finally {
          if (inFlightFetchRef.current?.key === fetchKey) {
            inFlightFetchRef.current = null
          }
          setLoading(false)
        }
      })()

      inFlightFetchRef.current = { key: fetchKey, promise: run }
      await run
    },
    []
  )

  useEffect(() => {
    let active = true
    let deferredTimer: ReturnType<typeof setTimeout> | null = null

    // Initial session fetch (deduped against INITIAL_SESSION event)
    supabase.auth.getSession().then(({ data: { session: initialSession }, error }) => {
      if (!active) return
      if (error) {
        console.error('Error reading session:', error.message)
        setLoading(false)
        return
      }
      setSession(initialSession)
      setUser(initialSession?.user ?? null)
      void fetchUserData(initialSession?.user ?? null, initialSession?.access_token)
    })

    // Synchronous listener callback: never await Supabase inside onAuthStateChange
    const {
      data: { subscription },
    } = supabase.auth.onAuthStateChange((event, nextSession) => {
      if (!active) return
      if (event === 'SIGNED_OUT' && switchingRef.current) {
        return
      }
      setSession(nextSession)
      setUser(nextSession?.user ?? null)
      const nextUser = nextSession?.user ?? null
      const nextToken = nextSession?.access_token ?? null
      if (deferredTimer) clearTimeout(deferredTimer)
      deferredTimer = setTimeout(() => {
        if (active) {
          void fetchUserData(nextUser, nextToken)
        }
      }, 0)
    })

    return () => {
      active = false
      if (deferredTimer) clearTimeout(deferredTimer)
      subscription.unsubscribe()
    }
  }, [fetchUserData])

  const signIn = useCallback(
    async (email: string, password: string) => {
      setLoading(true)
      const { data, error } = await supabase.auth.signInWithPassword({ email, password })
      if (error) {
        setLoading(false)
        return { error }
      }
      if (data.session?.user) {
        setUser(data.session.user)
        setSession(data.session)
        await fetchUserData(data.session.user, data.session.access_token)
      } else {
        setLoading(false)
      }
      return { error: null }
    },
    [fetchUserData]
  )

  const signOut = useCallback(async () => {
    setLoading(true)
    try {
      await supabase.auth.signOut()
    } finally {
      inFlightFetchRef.current = null
      completedFetchKeyRef.current = null
      setUser(null)
      setSession(null)
      setProfile(null)
      setRoles([])
      setRolesError(null)
      setLoading(false)
    }
  }, [])

  const switchDemoUser = useCallback(
    async (role: 'requester' | 'owner' | 'manager' | 'admin') => {
      if (!IS_DEMO_BUILD) {
        throw new Error('Demo role switching is only available in development demo mode.')
      }
      const DEMO_CREDENTIALS: Record<string, { email: string; password: string }> = {
        requester: { email: 'requester@sharegrid.demo', password: 'RequesterPass123!' },
        owner: { email: 'owner@sharegrid.demo', password: 'OwnerPass123!' },
        manager: { email: 'manager@sharegrid.demo', password: 'ManagerPass123!' },
        admin: { email: 'admin@sharegrid.demo', password: 'AdminPass123!' },
      }
      switchingRef.current = true
      setLoading(true)
      const creds = DEMO_CREDENTIALS[role]
      if (!creds) {
        setLoading(false)
        switchingRef.current = false
        return
      }
      try {
        await supabase.auth.signOut()
        completedFetchKeyRef.current = null
        const { data, error } = await supabase.auth.signInWithPassword(creds)
        if (error) {
          console.error('Demo switch error:', error)
          throw error
        }
        if (data.session?.user) {
          setUser(data.session.user)
          setSession(data.session)
          await fetchUserData(data.session.user, data.session.access_token)
        }
      } finally {
        switchingRef.current = false
        setLoading(false)
      }
    },
    [fetchUserData]
  )

  const refreshProfile = useCallback(async () => {
    if (user) {
      await fetchUserData(user, session?.access_token, true)
    }
  }, [fetchUserData, user, session?.access_token])

  const isRequester = roles.includes('REQUESTER')
  const isOwner = roles.includes('RESOURCE_OWNER')
  const isManager = roles.includes('MANAGER')
  const isAdmin = roles.includes('ADMIN')

  const value = useMemo(
    () => ({
      user,
      session,
      profile,
      roles,
      rolesError,
      loading,
      isRequester,
      isOwner,
      isManager,
      isAdmin,
      signIn,
      signOut,
      switchDemoUser,
      refreshProfile,
    }),
    [
      user,
      session,
      profile,
      roles,
      rolesError,
      loading,
      isRequester,
      isOwner,
      isManager,
      isAdmin,
      signIn,
      signOut,
      switchDemoUser,
      refreshProfile,
    ]
  )

  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>
}

export function useAuth() {
  const context = useContext(AuthContext)
  if (!context) {
    throw new Error('useAuth must be used within an AuthProvider')
  }
  return context
}
