-- Điều phối xe BVMSGTV v3.1.1 — API chỉ đọc cho Dashboard (Trung tâm điều hành).
--
-- Dashboard gọi:  POST {SUPABASE_URL}/rest/v1/rpc/dashboard_fleet
--                 headers: apikey: {ANON_KEY}, Content-Type: application/json
--                 body:    { "p_key": "<API key tạo ở bước 2>" }
-- và nhận: { at, vehicles: [...], trips: [...], drivers: [...], gps: [...] }.
-- GPS realtime và camera: GET {APP}/api/navicom/vehicle/{navicom_device_id} với header X-Dashboard-Key
-- (cổng Navicom kiểm khoá qua hàm dashboard_key_ok bên dưới).
--
-- Chỉ ĐỌC. Không trả tên / số điện thoại người liên hệ của chuyến, ảnh đồng hồ km, chi phí.
-- Khoá được lưu dạng băm SHA-256; bảng khoá không đọc được từ trình duyệt (bật RLS, không có policy).
--
-- Bước 1: chạy toàn bộ file này trong Supabase → SQL Editor.
-- Bước 2: tạo khoá (chỉ hiện MỘT lần, chép ngay):
--           select public.create_dashboard_api_key('Dashboard BVMSGTV');
-- Thu hồi: update public.dashboard_api_keys set active = false where name = 'Dashboard BVMSGTV';

create extension if not exists pgcrypto;

create table if not exists public.dashboard_api_keys (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  key_hash text not null unique,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  last_used_at timestamptz
);
alter table public.dashboard_api_keys enable row level security;
revoke all on public.dashboard_api_keys from anon, authenticated;

-- Tạo một khoá mới, trả về khoá (chỉ một lần). Chỉ chạy được trong SQL Editor (không cấp cho anon/authenticated).
create or replace function public.create_dashboard_api_key(p_name text default 'Dashboard')
returns text
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_key text := 'dpx_' || encode(gen_random_bytes(24), 'hex');
begin
  insert into public.dashboard_api_keys(name, key_hash)
  values (coalesce(nullif(trim(p_name), ''), 'Dashboard'), encode(digest(v_key, 'sha256'), 'hex'));
  return v_key;
end;
$$;
revoke all on function public.create_dashboard_api_key(text) from public, anon, authenticated;

-- Dữ liệu đội xe cho Dashboard: xe, chuyến từ hôm qua tới hết ngày mai (và mọi chuyến đang chạy),
-- tên tài xế của các chuyến đó, GPS Navicom mới nhất của chuyến đang chạy (6 giờ gần đây).
create or replace function public.dashboard_fleet(p_key text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, extensions
as $$
declare
  v_ok boolean;
  v_day timestamptz := date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh') at time zone 'Asia/Ho_Chi_Minh';
  v_trips jsonb;
begin
  select true into v_ok from public.dashboard_api_keys
   where active and key_hash = encode(digest(coalesce(p_key, ''), 'sha256'), 'hex');
  if v_ok is null then
    raise exception 'API key không hợp lệ hoặc đã bị thu hồi' using errcode = '28000';
  end if;

  select coalesce(jsonb_agg(to_jsonb(t) order by t.scheduled_start), '[]'::jsonb) into v_trips
  from (
    select id, vehicle_id, driver_id, purpose, pickup, destination, passenger_count, scheduled_start, expected_end,
           started_at, ended_at, status, current_lat, current_lng, location_updated_at
    from public.trips
    where status = 'active'
       or (scheduled_start >= v_day - interval '1 day' and scheduled_start < v_day + interval '2 day')
    order by scheduled_start
    limit 500
  ) t;

  return jsonb_build_object(
    'at', now(),
    'vehicles', (
      select coalesce(jsonb_agg(to_jsonb(v) order by v.vehicle_name), '[]'::jsonb) from (
        select id, plate_number, vehicle_name, vehicle_type, seats, status, image_url, odometer,
               registration_expiry, insurance_expiry, road_fee_expiry, next_maintenance_date, next_oil_change_date,
               next_oil_change_odometer, navicom_enabled, navicom_device_id, navicom_channel_count
        from public.vehicles
      ) v),
    'trips', v_trips,
    'drivers', (
      select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'full_name', p.full_name)), '[]'::jsonb)
      from public.profiles p
      where p.id in (select (x->>'driver_id')::uuid from jsonb_array_elements(v_trips) x)),
    'gps', (
      select coalesce(jsonb_agg(to_jsonb(g)), '[]'::jsonb) from (
        select distinct on (s.trip_id) s.trip_id, s.gps_at, s.latitude, s.longitude, s.speed_kph
        from public.trip_gps_samples s
        where s.gps_at >= now() - interval '6 hours'
          and s.trip_id in (select (x->>'id')::uuid from jsonb_array_elements(v_trips) x where x->>'status' = 'active')
        order by s.trip_id, s.gps_at desc
      ) g)
  );
end;
$$;
revoke all on function public.dashboard_fleet(text) from public;
grant execute on function public.dashboard_fleet(text) to anon, authenticated;

-- Cổng Navicom (server/navicom-gateway) hỏi hàm này để cho Dashboard xem GPS realtime và camera
-- bằng header X-Dashboard-Key, không cần phiên đăng nhập của người dùng.
create or replace function public.dashboard_key_ok(p_key text)
returns boolean
language sql
stable
security definer
set search_path = public, extensions
as $$
  select exists (select 1 from public.dashboard_api_keys
                  where active and key_hash = encode(digest(coalesce(p_key, ''), 'sha256'), 'hex'));
$$;
revoke all on function public.dashboard_key_ok(text) from public;
grant execute on function public.dashboard_key_ok(text) to anon, authenticated;
