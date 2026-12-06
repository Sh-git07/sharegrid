import React from 'react'
import { useQuery } from '@tanstack/react-query'
import { supabase } from '../lib/supabase'
import { useAuth } from '../features/auth/AuthContext'
import { Card, CardHeader, CardTitle, CardContent } from '../components/ui/card'
import { Badge } from '../components/ui/badge'
import { Button } from '../components/ui/button'
import {
  BarChart,
  Bar,
  XAxis,
  YAxis,
  Tooltip,
  ResponsiveContainer,
  PieChart,
  Pie,
  Cell,
} from 'recharts'
import { PageContainer } from '../components/PageContainer'
import {
  Clock,
  Calendar,
  ShieldAlert,
  FileCheck,
  TrendingUp,
  Activity,
  AlertTriangle,
  RotateCcw,
} from 'lucide-react'

interface DashboardStats {
  scope: 'CAMPUS' | 'PERSONAL'
  totalHours: number
  activeCount: number
  incidentCount: number
  verifiedCount: number
  categoryUsage: Array<{ name: string; fullName: string; hours: number }>
  statusData: Array<{ name: string; value: number }>
}

export function DashboardPage() {
  const { user, roles } = useAuth()
  const primaryRole = roles.includes('ADMIN')
    ? 'ADMIN'
    : roles.includes('MANAGER')
    ? 'MANAGER'
    : roles.includes('RESOURCE_OWNER')
    ? 'RESOURCE_OWNER'
    : 'REQUESTER'

  // Fetch all dashboard aggregates in ONE SECURITY DEFINER RPC
  const {
    data: stats,
    isLoading,
    isError,
    error,
    refetch,
  } = useQuery({
    queryKey: ['dashboard_metrics', user?.id, primaryRole],
    queryFn: async () => {
      const { data, error: rpcError } = await supabase.rpc('get_dashboard_stats')
      if (rpcError) throw rpcError
      return data as unknown as DashboardStats
    },
    enabled: !!user,
  })

  const COLORS = ['#1e3a5f', '#14b8a6', '#f59e0b', '#10b981', '#ef4444', '#8b5cf6']
  const isCampusScope = stats?.scope === 'CAMPUS'

  return (
    <PageContainer
      title="Facility Analytics & Utilization"
      description={
        isCampusScope
          ? 'Campus-wide 30-day utilization metrics, booking cycle distribution, and safety audit health.'
          : 'Your personal 30-day rolling utilization, active bookings, safety credentials, and incident summary.'
      }
      action={
        <div className="flex items-center gap-2">
          <Badge variant="secondary" className="text-[11px] font-semibold">
            {isCampusScope ? 'Campus-Wide Scope' : 'Personal Scope'}
          </Badge>
          <Badge variant="outline" className="text-xs font-semibold text-navy bg-white shadow-2xs">
            {primaryRole.replace('_', ' ')}
          </Badge>
        </div>
      }
    >
      <div className="space-y-8">
        {isError ? (
          <Card className="p-8 border-rose-200 bg-rose-50/50 text-center space-y-3">
            <AlertTriangle className="h-8 w-8 text-rose-600 mx-auto" />
            <h2 className="text-base font-bold text-rose-900">Unable to Load Dashboard Metrics</h2>
            <p className="text-xs text-rose-800 max-w-md mx-auto">
              {(error as Error)?.message || 'An unexpected database error occurred while loading utilization stats.'}
            </p>
            <Button
              variant="outline"
              size="sm"
              onClick={() => refetch()}
              className="border-rose-300 text-rose-800 hover:bg-rose-100 gap-1.5 text-xs"
            >
              <RotateCcw className="h-3.5 w-3.5" /> Retry
            </Button>
          </Card>
        ) : (
          <>
            {/* KPI Cards - matching skeleton height */}
            <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4">
              {/* Card 1: Total Utilization */}
              <Card className="p-5 border-border shadow-2xs h-[116px] flex flex-col justify-between">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-semibold text-muted-foreground uppercase tracking-wider">
                    {isCampusScope ? 'Campus Utilization' : 'Your Utilization'}
                  </span>
                  <div className="h-8 w-8 rounded-lg bg-navy-50 flex items-center justify-center text-navy-700">
                    <Clock className="h-4 w-4" />
                  </div>
                </div>
                {isLoading ? (
                  <div className="h-8 w-24 bg-muted/60 rounded animate-pulse my-0.5" />
                ) : (
                  <p className="text-2xl font-extrabold text-navy my-0.5 leading-8">
                    {stats?.totalHours || 0} hrs
                  </p>
                )}
                <span className="text-[11px] text-teal-700 font-medium block truncate">
                  {isCampusScope ? '30-day rolling campus window' : 'Your 30-day rolling window'}
                </span>
              </Card>

              {/* Card 2: Active Sessions */}
              <Card className="p-5 border-border shadow-2xs h-[116px] flex flex-col justify-between">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-semibold text-muted-foreground uppercase tracking-wider">
                    {isCampusScope ? 'Active Sessions' : 'Your Active Sessions'}
                  </span>
                  <div className="h-8 w-8 rounded-lg bg-teal-50 flex items-center justify-center text-teal-700">
                    <Calendar className="h-4 w-4" />
                  </div>
                </div>
                {isLoading ? (
                  <div className="h-8 w-20 bg-muted/60 rounded animate-pulse my-0.5" />
                ) : (
                  <p className="text-2xl font-extrabold text-teal-700 my-0.5 leading-8">
                    {stats?.activeCount || 0}
                  </p>
                )}
                <span className="text-[11px] text-muted-foreground font-medium block truncate">
                  Approved or checked-in now
                </span>
              </Card>

              {/* Card 3: Verified Qualifications */}
              <Card className="p-5 border-border shadow-2xs h-[116px] flex flex-col justify-between">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-semibold text-muted-foreground uppercase tracking-wider">
                    {isCampusScope ? 'Verified Credentials' : 'Your Credentials'}
                  </span>
                  <div className="h-8 w-8 rounded-lg bg-emerald-50 flex items-center justify-center text-emerald-700">
                    <FileCheck className="h-4 w-4" />
                  </div>
                </div>
                {isLoading ? (
                  <div className="h-8 w-20 bg-muted/60 rounded animate-pulse my-0.5" />
                ) : (
                  <p className="text-2xl font-extrabold text-emerald-700 my-0.5 leading-8">
                    {stats?.verifiedCount || 0}
                  </p>
                )}
                <span className="text-[11px] text-muted-foreground font-medium block truncate">
                  Active safety certifications
                </span>
              </Card>

              {/* Card 4: Open Incidents */}
              <Card className="p-5 border-border shadow-2xs h-[116px] flex flex-col justify-between">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-semibold text-muted-foreground uppercase tracking-wider">
                    {isCampusScope ? 'Open Incidents' : 'Your Open Incidents'}
                  </span>
                  <div className="h-8 w-8 rounded-lg bg-rose-50 flex items-center justify-center text-rose-700">
                    <ShieldAlert className="h-4 w-4" />
                  </div>
                </div>
                {isLoading ? (
                  <div className="h-8 w-20 bg-muted/60 rounded animate-pulse my-0.5" />
                ) : (
                  <p className="text-2xl font-extrabold text-rose-700 my-0.5 leading-8">
                    {stats?.incidentCount || 0}
                  </p>
                )}
                <span className="text-[11px] text-muted-foreground font-medium block truncate">
                  {isCampusScope ? 'Under review by lab management' : 'Reported or assigned to you'}
                </span>
              </Card>
            </div>

            {/* Charts Section - exact matching height */}
            <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
              {/* Category Utilization Bar Chart */}
              <Card className="p-5 border-border h-[348px] flex flex-col justify-between">
                <CardHeader className="p-0 pb-4 shrink-0">
                  <CardTitle className="text-base text-navy flex items-center gap-2">
                    <TrendingUp className="h-4 w-4 text-teal-600" />
                    {isCampusScope ? 'Campus Hours by Lab Domain (30d)' : 'Your Hours by Lab Domain (30d)'}
                  </CardTitle>
                </CardHeader>
                <CardContent className="p-0 h-64 flex-1">
                  {isLoading ? (
                    <div className="h-64 w-full rounded-lg bg-muted/40 animate-pulse flex flex-col items-center justify-center text-xs text-muted-foreground gap-2">
                      <div className="h-5 w-5 border-2 border-teal-600 border-t-transparent rounded-full animate-spin" />
                      <span>Loading lab domain metrics...</span>
                    </div>
                  ) : (
                    <ResponsiveContainer width="100%" height="100%">
                      <BarChart data={stats?.categoryUsage || []} margin={{ top: 10, right: 10, left: -20, bottom: 0 }}>
                        <XAxis dataKey="name" tick={{ fontSize: 11 }} />
                        <YAxis tick={{ fontSize: 11 }} />
                        <Tooltip
                          formatter={(val: any) => [`${val} hrs`, 'Usage']}
                          contentStyle={{ backgroundColor: '#fff', borderRadius: '8px', fontSize: '12px' }}
                        />
                        <Bar dataKey="hours" fill="#1e3a5f" radius={[4, 4, 0, 0]} />
                      </BarChart>
                    </ResponsiveContainer>
                  )}
                </CardContent>
              </Card>

              {/* Status Distribution Pie Chart */}
              <Card className="p-5 border-border h-[348px] flex flex-col justify-between">
                <CardHeader className="p-0 pb-4 shrink-0">
                  <CardTitle className="text-base text-navy flex items-center gap-2">
                    <Activity className="h-4 w-4 text-teal-600" />
                    {isCampusScope ? 'Campus Booking Status Distribution' : 'Your Booking Status Distribution'}
                  </CardTitle>
                </CardHeader>
                <CardContent className="p-0 h-64 flex-1">
                  {isLoading ? (
                    <div className="h-64 w-full rounded-lg bg-muted/40 animate-pulse flex flex-col items-center justify-center text-xs text-muted-foreground gap-2">
                      <div className="h-5 w-5 border-2 border-teal-600 border-t-transparent rounded-full animate-spin" />
                      <span>Loading cycle status distribution...</span>
                    </div>
                  ) : !stats?.statusData?.length ? (
                    <div className="h-64 w-full rounded-lg border border-dashed border-border flex items-center justify-center text-xs text-muted-foreground">
                      No booking history recorded yet.
                    </div>
                  ) : (
                    <ResponsiveContainer width="100%" height="100%">
                      <PieChart>
                        <Pie
                          data={stats?.statusData || []}
                          cx="50%"
                          cy="50%"
                          innerRadius={50}
                          outerRadius={80}
                          paddingAngle={4}
                          dataKey="value"
                          label={({ name, percent }: any) => `${name} ${(percent * 100).toFixed(0)}%`}
                        >
                          {(stats?.statusData || []).map((_, index) => (
                            <Cell key={`cell-${index}`} fill={COLORS[index % COLORS.length]} />
                          ))}
                        </Pie>
                        <Tooltip contentStyle={{ backgroundColor: '#fff', borderRadius: '8px', fontSize: '12px' }} />
                      </PieChart>
                    </ResponsiveContainer>
                  )}
                </CardContent>
              </Card>
            </div>
          </>
        )}
      </div>
    </PageContainer>
  )
}
