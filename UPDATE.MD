# LitePic — Agent Handoff & Change Log (`UPDATE.MD`)

> Tài liệu tóm tắt toàn bộ các thay đổi, kiến trúc mới, quy ước thiết kế và trạng thái kiểm chứng của dự án **LitePic** để các AI agent hoặc lập trình viên khác có thể tiếp quản ngay lập tức.

---

## 1. Bối cảnh & Ràng buộc cốt lõi của dự án

- **Nền tảng:** macOS 13.0 (Ventura) trở lên, Universal Binary (`arm64` + `x86_64`).
- **Ngôn ngữ & Framework:** Swift 5 + AppKit thuần (`Foundation`, `AppKit`, `ImageIO`, `CryptoKit`, `CoreServices`, `IOKit.ps`). **Không** dùng SwiftUI, WebKit, Electron hay bất kỳ dependency ngoài nào.
- **Triết lý hiệu năng:** RAM phẳng (~10–15 MB), **0% CPU & 0 wake-up khi nghỉ/ẩn/bị che/ngủ màn hình**, giải mã nền trên E-core (`.utility`), tối giản thao tác Main Thread.
- **Biên dịch & Test:** Không dùng Xcode project hay SPM — biên dịch trực tiếp bằng `swiftc` qua `./build.sh` và kiểm thử bằng `./test.sh` (tệp `Tests/main.swift` thay thế `Sources/main.swift` vì Swift chỉ cho phép 1 file top-level mỗi module).
- **Lưu ý `.gitignore`:** `Tests/` và `test.sh` đang nằm trong `.gitignore` (chỉ dùng nội bộ local).

---

## 2. Tổng hợp các đợt thay đổi

### Đợt 1 — Sửa nhóm bug lõi & Build Universal Binary
- **`Sources/Bookmarks.swift`:**
  - Dùng `.minimalBookmark` (không dùng `.withSecurityScope` vì app không sandbox).
  - Tự làm mới (`refresh`) dữ liệu bookmark khi `stale == true` thay vì bỏ qua.
  - `missing(_:)` kiểm tra cả đường dẫn đã giải từ bookmark để không báo lỗi giả khi thư mục bị đổi tên/di chuyển.
- **`Sources/ImageStore.swift`:**
  - Thêm `invalidateMetadata()`, `cachedKey(for:)`, `contentKey(for:)` để phát hiện chính xác file ảnh bị sửa đè tại chỗ (so sánh khoá `path|mtime|size`) mà không phải xoá RAM cache của các ảnh khác.
  - Chuẩn hoá đường dẫn (`standardizedFileURL.path`) khi lọc `excludedPaths` (tránh lệch symlink `/var` vs `/private/var`).
- **`Sources/FrameStyle.swift`:**
  - Bảo đảm `pad >= 20` cho các khung có bóng để bóng không bị cắt bởi biên cửa sổ.
  - Sửa khung `Polaroid` không tự vẽ lớp bóng thứ hai chồng lên bóng của `container`.
  - Khung `Glass` sử dụng `NSVisualEffectView` thật cho hiệu ứng kính mờ.
- **`Sources/WidgetWindow.swift`:**
  - Tăng `showToken` ngay đầu `show(_:)` kể cả khi hit RAM cache để triệt tiêu race condition với tác vụ giải mã nền cũ.
- **`build.sh`:**
  - Mặc định biên dịch **Universal Binary** (`arm64` + `x86_64`) với `-target ...-apple-macos13.0` + `lipo`; thêm cờ `--native` để build nhanh cho kiến trúc hiện tại.

---

### Đợt 2 — Dọn dẹp & Nâng cấp bộ kiểm thử (`Tests/main.swift`, `test.sh`)
- **`Tests/main.swift`:**
  - Cô lập hoàn toàn môi trường test: thư mục tạm theo PID (`testRoot`), `ImageStore.cacheDirOverride`, lưu & khôi phục toàn bộ `UserDefaults` (`managedDefaultKeys`) khi thoát (`cleanupEnvironment()`).
  - Bơm `RunLoop` (`waitUntil`) thay cho `Thread.sleep` để tránh chặn Main Thread.
  - Hỗ trợ lọc tình huống qua CLI (`./test.sh M P Q R S T`).
  - Bổ sung test hồi quy `P` (Bookmarks & thư mục đổi tên), `Q` (sửa đè ảnh tại chỗ đổi `contentKey`/`pixelSize`), `R` (thuần toán `GridSnapper` + hồi quy `FrameStyle`).
- **`test.sh`:**
  - Biên dịch nhanh `-Onone` mặc định, hỗ trợ `--release` (`-O`), truyền tham số lọc ca test và tự dọn thư mục tạm qua `trap`.

---

### Đợt 3 — Ảnh động siêu tiết kiệm điện (GIF, Animated WebP, APNG, HEICS)
- **Tạo mới `Sources/PowerMonitor.swift`:**
  - Theo dõi sự kiện thuần (0 timer, 0% CPU lúc nghỉ):
    - `ProcessInfo.processInfo.isLowPowerModeEnabled` qua `NSProcessInfoPowerStateDidChange`.
    - Trạng thái Pin/Sạc qua `IOKit.ps` (`IOPSCopyPowerSourcesInfo`, `IOPSCopyPowerSourcesList`, `IOPSGetPowerSourceDescription`, `IOPSNotificationCreateRunLoopSource`).
  - `stop()` gỡ `CFRunLoopRemoveSource` và gọi `CFRunLoopSourceInvalidate` sạch sẽ.
- **Tạo mới `Sources/AnimatedPlayer.swift`:**
  - `AnimationPlan` (thuần toán, dễ unit-test):
    - `clampDelay(_:)`: chuẩn hoá delay hỏng (`<= 0.011s`, `NaN`, `∞` → `0.10s`; trần `10s`).
    - `build(rawDelays:maxFPS:speed:)`: gộp/bỏ frame thừa khi FPS nguồn vượt trần `maxFPS` nhưng bảo toàn tổng thời lượng; có chốt bảo vệ ảnh 2 frame nhanh không bao giờ bị gộp thành 1 frame tĩnh.
  - `AnimatedPlayer`:
    - `isAnimated(_:)`: kiểm tra nhanh qua header (`CGImageSourceGetCount > 1`, `kCGImageSourceShouldCache: false`) cho `gif, webp, png, apng, heic, heif`.
    - **Streaming vòng 2-frame:** chỉ giữ 1 frame kế tiếp trên RAM + 1 frame đang hiển thị trên GPU; giải mã tuần tự trên `decodeQueue` QoS `.utility` (E-core), có `sourceGeneration` tránh race khi `unload()` và gộp request `prefetchingStep` tránh giải mã trùng cùng 1 frame.
    - **Hẹn giờ tiết kiệm pin:** `DispatchSourceTimer` one-shot với `leeway` 15% (thay vì `CVDisplayLink`).
    - **Ngủ đông theo `loopLimit`:** tự huỷ timer và trả về frame 0 khi chạy đủ N vòng (`finishedLoops = true`, 0% CPU); hỗ trợ đánh thức lại bằng `resetLoopsAndPlay()` khi rê chuột vào.
- **`Sources/ImageStore.swift`:**
  - Bổ sung `"apng"` vào `supported`.
  - Bỏ qua cache đĩa `.jpg` cho file ảnh động (`AnimatedPlayer.isAnimated(url)`) để giữ nguyên kênh trong suốt (alpha) của frame 0.
- **`Sources/WidgetWindow.swift` (`ImageCanvas` & `WidgetWindow`):**
  - Bỏ `isFlipped = true` khỏi `ImageCanvas` để cả `NSImage.draw(..., respectFlipped: true)` và `animLayer.contents = cgImage` hiển thị đúng chiều tự nhiên không cần đảo trục.
  - Thêm `animLayer: CALayer?` khởi tạo lười (chỉ tạo khi gặp ảnh động), đẩy trực tiếp `CGImage` lên GPU. Khi `hasAnimatedFrame == true`, `ImageCanvas.draw(_:)` trả về sớm (0% vẽ phần mềm và tránh bóng ma frame 0 với GIF/WebP/APNG nền trong suốt).
  - Tự động đóng băng ảnh động về 0% CPU khi: kéo/resize (`busy`), bị che khuất (`isOccluded`), màn hình ngủ (`screenAsleep`), tạm dừng (`paused`), ẩn (`isUserHidden`), bật Low Power Mode, hoặc đang dùng pin (nếu bật chốt).
- **Menu `"Ảnh động"` & Cài đặt (`Settings.swift`, `WidgetInstance.swift`):**
  - 3 chế độ: `Tự phát` (`.auto`), `Chỉ khi rê chuột` (`.hover`), `Tắt (chỉ khung tĩnh)` (`.off`).
  - Trần FPS: `10 / 15 / 24 / 30 FPS` (mặc định `15`).
  - Chất lượng giải mã ảnh động: `Tiết kiệm (480px)`, `Cân bằng (640px)`, `Sắc nét (tối đa 1024px)`.
  - Giới hạn vòng lặp: `Lặp vô hạn (0)`, `1 / 3 / 5 vòng rồi nghỉ`.
  - Tốc độ phát: `0.5× / 0.75× / 1× / 1.5×`.
  - Chốt năng lượng: `Dừng khi Nguồn điện thấp` (mặc định BẬT), `Chỉ chạy khi cắm sạc` (mặc định TẮT), kèm dòng trạng thái thông báo khi đang bị chốt năng lượng tạm dừng.
- **Kiểm thử:** Thêm ca test **S** trong `Tests/main.swift`.

---

### Đợt 4 — Khoá xuyên chuột (Click-through / Ghost Mode), Ẩn/Hiện nhanh & Đa khung ảnh (Multi-Widget)
- **`Sources/Settings.swift`:**
  - Thêm `WidgetRegistry` (thuần toán):
    - Quản lý danh sách ID (`loadIDs`, `saveIDs`, `addID`, `removeID`), giới hạn tối đa `maxWidgets = 6`, không cho phép xoá khung cuối cùng.
    - `nextOrigin(existingFrames:widgetSize:visibleFrame:)`: tận dụng `GridSnapper.slots(...)` để đặt khung mới vào ô thoáng không đè lên các khung đang tồn tại.
  - Nâng cấp `Settings` hỗ trợ `widgetID: String` (mặc định `"default"`):
    - Khung `"default"` dùng nguyên tên khoá cũ (không tiền tố) → **tương thích ngược 100%** với dữ liệu cũ và bộ test hiện có.
    - Các khung phụ (`"w2"`, `"w3"`, ...) dùng tiền tố `"w.\(widgetID).<key>"`.
    - Thêm `removeAllData()` dọn sạch toàn bộ `UserDefaults` + bookmark khi xoá khung phụ.
    - Thêm 3 thuộc tính mới mỗi khung: `clickThrough`, `ghostOnHover`, `isHidden`.
- **`Sources/Bookmarks.swift`:**
  - Thêm tham số `namespace: String = Settings.defaultWidgetID` cho `save`, `resolve`, `missing` và thêm `clear(namespace:)` để các khung ảnh không ghi đè hoặc xoá nhầm bookmark của nhau.
- **`Sources/ImageStore.swift`:**
  - Nâng `memLimit` từ `3` lên `4` (~5 MB).
  - Thêm `pruneCache(keepBuckets: Set<Int>?)` (và giữ `pruneCache(keepPixels:)` bọc gọi sang nó) để khi chạy nhiều khung ảnh với kích thước khác nhau, dọn cache đĩa không xoá nhầm mức pixel của khung còn lại.
- **`Sources/WidgetWindow.swift`:**
  - Đổi `init(settings: Settings = .shared)` để mỗi cửa sổ nhận cấu hình riêng (mặc định `.shared` giữ tương thích ngược).
  - Thêm `applyClickThrough()` (`window.ignoresMouseEvents = settings.clickThrough`, tắt hover/controls khi khoá), `setGhosted(_:animated:)` (hạ mờ mượt xuống `max(0.08, opacity * 0.18)`), `setUserHidden(_:)` (ẩn/hiện an toàn không tự pop lên màn hình khi `applyImage`/`showEmpty`/`applyLevel` chạy), và `closeAndCleanup()`.
- **Tạo mới `Sources/WidgetInstance.swift`:**
  - Tách trọn vòng đời 1 khung ảnh độc lập khỏi `AppController`: sở hữu `id`, `settings`, `widget`, `watcher`, `timer`, `images`, `history`, `occlusionObserver`, `populateMenu(...)`, và toàn bộ `@objc` action riêng từng khung.
  - Dùng chung `private static let scanQueue` nối tiếp để nhiều khung không quét thư mục đồng loạt.
- **Tái cấu trúc `Sources/AppController.swift`:**
  - Trở thành bộ điều phối gọn nhẹ quản lý `[WidgetInstance]`, `PowerMonitor` dùng chung, observer ngủ/thức/đổi màn hình, nút **Ẩn/Hiện nhanh tất cả** (làm mờ nhẹ icon Menu Bar khi đang ẩn), và **Ghost Mouse Monitor động**:
    - Chỉ gắn `NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved)` + local monitor khi có ít nhất 1 khung đang hiển thị thoả `needsGhostMonitor` (`!isEffectivelyHidden && !screenAsleep && clickThrough && ghostOnHover`).
    - Gỡ bỏ hoàn toàn ngay khi không cần → **0% CPU khi tắt**.
  - Menu Bar thích ứng thông minh:
    - 1 khung: hiển thị phẳng gọn gàng như cũ + `Ẩn/Hiện khung ảnh`, `+ Thêm khung ảnh mới`, `Khoá xuyên chuột`, `Mờ khi rê chuột qua`.
    - 2+ khung: nhóm thao tác nhanh toàn cục (`Ẩn tất cả`, `Khoá xuyên chuột tất cả`, `+ Thêm khung ảnh mới`) + submenu riêng cho từng khung (`Khung 1 — <Thư mục> 🔒 (ẩn)`).
- **Kiểm thử & Tài liệu:** Thêm ca test **T** trong `Tests/main.swift` (tổng 20 tình huống `A..T`), cập nhật `test.sh` và `README.md`.

---

## 3. Bản đồ file hiện tại

| File | Trạng thái | Vai trò chính |
|---|---|---|
| `Sources/main.swift` | Giữ nguyên | Entry point khởi chạy `NSApplication` + `AppController` |
| `Sources/AppController.swift` | Tái cấu trúc lớn | Điều phối đa khung `[WidgetInstance]`, Menu Bar, `PowerMonitor`, Ghost Mouse Monitor, ẩn/hiện toàn cục |
| `Sources/WidgetInstance.swift` | **Mới** | Vòng đời, timer, FSEvents watcher, menu và `@objc` actions cho từng khung ảnh độc lập |
| `Sources/WidgetWindow.swift` | Cập nhật lớn | Cửa sổ widget, `ImageCanvas` (`animLayer` GPU), điều phối `AnimatedPlayer`, click-through, Ghost Mode, ẩn/hiện, kéo/resize |
| `Sources/AnimatedPlayer.swift` | **Mới** | `AnimationPlan` (thuần toán gộp frame theo FPS) & `AnimatedPlayer` (streaming 2-frame trên E-core `.utility`, `loopLimit`) |
| `Sources/PowerMonitor.swift` | **Mới** | Theo dõi Low Power Mode & Pin/Sạc (IOKit.ps) thuần sự kiện, 0 timer |
| `Sources/Settings.swift` | Cập nhật lớn | `WidgetRegistry`, `Settings(widgetID:)` cách ly từng khung, enums & keys cho ảnh động / click-through / ghost / hidden |
| `Sources/Bookmarks.swift` | Cập nhật | Hỗ trợ `namespace` theo `widgetID`, làm mới bookmark `stale`, `clear(namespace:)` |
| `Sources/ImageStore.swift` | Cập nhật | Hỗ trợ `apng`, giữ alpha ảnh động, `invalidateMetadata()`, `pruneCache(keepBuckets:)` |
| `Sources/FrameStyle.swift` | Cập nhật | Sửa padding bóng, bỏ bóng kép Polaroid, `NSVisualEffectView` thật cho Glass |
| `Sources/DragSession.swift` | Giữ nguyên | Vòng lặp tracking kéo thả + nhấn giữ 1.2s bật lưới (không phụ thuộc `Settings.shared`) |
| `Sources/GridSnapper.swift` | Giữ nguyên | Thuật toán thuần toán tính lưới hít ô desktop |
| `Sources/FolderWatcher.swift` | Giữ nguyên | FSEvents theo dõi thư mục, bỏ qua file ẩn |
| `Sources/WidgetControls.swift` | Giữ nguyên | Cụm nút hover (`‹`, `›`, `📌`) |
| `Sources/LaunchAtLogin.swift` | Giữ nguyên | LaunchAgent plist tự chạy khi đăng nhập |
| `Sources/Diag.swift` | Giữ nguyên | Ghi log chẩn đoán (có cờ `Diag.enabled`) |
| `build.sh` | Cập nhật | Build Universal Binary (`arm64` + `x86_64`, `macOS 13.0+`) hoặc `--native` |
| `test.sh` | Cập nhật | Compile & chạy `Tests/main.swift` (`-Onone` / `--release`, lọc ca `A..T`) |
| `Tests/main.swift` | Cập nhật lớn | 20 tình huống kiểm thử `A..T` cô lập hoàn toàn môi trường |
| `README.md` | Cập nhật | Cập nhật tính năng ảnh động, đa khung ảnh, khoá xuyên chuột / Ghost Mode |

---

## 4. Schema lưu trữ `UserDefaults`

- **Danh sách đa khung:** `widgetIDs: [String]` (mặc định `["default"]`, tối đa 6 phần tử).
- **Quy tắc đặt khoá theo khung:**
  - Khung `"default"`: `<key>` (không tiền tố) và bookmark tại `"litepic.folderBookmarks"`.
  - Khung phụ (`"w2"`, `"w3"`, ...): `"w.<widgetID>.<key>"` và bookmark tại `"litepic.folderBookmarks.<widgetID>"`.
- **Các khoá mới thêm so với bản gốc:**
  - Ảnh động: `animationMode`, `animationMaxFPS`, `animationQuality`, `animationLoopLimit`, `animationSpeed`, `animationPauseOnLowPower`, `animationPauseOnBattery`.
  - Tương tác & hiển thị: `clickThrough`, `ghostOnHover`, `isHidden`.

---

## 5. Bất biến kiến trúc & Bẫy cần tránh khi chỉnh sửa tiếp

1. **Không thêm `isFlipped = true` vào `ImageCanvas`:** `CALayer.contents = cgImage` trên `animLayer` sẽ bị lật ngược dọc nếu view là flipped. Hiện tại `isFlipped` là `false` nên cả `NSImage.draw(..., respectFlipped: true)` và `animLayer.contents` đều đứng thẳng.
2. **Không dùng `Settings.shared` cố định trong code runtime mới:** Mọi thành phần gắn với 1 cửa sổ phải nhận `settings: Settings` của khung đó để chế độ Đa khung ảnh không bị đè cấu hình lẫn nhau. (`Settings.shared` chỉ dùng làm giá trị mặc định cho tương thích ngược và các ca test cũ.)
3. **Giữ 0% CPU lúc nghỉ:**
   - Không thay `DispatchSourceTimer` (có leeway 15%) bằng `CVDisplayLink` hay `Timer` lặp liên tục trong `AnimatedPlayer`.
   - Không để `NSEvent.addGlobalMonitorForEvents` sống thường trực — chỉ gắn qua `AppController.syncGhostMonitor()` khi `instances.contains { $0.needsGhostMonitor }`.
4. **Dọn cache đĩa đa khung:** Luôn gọi `ImageStore.pruneCache(keepBuckets:)` với tập hợp `pixelBucket` của **tất cả** các khung đang hoạt động thay vì chỉ 1 khung.
5. **Tương thích `Tests/main.swift`:** Mọi `UserDefaults` key mới chạm tới trong test phải được khai báo vào `managedDefaultKeys` (hoặc dùng `Settings(widgetID: "test_...")` + `defer { s.removeAllData() }`) để không làm bẩn cấu hình thật của máy chạy test.

---

## 6. Trạng thái kiểm chứng & Cách chạy trên macOS

- **Trạng thái hiện tại:** Toàn bộ mã nguồn đợt 1–4 được viết và kiểm tra tĩnh cẩn thận (đối chiếu đủ `38/38` `#selector` ↔ `@objc`, kiểm tra cú pháp shell `bash -n build.sh test.sh`, rà soát API availability cho target `macOS 13.0+`), **nhưng chưa biên dịch chạy thực tế bằng `swiftc`** vì môi trường thực thi hiện tại là Linux container không có SDK macOS/AppKit.
- **Bước đầu tiên cần chạy khi tải về macOS:**
  ```bash
  # 1. Kiểm thử nhanh các ca thuần logic + ảnh động + đa khung/click-through
  ./test.sh M P Q R S T

  # 2. Chạy toàn bộ 20 ca kiểm thử tích hợp A..T
  ./test.sh

  # 3. Biên dịch ứng dụng (Universal Binary, hoặc thêm --native cho nhanh)
  ./build.sh
  ```
