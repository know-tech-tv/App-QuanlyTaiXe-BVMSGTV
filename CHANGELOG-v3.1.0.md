# v3.1.0 — Chuyến về tự động, chuyến nhanh báo cáo sau, theo dõi xe nhanh hơn

Phạm vi: dùng Navicom cho 2 xe 16 chỗ; xe Fortuner (Vietmap) tạm để ngoài app, API Vietmap hoãn lại.

## Việc cần làm khi triển khai

1. **Chạy migration** trên Supabase (SQL editor): `supabase/migrate-v3.1.0-return-quick-trips.sql`
   (sau `migrate-v3.0.0-trip-chaining.sql`; chạy lại an toàn).
   Chưa chạy thì app vẫn hoạt động, nhưng tạo chuyến về và chuyến nhanh không lý do sẽ báo “Máy chủ chưa hỗ trợ…”.
2. **Cập nhật Navicom gateway** (`server/navicom-gateway/cmsv6.mjs`, `server.mjs`) rồi
   `sudo systemctl restart bvmsgtv-navicom-gateway`.
3. Build và deploy web (service worker cache đổi sang `v3.1.0`).

## Điều phối: giao chuyến đi → tự tạo chuyến về

- Form “Tạo chuyến” có ô **Tự động tạo chuyến về** (bật sẵn): chọn giờ xuất phát về (mặc định = giờ dự kiến tới nơi) và giờ về tới nơi (mặc định +2 giờ).
- Chuyến về: cùng xe, cùng tài xế, đảo điểm đón ↔ điểm đến, “Đón bệnh nhân” → “Đưa bệnh nhân về”.
- Chuyến về **đi theo chuyến đi** (trigger `sync_return_trip`):
  - Hành chính duyệt chuyến đi thì chuyến về cũng được duyệt.
  - Tài xế nhận chuyến đi thì chuyến về cũng được nhận.
  - Chuyến đi bị hủy hoặc không được duyệt thì chuyến về chưa chạy cũng bị hủy, kèm lý do.
- Tài xế kết thúc chuyến đi rồi bấm **Nối chuyến** để chạy luôn chuyến về: KM cuối của chuyến đi thành KM đầu chuyến về, không phải chụp lại.
- Kiểm tra trùng lịch xe/tài xế cho cả giờ về, ở app và ở DB (exclusion constraint).
- Nhãn mới: “Chuyến về tự động” và “Đã có chuyến về”.
- DB:
  - cột `trips.return_of_trip_id`, chỉ một chuyến về cho mỗi chuyến đi;
  - RPC `create_return_trip(p_trip, p_start, p_end)`: chỉ Điều phối/Quản trị gọi được, và chỉ khi chuyến đi chưa bắt đầu.

## Tài xế: “Thêm chuyến nhanh”, báo cáo Hành chính sau

- Nút “Tạo chuyến đột xuất” đổi thành **Thêm chuyến nhanh**:
  - chọn loại chuyến bằng chip và nhập điểm đến;
  - lý do / người yêu cầu **không bắt buộc**;
  - thông tin khác thu gọn trong “Thêm thông tin”.
- Mục **Cần báo cáo cho Hành chính** liệt kê các chuyến nhanh chưa có báo cáo hoặc bị yêu cầu giải trình; bấm vào để mở form gửi báo cáo hoặc giải trình.
- Hành chính và Điều phối thấy:
  - nhãn “Chưa gửi báo cáo” trong danh sách chờ xác nhận;
  - nội dung báo cáo và giờ gửi trong chi tiết chuyến;
  - báo cáo đầy đủ ở trang Báo cáo.
- DB:
  - cột `adhoc_report` và `adhoc_reported_at`;
  - lý do không còn bắt buộc khi tạo chuyến;
  - RPC `submit_adhoc_report(p_trip, p_report)`, chỉ tài xế của chuyến gọi được.

## Theo dõi xe: camera hiện ngay khi xe nổ máy, nút làm mới

| Nguyên nhân chậm | Sửa |
|---|---|
| App hủy request sau mỗi 5 giây trong khi gateway mất hơn 5 giây để trả lời, nên không bao giờ nhận được dữ liệu | Lần hỏi định kỳ không hủy lần đang chạy; mỗi request tối đa 20 giây |
| Gateway hỏi CMSV6 tuần tự, kéo lịch sử GPS 24 giờ ở mỗi lần hỏi | Dùng trạng thái realtime (có tọa độ thì bỏ qua lịch sử). Lịch sử 30 phút chỉ là phương án dự phòng; lịch sử 24 giờ chỉ hỏi lại 10 phút một lần |
| Đăng nhập CMSV6 lặp lại liên tục khi lỗi | Chỉ một lần đăng nhập chạy cùng lúc; khi lỗi thì chờ 15 giây rồi mới thử lại; nhớ cách đăng nhập đã thành công |
| Mỗi lần hỏi gọi Supabase 2 lần để xác thực | Nhớ kết quả xác thực 60 giây |
| Camera chờ 6 giây kể cả khi vừa mở trang | Không chờ khi mới mở trang; khi xe vừa nổ máy chỉ chờ 3 giây |

- Hỏi trạng thái 3 giây một lần; tạm dừng khi tab bị ẩn.
- Nút **Làm mới tất cả** (đầu trang) và **Cập nhật trạng thái** (từng xe) hỏi thẳng CMSV6 (`?fresh=1`) và tải lại camera; có hiển thị “Kiểm tra lúc …”.
- Biến môi trường gateway mới (tùy chọn): `NAVICOM_CMSV6_STATE_CACHE_MS` (2500), `NAVICOM_CMSV6_LOGIN_TIMEOUT_MS` (8000), `NAVICOM_CMSV6_LOGIN_BACKOFF_MS` (15000), `NAVICOM_CMSV6_TRACK_TIMEOUT_MS` (8000), `NAVICOM_CMSV6_FALLBACK_RECHECK_MINUTES` (10), `NAVICOM_CMSV6_STATUS_GEOADDRESS` (1), `NAVICOM_CMSV6_ACC_S1_BIT` (1).

## Rà soát theo bộ phận

| Bộ phận | Tính năng chính | Ghi nhận / việc cần làm |
|---|---|---|
| **Tài xế** | Nhận chuyến → KM đầu → chạy → KM cuối; nối chuyến; chuyến nhanh; chi phí; sự cố | Chuyến về hiện nhãn “Chuyến về”, nối chuyến không cần chụp KM. Tài khoản “demo tai xe” đang được gán xe 51B-915.26: cần gán tài xế thật trước khi chạy |
| **Điều phối** | Tạo chuyến (kèm chuyến về), sửa khi chờ duyệt, hủy, duyệt ngoại lệ xuất phát, xác nhận chuyến nhanh | Lỗi tạo chuyến về không làm mất chuyến đi; app báo để tạo thủ công |
| **Hành chính** | Duyệt / không duyệt chuyến (chuyến về theo cùng), duyệt đề nghị của khoa, xác nhận báo cáo chuyến nhanh, duyệt chi phí | Danh sách chờ xác nhận phân biệt “Chưa gửi báo cáo” và chuyến đã có báo cáo |
| **Trưởng khoa** | Gửi đề nghị điều xe | Không đổi |
| **Ban Giám đốc** | Duyệt chi phí, xem báo cáo, xem camera/GPS | Báo cáo chuyến nhanh lấy cả lý do ban đầu và báo cáo bổ sung |
| **Quản trị** | Tài khoản, hồ sơ xe, Navicom | Hồ sơ xe đang trống đăng kiểm, bảo hiểm, phí đường bộ, mốc thay nhớt (hiện “—”), cần nhập để nhắc hạn. KM của Fortuner trong app là 0, trong khi Vietmap là 128.199 km: cần cập nhật tay vì Fortuner chưa nối API |
