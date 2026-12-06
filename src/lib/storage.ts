import { supabase } from './supabase'

export const MAX_UPLOAD_BYTES = 5 * 1024 * 1024 // 5 MB

export const ALLOWED_IMAGE_MIME_TYPES = ['image/jpeg', 'image/png', 'image/webp'] as const
export const ALLOWED_DOC_MIME_TYPES = [
  'image/jpeg',
  'image/png',
  'image/webp',
  'application/pdf',
] as const

export type StorageBucket = 'verification-docs' | 'condition-photos' | 'resource-images'

export function validateUploadFile(
  file: File,
  allowedMimeTypes: readonly string[],
  maxBytes = MAX_UPLOAD_BYTES
): string | null {
  if (!allowedMimeTypes.includes(file.type)) {
    const allowedLabels = allowedMimeTypes
      .map((t) => t.replace('image/', '').replace('application/', '').toUpperCase())
      .join(', ')
    return `Unsupported file type (${file.type || 'unknown'}). Allowed: ${allowedLabels}.`
  }

  if (file.size > maxBytes) {
    const maxMb = (maxBytes / (1024 * 1024)).toFixed(0)
    return `File size exceeds the ${maxMb} MB limit.`
  }

  return null
}

function sanitizeFileName(name: string): string {
  const cleaned = name.replace(/[^a-zA-Z0-9._-]/g, '_').replace(/_+/g, '_')
  return cleaned.slice(-80) || 'upload'
}

export async function uploadToBucket(
  bucket: StorageBucket,
  folderId: string,
  file: File
): Promise<string> {
  const allowed =
    bucket === 'verification-docs' ? ALLOWED_DOC_MIME_TYPES : ALLOWED_IMAGE_MIME_TYPES
  const validationError = validateUploadFile(file, allowed)
  if (validationError) {
    throw new Error(validationError)
  }

  const uniquePrefix =
    typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? crypto.randomUUID()
      : `${Date.now()}-${Math.random().toString(36).slice(2, 10)}`

  const objectPath = `${folderId}/${uniquePrefix}-${sanitizeFileName(file.name)}`

  const { error } = await supabase.storage.from(bucket).upload(objectPath, file, {
    contentType: file.type,
    upsert: false,
  })

  if (error) {
    throw new Error(`Upload failed: ${error.message}`)
  }

  return objectPath
}

export function isExternalUrl(pathOrUrl: string): boolean {
  return /^https?:\/\//i.test(pathOrUrl)
}

export async function resolveStorageDisplayUrl(
  bucket: StorageBucket,
  pathOrUrl: string,
  expiresInSeconds = 300
): Promise<string> {
  if (!pathOrUrl) return ''
  if (isExternalUrl(pathOrUrl)) {
    return pathOrUrl
  }

  if (bucket === 'resource-images') {
    const { data } = supabase.storage.from(bucket).getPublicUrl(pathOrUrl)
    return data.publicUrl
  }

  const { data, error } = await supabase.storage
    .from(bucket)
    .createSignedUrl(pathOrUrl, expiresInSeconds)

  if (error || !data?.signedUrl) {
    throw new Error(error?.message || 'Unable to generate signed file URL')
  }

  return data.signedUrl
}
