import AppKit

/// Bám theo thư mục ảnh khi nó bị di chuyển/đổi tên trên đĩa.
///
/// Vì sao cần: nếu người dùng đổi tên thư mục ảnh (hay mount ổ ra rồi tắt),
/// đường dẫn lưu trong tuỳ chọn sẽ hỏng và LitePic im lặng không hiện ảnh nào.
/// Bookmark của Foundation trỏ tới đúng thứ đó.
///
/// Lưu ý quan trọng: option `.withSecurityScope` **chỉ hoạt động trong app đã
/// sandbox**. LitePic cố tình không sandbox (cần đọc thư mục tùy ý và cập nhật
/// app tại chỗ), nên dùng option đó sẽ luôn thất bại — đã kiểm chứng bằng đo:
/// `withSecurityScope` → FAIL, `minimalBookmark` → OK 1060 byte.
///
/// Điểm mấu chốt về thiết kế: bookmark KHÔNG phải nguồn sự thật. Danh sách
/// `folders` trong tuỳ chọn mới là nguồn sự thật (thứ tự, thành phần); bookmark
/// chỉ dùng để SỬA đường dẫn mỗi mục. Bản cũ làm ngược lại — `resolve()` trả
/// về danh sách riêng của nó và thay thế hoàn toàn `folders`, nên khi người dùng
/// bỏ hết thư mục thì app vẫn cứ lấy thư mục cũ ra hiển thị. Đo được: bỏ hết
/// thư mục rồi khởi động lại, app vẫn tự giải mã 24 ảnh (CPU 1.25s) dù danh
/// sách trong tuỳ chọn đã rỗng.
enum Bookmarks {
    private static let defaultKey = "litepic.folderBookmarks"

    private static func storageKey(for namespace: String) -> String {
        namespace == Settings.defaultWidgetID ? defaultKey : "\(defaultKey).\(namespace)"
    }

    /// Ghi lại bookmark cho danh sách thư mục vừa chọn.
    ///
    /// Ghi kèm danh sách rỗng thì phải XOÁ luôn mục cũ, không được giữ lại — nếu
    /// không thì "Bỏ thư mục" trong menu chỉ dọn đúng một nửa vụ việc.
    static func save(_ folders: [URL], namespace: String = Settings.defaultWidgetID) {
        let key = storageKey(for: namespace)
        guard !folders.isEmpty else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        let entries: [[String: Any]] = folders.compactMap { f in
            guard let d = try? f.bookmarkData(options: .minimalBookmark,
                                              includingResourceValuesForKeys: nil,
                                              relativeTo: nil) else { return nil }
            return ["path": f.path, "data": d]
        }
        UserDefaults.standard.set(entries, forKey: key)
    }

    static func clear(namespace: String) {
        UserDefaults.standard.removeObject(forKey: storageKey(for: namespace))
    }

    /// Ánh xạ `đường dẫn đã chọn` → `vị trí hiện tại`.
    ///
    /// Chỉ trả về mục nào còn đọc được; nếu bookmark đã cũ (`stale`), tự làm
    /// mới lại dữ liệu bookmark trong `UserDefaults`.
    private static func currentLocations(namespace: String) -> [String: URL] {
        let key = storageKey(for: namespace)
        let fm = FileManager.default
        let rawEntries = UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? []
        var out: [String: URL] = [:]
        var updatedEntries: [[String: Any]] = []
        updatedEntries.reserveCapacity(rawEntries.count)
        var needsSave = false

        for e in rawEntries {
            guard let path = e["path"] as? String, let data = e["data"] as? Data else {
                updatedEntries.append(e)
                continue
            }
            var stale = false
            guard let u = try? URL(resolvingBookmarkData: data,
                                   options: [],   // không có .minimalBookmark ở phía đọc
                                   relativeTo: nil,
                                   bookmarkDataIsStale: &stale),
                  fm.isReadableFile(atPath: u.path) else {
                updatedEntries.append(e)
                continue
            }
            out[path] = u
            if stale,
               let fresh = try? u.bookmarkData(options: .minimalBookmark,
                                               includingResourceValuesForKeys: nil,
                                               relativeTo: nil) {
                var refreshed = e
                refreshed["data"] = fresh
                updatedEntries.append(refreshed)
                needsSave = true
            } else {
                updatedEntries.append(e)
            }
        }
        if needsSave {
            UserDefaults.standard.set(updatedEntries, forKey: key)
        }
        return out
    }

    /// Vị trí hiện tại cho từng thư mục đã chọn — giữ nguyên thứ tự của danh
    /// sách gốc.
    static func resolve(_ paths: [String], namespace: String = Settings.defaultWidgetID) -> [String: URL] {
        paths.isEmpty ? [:] : currentLocations(namespace: namespace)
    }

    /// Thư mục đã chọn mà hiện không đọc được — kiểm tra cả vị trí đã giải từ
    /// bookmark để không báo lỗi giả khi thư mục chỉ bị đổi tên hoặc di chuyển.
    static func missing(_ paths: [String], namespace: String = Settings.defaultWidgetID) -> [String] {
        guard !paths.isEmpty else { return [] }
        let fm = FileManager.default
        let located = currentLocations(namespace: namespace)
        return paths.filter { path in
            if let resolved = located[path], fm.isReadableFile(atPath: resolved.path) {
                return false
            }
            return !fm.isReadableFile(atPath: path)
        }
    }
}
