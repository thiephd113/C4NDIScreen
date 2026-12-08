# C4 NDI Screen

App iOS phát màn hình iPhone/iPad thành **nguồn NDI** (Full NDI, NV12) trong mạng LAN → vMix, OBS (DistroAV), TriCaster, NDI Studio Monitor…
và/hoặc **đẩy RTMP/RTMPS** thẳng lên Facebook Live, YouTube hay server riêng (MediaMTX, nginx-rtmp, vMix…). Có thể chạy NDI và RTMP cùng lúc.

- ReplayKit Broadcast Extension: phát toàn bộ màn hình, kể cả khi thoát ra app khác.
- Chọn được độ phân giải (720p / 1080p / gốc), fps (25 / 29.97 / 30 / 50 / 59.94 / 60), âm thanh (app / micro / tắt).
- Tự xoay theo hướng máy; màn hình đứng yên vẫn gửi đều khung cuối để máy nhận không bị đen hay giật.
- App hiển thị trạng thái: đang phát, độ phân giải, fps thực tế, số máy nhận.

## Cấu trúc

```
App/            App chính (SwiftUI): cài đặt + nút Bắt đầu phát
Broadcast/      Broadcast Upload Extension: ReplayKit → scale/xoay → NDI
Shared/         Cài đặt dùng chung (App Group)
Vendor/NDI/     Header + libndi_ios.a (từ NDI SDK for Apple)
Scripts/        setup.sh: copy NDI SDK + sinh project bằng XcodeGen
.github/        Workflow: build IPA (macOS) rồi build C4NDI-Installer.exe (Windows)
Installer/      Mã nguồn Rust của C4NDI-Installer.exe
```

## 1. Build IPA không cần Mac (GitHub Actions)

1. Tạo repo **private** trên GitHub, đẩy toàn bộ thư mục này lên.
2. Vào tab **Actions** → **Build IPA** → **Run workflow**. Khoảng 5–10 phút sẽ có file `C4NDIScreen.ipa` trong mục Artifacts.
3. Để tool Windows tự tải bản mới: tạo tag phiên bản, ví dụ `v1.0` (Releases → Draft a new release → tag `v1.0` → Publish). Workflow sẽ build và gắn file IPA vào Release đó.

**Nếu bước tải NDI SDK bị lỗi** (NDI đổi đường dẫn tải):
- Cách A: vào Settings → Secrets and variables → Actions → Variables, tạo biến `NDI_SDK_URL` trỏ tới file `.pkg` NDI SDK for Apple mới nhất (lấy link ở https://ndi.video/for-developers/).
- Cách B: lấy `Processing.NDI.*.h` và `libndi_ios.a` từ NDI SDK, cho vào `Vendor/NDI/include` và `Vendor/NDI/lib` rồi commit (giữ repo ở chế độ private vì đây là file theo license NDI).

## 2. Cài lên iPhone từ Windows: `C4NDI-Installer.exe`

Workflow tự build file **`C4NDI-Installer.exe`**, trong đó đã nhúng sẵn app. Bạn tải exe này trong mục Artifacts hoặc Release. Exe tự làm toàn bộ các bước, không cần Sideloadly:

1. Cắm iPhone vào máy, rồi nhấp đúp vào `C4NDI-Installer.exe`.
2. Nếu máy chưa có iTunes (bản của Apple), tool đề nghị cài tự động bằng winget.
3. Lần đầu: nhập Apple ID, mật khẩu và mã 2FA. Bạn có thể lưu tài khoản vào **Windows Credential Manager**; lần sau tool đăng nhập tự động mà không hỏi gì.
4. Tool đăng ký App ID cho cả app và extension, tạo App Group, ký rồi cài thẳng lên iPhone.
5. Lần đầu trên iPhone: bật **Chế độ nhà phát triển** và vào *Quản lý VPN & Thiết bị* để **Tin cậy** Apple ID.

Các cách dùng khác:
- Kéo-thả một file `.ipa` khác vào exe để cài file đó thay cho bản nhúng sẵn.
- Chạy `C4NDI-Installer.exe --quen` để xoá Apple ID đã lưu.
- Nếu Windows SmartScreen chặn vì exe không có chữ ký số: bấm *More info*, rồi *Run anyway*.

> Apple ID miễn phí: app hết hạn sau **7 ngày**, khi đó cắm iPhone và chạy lại exe. Mỗi Apple ID chạy tối đa 3 app sideload cùng lúc, đăng ký tối đa 10 App ID mỗi 7 ngày (app này dùng 2) và có tối đa 2 chứng chỉ ký. Nếu tool hỏi thu hồi chứng chỉ thì app khác đã ký bằng chứng chỉ đó sẽ ngừng chạy. Nên dùng một Apple ID riêng cho việc sideload.

Tool được viết bằng Rust, dùng thư viện mã nguồn mở [isideload](https://github.com/nab138/isideload) (MIT, cùng lõi với iloader). Mật khẩu Apple ID chỉ được gửi tới máy chủ Apple. Riêng bước *anisette* (giả lập dữ liệu thiết bị Apple để đăng nhập được) dùng máy chủ công khai mặc định của thư viện.

## 3. Sử dụng

1. iPhone và máy vMix/OBS dùng **cùng mạng LAN**. Lần đầu mở app, chọn **Cho phép** khi được hỏi quyền *Mạng cục bộ*.
2. Bấm **Bắt đầu phát NDI** → **Bắt đầu phát**. Hoặc mở Trung tâm điều khiển, nhấn giữ nút Ghi màn hình rồi chọn *C4 NDI Screen*.
3. Trong vMix: Add Input → NDI → chọn `TÊN-IPHONE (iPhone Screen)`.

**Băng thông:** Full NDI 1080p30 cần khoảng 100–130 Mbps. Nên dùng Wi‑Fi 5/6 GHz gần router, hoặc tốt nhất là adapter LAN (Lightning/USB‑C → Ethernet). Nếu hình giật, giảm xuống 720p hoặc 25 fps.

### Đẩy RTMP

1. Trong app, bật **Đẩy RTMP**.
2. Điền server, có thể bấm *Điền nhanh server*:
   - Facebook: `rtmps://live-api-s.facebook.com:443/rtmp/` kèm stream key lấy trong Live Producer
   - YouTube: `rtmp://a.rtmp.youtube.com/live2` kèm stream key
   - MediaMTX: `rtmp://IP:1935/live` kèm key `ten-luong`, hoặc dán nguyên `rtmp://IP:1935/live/ten-luong` và để trống ô key
3. Chọn khung hình (ngang 720p/1080p, dọc 720×1280/1080×1920) và bitrate. Màn hình được đặt vừa vào giữa khung, phần thừa là viền đen. Livestream bán hàng dạng dọc thì chọn khung Dọc.
4. Bấm phát. App hiện trạng thái RTMP và bitrate thực tế. Khi rớt mạng, app tự kết nối lại (chờ 2 → 4 → 8… tối đa 30 giây). Nếu mạng yếu, app bỏ bớt khung hình và chờ keyframe để hình không bị vỡ.

Chi tiết nén: H.264 High bằng chip phần cứng, keyframe mỗi 2 giây, không dùng B-frame; âm thanh AAC-LC 128 kbps. Âm thanh dùng chung lựa chọn với NDI (app / micro / tắt).

**Xoay ngang bị lộn ngược?** Bật *Đảo chiều xoay ngang* trong app.

## Ghi chú kỹ thuật

- Extension bị iOS giới hạn khoảng 50 MB RAM: pipeline chỉ giữ 1 buffer scale (VTPixelTransferSession, đổi sang BT.709 video range) và 1 buffer NV12 để gửi, xoay bằng vImage. Khung đến khi khung trước chưa xử lý xong sẽ bị bỏ qua.
- Gửi NDI ở chế độ đồng bộ (`NDIlib_send_send_video_v2`) theo timer cố định, timecode do NDI tự sinh.
- Khi sideload bằng Apple ID miễn phí, công cụ ký thường đổi tên App Group. App tự đọc tên thật từ `embedded.mobileprovision` và tự tìm bundle ID thật của extension. Nếu App Group không dùng được, app hiện cảnh báo màu cam và extension chạy với cài đặt mặc định.
- RTMP tự viết trên Network.framework (handshake, chunk stream, AMF0, hỗ trợ RTMPS qua TLS), không dùng thư viện ngoài để giữ extension nhẹ dưới giới hạn RAM. Đã chạy thử luồng lệnh connect → createStream → publish → gửi FLV với ffmpeg làm server.
- Bản này dùng NDI SDK miễn phí (Full NDI). Muốn gửi NDI|HX (H.264/HEVC, nhẹ băng thông hơn nhiều) thì cần **NDI Advanced SDK** và đổi phần gửi sang nén VideoToolbox.
- Có Mac thì làm như sau: cài NDI SDK for Apple, chạy `./Scripts/setup.sh`, mở `C4NDIScreen.xcodeproj`, chọn Team ở cả 2 target rồi Run lên máy thật (simulator không có thư viện NDI).

NDI® là thương hiệu đã đăng ký của Vizrt NDI AB.
