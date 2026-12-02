-- BVMSGTV v3.1.0 — CHUYẾN VỀ TỰ ĐỘNG + CHUYẾN NHANH (BÁO CÁO SAU)
--
-- 1) Điều phối giao chuyến đi → hệ thống tạo luôn chuyến về (cùng xe, cùng tài xế,
--    đảo điểm đón/điểm đến). Chuyến về đi theo chuyến đi:
--      - Hành chính duyệt chuyến đi   → chuyến về cũng được duyệt.
--      - Tài xế nhận chuyến đi        → chuyến về cũng được nhận.
--      - Chuyến đi bị hủy/không duyệt → chuyến về chưa chạy cũng bị hủy.
--    Tài xế kết thúc chuyến đi rồi bấm "Nối chuyến" để chạy chuyến về, không chụp lại KM đầu.
-- 2) Chuyến nhanh của tài xế: tạo chuyến đột xuất chưa cần nhập lý do,
--    sau đó bổ sung báo cáo cho Hành chính (adhoc_report + adhoc_reported_at).
--
-- Chạy sau migrate-v3.0.0-trip-chaining.sql. Idempotent: chạy lại an toàn.

begin;

alter table public.trips
  add column if not exists return_of_trip_id uuid references public.trips(id) on delete cascade,
  add column if not exists adhoc_report text,
  add column if not exists adhoc_reported_at timestamptz;

-- Mỗi chuyến đi chỉ có đúng một chuyến về.
create unique index if not exists trips_return_of_unique
  on public.trips(return_of_trip_id)
  where return_of_trip_id is not null;

-- Chuyến đột xuất cũ đã có lý do ngay khi tạo → coi như đã báo cáo.
-- Tắt trigger người dùng trong lúc backfill để protect_trip_update không chặn.
alter table public.trips disable trigger user;
update public.trips
   set adhoc_reported_at = coalesce(created_at, now())
 where is_adhoc = true
   and adhoc_reported_at is null
   and coalesce(trim(adhoc_reason), '') <> '';
alter table public.trips enable trigger user;

-- ---------------------------------------------------------------------------
-- A. Chuyến đột xuất: lý do không còn bắt buộc lúc tạo (chuyến nhanh, báo cáo sau)
-- ---------------------------------------------------------------------------
create or replace function public.validate_adhoc_trip_insert()
returns trigger
language plpgsql
security definer set search_path = public
as $$
declare
  role_name text := public.current_role();
  vehicle_state text;
begin
  if coalesce(new.is_adhoc, false) = false then
    if role_name = 'driver' then
      raise exception 'Tài xế chỉ được tạo chuyến đột xuất';
    end if;
    new.adhoc_reason := null;
    new.adhoc_report_status := null;
    new.adhoc_reviewer_id := null;
    new.adhoc_reviewed_at := null;
    new.adhoc_review_note := null;
    new.adhoc_report := null;
    new.adhoc_reported_at := null;
    return new;
  end if;

  if role_name is distinct from 'driver' then
    raise exception 'Chỉ tài khoản Tài xế được tạo chuyến đột xuất';
  end if;
  if new.driver_id is distinct from auth.uid() or new.created_by is distinct from auth.uid() then
    raise exception 'Chuyến đột xuất phải do chính tài xế tạo và thực hiện';
  end if;
  if new.scheduled_start < now() - interval '2 hours' or new.scheduled_start > now() + interval '12 hours' then
    raise exception 'Giờ xuất phát chuyến đột xuất phải trong khoảng 2 giờ trước đến 12 giờ tới';
  end if;
  if new.return_of_trip_id is not null then
    raise exception 'Chuyến đột xuất không được gắn làm chuyến về';
  end if;

  select status into vehicle_state from public.vehicles where id = new.vehicle_id;
  if not found then raise exception 'Không tìm thấy xe'; end if;
  if vehicle_state in ('maintenance','out_of_service') then
    raise exception 'Xe đang sửa chữa hoặc ngừng sử dụng, không thể tạo chuyến đột xuất';
  end if;

  if exists (
    select 1 from public.trips t
    where t.driver_id = auth.uid() and t.status in ('ready','active')
  ) then
    raise exception 'Bạn đang có chuyến sẵn sàng hoặc đang chạy. Hãy hoàn tất chuyến đó trước khi tạo chuyến đột xuất';
  end if;

  -- Chuyến đột xuất đi thẳng tới bước tài xế đã nhận, bỏ qua duyệt trước.
  new.status := 'accepted';
  new.approval_mode := 'driver_adhoc';
  new.approved_plan := false;
  new.vehicle_request_id := null;
  new.fleet_reviewer_id := null;
  new.fleet_reviewed_at := null;
  new.director_reviewer_id := null;
  new.director_reviewed_at := null;
  new.approval_rejection_reason := null;
  new.checklist_completed := false;
  new.start_odometer := null;
  new.end_odometer := null;
  new.start_odometer_image_url := null;
  new.end_odometer_image_url := null;
  new.started_at := null;
  new.ended_at := null;
  new.adhoc_reason := nullif(trim(coalesce(new.adhoc_reason, '')), '');
  new.adhoc_report := null;
  -- Có lý do ngay lúc tạo = đã báo cáo; chuyến nhanh để trống thì báo cáo sau.
  new.adhoc_reported_at := case when new.adhoc_reason is null then null else now() end;
  new.adhoc_report_status := 'pending_review';
  new.adhoc_reviewer_id := null;
  new.adhoc_reviewed_at := null;
  new.adhoc_review_note := null;
  return new;
end;
$$;

drop trigger if exists validate_adhoc_trip_insert_trigger on public.trips;
create trigger validate_adhoc_trip_insert_trigger before insert on public.trips
for each row execute function public.validate_adhoc_trip_insert();

-- ---------------------------------------------------------------------------
-- B. Tài xế bổ sung báo cáo chuyến nhanh / giải trình cho Hành chính
-- ---------------------------------------------------------------------------
create or replace function public.submit_adhoc_report(p_trip uuid, p_report text)
returns public.trips
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  target public.trips%rowtype;
  content text := trim(coalesce(p_report, ''));
begin
  if me is null then raise exception 'Cần đăng nhập để gửi báo cáo'; end if;
  if length(content) < 5 then raise exception 'Nội dung báo cáo quá ngắn'; end if;
  if length(content) > 2000 then raise exception 'Nội dung báo cáo tối đa 2000 ký tự'; end if;

  select * into target from public.trips where id = p_trip for update;
  if not found then raise exception 'Không tìm thấy chuyến'; end if;
  if target.driver_id <> me then raise exception 'Chỉ tài xế thực hiện chuyến được gửi báo cáo'; end if;
  if not target.is_adhoc then raise exception 'Chỉ chuyến nhanh/đột xuất cần gửi báo cáo'; end if;
  if target.status = 'cancelled' then raise exception 'Chuyến đã hủy, không cần báo cáo'; end if;
  if target.adhoc_report_status = 'acknowledged' then raise exception 'Hành chính đã xác nhận chuyến này'; end if;

  -- adhoc_report/adhoc_reported_at không thuộc nhóm thông tin bị khóa của tài xế
  -- trong protect_trip_update nên cập nhật này đi qua đúng kiểm tra vai trò.
  update public.trips
     set adhoc_report = content,
         adhoc_reported_at = now()
   where id = target.id
  returning * into target;
  return target;
end;
$$;

revoke all on function public.submit_adhoc_report(uuid, text) from public;
grant execute on function public.submit_adhoc_report(uuid, text) to authenticated;

-- ---------------------------------------------------------------------------
-- C. Điều phối tạo chuyến về cho một chuyến đi
-- ---------------------------------------------------------------------------
create or replace function public.create_return_trip(p_trip uuid, p_start timestamptz, p_end timestamptz)
returns public.trips
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  outbound public.trips%rowtype;
  created public.trips%rowtype;
begin
  if me is null then raise exception 'Cần đăng nhập để tạo chuyến về'; end if;
  if not public.can_dispatch() then raise exception 'Chỉ Điều phối được tạo chuyến về'; end if;

  select * into outbound from public.trips where id = p_trip for update;
  if not found then raise exception 'Không tìm thấy chuyến đi'; end if;
  if outbound.is_adhoc then raise exception 'Chuyến đột xuất không tạo chuyến về tự động'; end if;
  if outbound.return_of_trip_id is not null then raise exception 'Đây đã là chuyến về'; end if;
  if outbound.status not in ('pending_fleet','assigned','accepted','ready') then
    raise exception 'Chỉ tạo chuyến về khi chuyến đi chưa bắt đầu';
  end if;
  if exists (select 1 from public.trips where return_of_trip_id = outbound.id) then
    raise exception 'Chuyến đi này đã có chuyến về';
  end if;
  if p_start is null or p_end is null or p_end <= p_start then
    raise exception 'Giờ kết thúc chuyến về phải sau giờ xuất phát';
  end if;
  if p_start < coalesce(outbound.expected_end, outbound.scheduled_start + interval '1 hour') then
    raise exception 'Giờ về phải sau giờ dự kiến kết thúc chuyến đi';
  end if;

  insert into public.trips (
    vehicle_id, driver_id, created_by, purpose, pickup, destination,
    contact_name, contact_phone, passenger_count, scheduled_start, expected_end,
    notes, status, approval_mode, approved_plan, is_adhoc, return_of_trip_id,
    fleet_reviewer_id, fleet_reviewed_at
  ) values (
    outbound.vehicle_id, outbound.driver_id, me,
    case when outbound.purpose = 'patient_pickup' then 'patient_return' else outbound.purpose end,
    outbound.destination, outbound.pickup,
    outbound.contact_name, outbound.contact_phone, outbound.passenger_count, p_start, p_end,
    trim(both from concat(
      'Chuyến về của chuyến đi ',
      to_char(outbound.scheduled_start at time zone 'Asia/Ho_Chi_Minh', 'HH24:MI DD/MM'),
      '. ', coalesce(outbound.notes, '')
    )),
    -- Chuyến đi đã duyệt (kể cả đã nhận/sẵn sàng) thì chuyến về ở bước "đã giao tài xế".
    case when outbound.status = 'pending_fleet' then 'pending_fleet' else 'assigned' end,
    outbound.approval_mode, outbound.approved_plan, false, outbound.id,
    case when outbound.status = 'pending_fleet' then null else outbound.fleet_reviewer_id end,
    case when outbound.status = 'pending_fleet' then null else outbound.fleet_reviewed_at end
  )
  returning * into created;

  return created;
end;
$$;

revoke all on function public.create_return_trip(uuid, timestamptz, timestamptz) from public;
grant execute on function public.create_return_trip(uuid, timestamptz, timestamptz) to authenticated;

-- ---------------------------------------------------------------------------
-- D. Chuyến về đi theo trạng thái chuyến đi
--    Cập nhật chuyến về chạy lại protect_trip_update với vai trò người thao tác,
--    nên vẫn đúng phân quyền: Hành chính duyệt, tài xế nhận, Điều phối/Hành chính hủy.
-- ---------------------------------------------------------------------------
create or replace function public.sync_return_trip()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  ret public.trips%rowtype;
begin
  if new.status is not distinct from old.status then return new; end if;

  select * into ret from public.trips where return_of_trip_id = new.id for update;
  if not found then return new; end if;

  begin
    -- Hành chính (hoặc Quản trị) duyệt chuyến đi → duyệt luôn chuyến về.
    if old.status in ('pending_fleet','pending_director') and new.status = 'assigned'
       and ret.status in ('pending_fleet','pending_director') then
      update public.trips
         set status = 'assigned',
             approval_rejection_reason = null
       where id = ret.id;

    -- Tài xế nhận chuyến đi → nhận luôn chuyến về.
    elsif old.status = 'assigned' and new.status = 'accepted' and ret.status = 'assigned' then
      update public.trips set status = 'accepted' where id = ret.id;

    -- Chuyến đi bị hủy / không duyệt → hủy chuyến về chưa chạy.
    elsif new.status = 'cancelled'
       and ret.status in ('pending_fleet','pending_director','assigned','accepted','ready')
       and ret.start_odometer is null and ret.started_at is null then
      update public.trips
         set status = 'cancelled',
             approval_rejection_reason = coalesce(nullif(trim(new.approval_rejection_reason), ''), 'Chuyến đi đã bị hủy')
       where id = ret.id;
    end if;
  exception when others then
    -- Không chặn thao tác trên chuyến đi; chuyến về sẽ được xử lý tay.
    raise warning 'Không đồng bộ được chuyến về %: %', ret.id, sqlerrm;
  end;
  return new;
end;
$$;

drop trigger if exists sync_return_trip_trigger on public.trips;
create trigger sync_return_trip_trigger
after update of status on public.trips
for each row execute function public.sync_return_trip();

commit;

-- Kiểm tra nhanh sau khi chạy:
-- select column_name from information_schema.columns where table_name = 'trips' and column_name in ('return_of_trip_id','adhoc_report','adhoc_reported_at');
-- select proname from pg_proc where proname in ('create_return_trip','sync_return_trip','submit_adhoc_report');
