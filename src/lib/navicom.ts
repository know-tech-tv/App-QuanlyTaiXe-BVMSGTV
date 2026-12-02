import { supabase } from './supabase'
export interface NavicomGpsState {
  lat: number | null
  lng: number | null
  speed_kph?: number | null
  heading?: number | null
  ignition?: boolean | null
  updated_at?: string | null
  address?: string | null
}

export interface NavicomCameraChannel {
  id: string
  label: string
  online?: boolean
  player_url?: string | null
  hls_url?: string | null
  snapshot_url?: string | null
  external_url?: string | null
}


export interface NavicomAccountVehicle {
  key: string
  device_id: string | null
  plate_number: string | null
  vehicle_name: string | null
  channel_count: number
}

export interface NavicomAccountVehiclesResponse {
  account_name?: string | null
  count: number
  channels_per_vehicle: number
  vehicles: NavicomAccountVehicle[]
  action?: string | null
}

export interface NavicomVehicleState {
  device_id: string
  online: boolean
  /** 'cmsv6-status': CMSV6 xác nhận online/offline thật; 'gps': chỉ suy ra từ độ mới GPS. */
  online_source?: 'cmsv6-status' | 'gps' | null
  /** Thời điểm thiết bị chuyển sang trạng thái online hiện tại (gateway theo dõi). */
  online_since?: string | null
  device_name?: string | null
  gps: NavicomGpsState
  channels: NavicomCameraChannel[]
  updated_at?: string | null
  source?: string | null
  message?: string | null
}

const gatewayBase = String(import.meta.env.VITE_NAVICOM_GATEWAY_URL ?? '/api/navicom').replace(/\/$/, '')

export function navicomGatewayConfigured() {
  return Boolean(gatewayBase)
}

/** v3.1: mỗi request tối đa 20 giây để không treo trang khi máy chủ CMSV6 chậm. */
export const NAVICOM_REQUEST_TIMEOUT_MS = 20_000

async function navicomFetch<T>(path: string, signal?: AbortSignal): Promise<T> {
  const headers: Record<string, string> = { Accept: 'application/json' }
  if (supabase) {
    const { data } = await supabase.auth.getSession()
    const token = data.session?.access_token
    if (token) headers.Authorization = `Bearer ${token}`
  }
  const controller = new AbortController()
  let timedOut = false
  const timer = window.setTimeout(() => { timedOut = true; controller.abort() }, NAVICOM_REQUEST_TIMEOUT_MS)
  const forwardAbort = () => controller.abort()
  if (signal?.aborted) controller.abort()
  signal?.addEventListener('abort', forwardAbort, { once: true })
  try {
    const response = await fetch(`${gatewayBase}${path}`, {
      method: 'GET',
      credentials: 'same-origin',
      headers,
      signal: controller.signal,
    })
    let body: unknown = null
    try { body = await response.json() } catch { /* ignore */ }
    if (!response.ok) {
      const message = body && typeof body === 'object' && 'message' in body ? String((body as { message?: unknown }).message ?? '') : ''
      throw new Error(message || `Navicom gateway trả về HTTP ${response.status}.`)
    }
    return body as T
  } catch (error) {
    if (timedOut) throw new Error('Máy chủ Navicom phản hồi quá chậm (hơn 20 giây). Hệ thống sẽ tự thử lại.')
    throw error
  } finally {
    window.clearTimeout(timer)
    signal?.removeEventListener('abort', forwardAbort)
  }
}

export function fetchNavicomHealth(signal?: AbortSignal) {
  return navicomFetch<{ ok: boolean; mode?: string; configured?: boolean; message?: string }>('/health', signal)
}

export function fetchNavicomVehicleState(deviceId: string, channelCount?: number | null, signal?: AbortSignal, options: { fresh?: boolean } = {}) {
  const count = Number(channelCount)
  const params = new URLSearchParams()
  if (Number.isFinite(count) && count > 0) params.set('channels', String(Math.round(count)))
  // fresh=1: nút "Làm mới" bỏ qua bộ nhớ đệm ngắn của gateway, hỏi thẳng CMSV6.
  if (options.fresh) params.set('fresh', '1')
  const query = params.toString() ? `?${params}` : ''
  return navicomFetch<NavicomVehicleState>(`/vehicle/${encodeURIComponent(deviceId)}${query}`, signal)
}

export function fetchNavicomAccountVehicles(signal?: AbortSignal) {
  return navicomFetch<NavicomAccountVehiclesResponse>('/vehicles', signal)
}
