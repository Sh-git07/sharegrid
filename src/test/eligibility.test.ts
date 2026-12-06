import { describe, it, expect } from 'vitest'
import { evaluateEligibility, calculateRolling30DayUsageHours } from '../lib/eligibility'

const mockProfile = {
  id: 'user-123',
  institution_id: 'inst-1',
  email: 'student@shikhaoorg.edu',
  full_name: 'Aarav Sharma',
  avatar_url: null,
  department: 'Robotics',
  student_staff_id: 'UG-001',
  phone: null,
  is_demo: false,
  created_at: null,
  updated_at: null,
}

const mockResource = {
  id: 'res-3d',
  institution_id: 'inst-1',
  owner_id: 'owner-1',
  manager_id: 'mgr-1',
  category_id: 'cat-1',
  title: 'Ultimaker S5 3D Printer',
  description: 'Prototyping printer',
  resource_type: 'EQUIPMENT' as const,
  location_name: 'FabLab',
  quantity: 1,
  status: 'AVAILABLE' as const,
  is_published: true,
  is_exclusive: true,
  min_duration_minutes: 60,
  max_duration_minutes: 480,
  buffer_minutes: 30,
  min_notice_hours: 2,
  max_advance_days: 14,
  operating_hours: { days: [1, 2, 3, 4, 5], start: '08:00', end: '20:00' },
  rules: 'Clean bed',
  cancellation_policy: '2h notice',
  deposit_amount: 0,
  requires_supervision: false,
  max_rolling_hours_30d: 25,
  is_demo: false,
  created_at: null,
  updated_at: null,
}

const mockRequirement = {
  id: 'req-1',
  resource_id: 'res-3d',
  requirement_type: 'TRAINING' as const,
  title: '3D Printer Safety Certification',
  description: 'Must pass 3D printer safety',
  training_course_code: 'SAFE-3D-101',
  created_at: null,
}

describe('Eligibility Engine', () => {
  it('returns INELIGIBLE when required safety training is missing', () => {
    const res = evaluateEligibility(mockProfile, mockResource, [mockRequirement], [], 0)
    expect(res.eligible).toBe(false)
    expect(res.verificationStatus).toBe('INELIGIBLE')
    expect(res.missing).toHaveLength(1)
    expect(res.missing[0].title).toBe('3D Printer Safety Certification')
    expect(res.nextSteps[0]).toContain('Submit 3D Printer Safety Certification')
  })

  it('returns ELIGIBLE when verified valid training record exists', () => {
    const verifiedRecord = {
      id: 'tr-1',
      user_id: 'user-123',
      course_name: '3D Printer Safety',
      course_code: 'SAFE-3D-101',
      certificate_url: 'https://shikhaoorg.edu/cert.pdf',
      verification_status: 'VERIFIED' as const,
      issued_at: new Date().toISOString(),
      expires_at: new Date(Date.now() + 100 * 24 * 3600 * 1000).toISOString(),
      reviewer_notes: null,
      reviewer_id: 'mgr-1',
      is_demo: false,
      created_at: null,
      updated_at: null,
    }

    const res = evaluateEligibility(mockProfile, mockResource, [mockRequirement], [verifiedRecord], 5)
    expect(res.eligible).toBe(true)
    expect(res.verificationStatus).toBe('ELIGIBLE')
    expect(res.satisfied).toHaveLength(2) // Institution + Training
    expect(res.missing).toHaveLength(0)
  })

  it('returns INELIGIBLE when qualification has expired', () => {
    const expiredRecord = {
      id: 'tr-expired',
      user_id: 'user-123',
      course_name: '3D Printer Safety',
      course_code: 'SAFE-3D-101',
      certificate_url: 'https://shikhaoorg.edu/cert.pdf',
      verification_status: 'VERIFIED' as const,
      issued_at: new Date(Date.now() - 400 * 24 * 3600 * 1000).toISOString(),
      expires_at: new Date(Date.now() - 5 * 24 * 3600 * 1000).toISOString(), // Expired 5 days ago
      reviewer_notes: null,
      reviewer_id: 'mgr-1',
      is_demo: false,
      created_at: null,
      updated_at: null,
    }

    const res = evaluateEligibility(mockProfile, mockResource, [mockRequirement], [expiredRecord], 0)
    expect(res.eligible).toBe(false)
    expect(res.verificationStatus).toBe('INELIGIBLE')
  })

  it('flags pending training verification accurately', () => {
    const pendingRecord = {
      id: 'tr-pending',
      user_id: 'user-123',
      course_name: '3D Printer Safety',
      course_code: 'SAFE-3D-101',
      certificate_url: 'https://shikhaoorg.edu/cert.pdf',
      verification_status: 'PENDING' as const,
      issued_at: new Date().toISOString(),
      expires_at: null,
      reviewer_notes: null,
      reviewer_id: null,
      is_demo: false,
      created_at: null,
      updated_at: null,
    }

    const res = evaluateEligibility(mockProfile, mockResource, [mockRequirement], [pendingRecord], 0)
    expect(res.eligible).toBe(false)
    expect(res.missing[0].status).toBe('PENDING_REVIEW')
    expect(res.nextSteps[0]).toContain('Awaiting manager verification')
  })

  it('blocks user when rolling 30-day hours cap is exceeded', () => {
    const verifiedRecord = {
      id: 'tr-1',
      user_id: 'user-123',
      course_name: '3D Printer Safety',
      course_code: 'SAFE-3D-101',
      certificate_url: 'https://shikhaoorg.edu/cert.pdf',
      verification_status: 'VERIFIED' as const,
      issued_at: new Date().toISOString(),
      expires_at: new Date(Date.now() + 100 * 24 * 3600 * 1000).toISOString(),
      reviewer_notes: null,
      reviewer_id: null,
      is_demo: false,
      created_at: null,
      updated_at: null,
    }

    // Cap is 25 hours; user has 26 hours
    const res = evaluateEligibility(mockProfile, mockResource, [mockRequirement], [verifiedRecord], 26)
    expect(res.eligible).toBe(false)
    expect(res.missing.some((m) => m.type === 'USAGE_CAP')).toBe(true)
  })

  it('allows booking when existing + requested hours is exactly at the 30-day limit', () => {
    const verifiedRecord = {
      id: 'tr-1',
      user_id: 'user-123',
      course_name: '3D Printer Safety',
      course_code: 'SAFE-3D-101',
      certificate_url: 'user-123/cert.pdf',
      verification_status: 'VERIFIED' as const,
      issued_at: new Date().toISOString(),
      expires_at: new Date(Date.now() + 100 * 24 * 3600 * 1000).toISOString(),
      reviewer_notes: null,
      reviewer_id: null,
      is_demo: false,
      created_at: null,
      updated_at: null,
    }

    // 20 existing + 5 requested = 25 (cap is 25) -> ELIGIBLE
    const res = evaluateEligibility(mockProfile, mockResource, [mockRequirement], [verifiedRecord], 20, 5)
    expect(res.eligible).toBe(true)
    expect(res.missing.some((m) => m.type === 'USAGE_CAP')).toBe(false)
  })

  it('blocks booking when existing + requested hours is one minute over the 30-day limit', () => {
    const verifiedRecord = {
      id: 'tr-1',
      user_id: 'user-123',
      course_name: '3D Printer Safety',
      course_code: 'SAFE-3D-101',
      certificate_url: 'user-123/cert.pdf',
      verification_status: 'VERIFIED' as const,
      issued_at: new Date().toISOString(),
      expires_at: new Date(Date.now() + 100 * 24 * 3600 * 1000).toISOString(),
      reviewer_notes: null,
      reviewer_id: null,
      is_demo: false,
      created_at: null,
      updated_at: null,
    }

    // 20 existing + 5h 1m requested = 25.0167 > 25 -> INELIGIBLE
    const oneMinuteOver = 5 + 1 / 60
    const res = evaluateEligibility(mockProfile, mockResource, [mockRequirement], [verifiedRecord], 20, oneMinuteOver)
    expect(res.eligible).toBe(false)
    expect(res.missing.some((m) => m.type === 'USAGE_CAP')).toBe(true)
  })

  it('excludes cancelled and rejected bookings from 30-day rolling usage hours', () => {
    const now = new Date()
    const recentIso = new Date(now.getTime() - 2 * 24 * 3600 * 1000).toISOString()
    const staleIso = new Date(now.getTime() - 35 * 24 * 3600 * 1000).toISOString()

    const hours = calculateRolling30DayUsageHours(
      [
        { duration_hours: 12, is_cancelled: false, booking_status: 'COMPLETED', recorded_at: recentIso },
        { duration_hours: 8, is_cancelled: false, booking_status: 'APPROVED', recorded_at: recentIso },
        { duration_hours: 10, is_cancelled: true, booking_status: 'CANCELLED', recorded_at: recentIso },
        { duration_hours: 6, is_cancelled: false, booking_status: 'REJECTED', recorded_at: recentIso },
        { duration_hours: 9, is_cancelled: false, booking_status: 'COMPLETED', recorded_at: staleIso },
      ],
      now
    )

    expect(hours).toBe(20)
  })
})

