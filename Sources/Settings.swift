import AppKit

/// Cách widget tính kích thước cửa sổ.
enum SizeMode: Int, CaseIterable {
    case fitImage  // cả hai cạnh bám tỉ lệ ảnh, co về cạnh lớn nhất
    case fitWidth  // cố định chiều rộng, chiều cao bám tỉ lệ ảnh
    case fixed     // kích thước cứng, ảnh co vừa

    var title: String {
        switch self {
        case .fitImage: return "Tự động theo ảnh"
        case .fitWidth: return "Cố định chiều rộng"
        case .fixed:    return "Kích thước cứng"
        }
    }
}

/// Tầng hiển thị của widget.
///
/// Vì sao cần: widget đặt ở tầng `desktop + 20` (-2147483603) thì **luôn nằm dưới
/// mọi cửa sổ app** (tầng 0). Chỉ cần một cửa sổ trình duyệt phủ qua vùng đó là
/// mọi cú click rơi vào cửa sổ kia, widget không bao giờ nhận được sự kiện chuột —
/// biểu hiện là "bấm vào widget thì dính desktop".
///
/// Đây là hành vi đúng như widget macOS, nhưng khó chịu khi màn hình bị phủ kín,
/// nên mặc định đặt là `floating`.
enum LevelMode: Int, CaseIterable {
    case desktop   // trên wallpaper, dưới cửa sổ app (giống widget macOS)
    case floating  // nổi trên cửa sổ app — luôn bấm/kéo được

    var title: String {
        switch self {
        case .desktop:  return "Trên wallpaper (dưới app)"
        case .floating: return "Luôn nổi (dễ bấm)"
        }
    }
}

/// Cách ảnh lấp đầy khung.
enum FillMode: Int, CaseIterable {
    case fit    // vừa khung, giữ nguyên tỉ lệ, có nền trống 2 bên
    case fill   // cắt bớt viền để tràn kín khung

    var title: String {
        switch self {
        case .fit:  return "Vừa khung (giữ tỉ lệ)"
        case .fill: return "Cắt đầy khung"
        }
    }
}

/// Chế độ phát ảnh động (GIF, Animated WebP, APNG, HEICS).
enum AnimationMode: Int, CaseIterable {
    case auto   // tự phát khi hiển thị (vẫn tôn trọng các chốt tiết kiệm pin)
    case hover  // 0% CPU lúc nghỉ; chỉ chạy động khi rê chuột vào widget
    case off    // tắt hẳn ảnh động, chỉ hiện frame tĩnh

    var title: String {
        switch self {
        case .auto:  return "Tự phát"
        case .hover: return "Chỉ khi rê chuột"
        case .off:   return "Tắt (chỉ khung tĩnh)"
        }
    }
}

/// Trần độ phân giải giải mã riêng cho ảnh động để kiểm soát chặt RAM/GPU.
enum AnimationQuality: Int, CaseIterable {
    case eco       // tối đa 480px (~0.9 MB/frame)
    case balanced  // tối đa 640px (~1.5 MB/frame, mặc định)
    case sharp     // bám theo kích thước khung, chặn trần 1024px

    var title: String {
        switch self {
        case .eco:      return "Tiết kiệm (480px)"
        case .balanced: return "Cân bằng (640px)"
        case .sharp:    return "Sắc nét (theo khung)"
        }
    }

    var maxPixel: CGFloat {
        switch self {
        case .eco:      return 480
        case .balanced: return 640
        case .sharp:    return 1024
        }
    }
}

/// Quản lý danh sách ID và bố trí vị trí ban đầu cho chế độ Đa khung ảnh (Multi-Widget).
/// Thuần toán + UserDefaults để dễ kiểm thử độc lập.
enum WidgetRegistry {
    static let defaultWidgetID = "default"
    static let storageKey = "widgetIDs"
    static let maxWidgets = 6

    /// Đọc danh sách ID widget; luôn đảm bảo có ít nhất 1 khung hợp lệ và không trùng lặp.
    static func loadIDs(from defaults: UserDefaults = .standard) -> [String] {
        let raw = defaults.stringArray(forKey: storageKey) ?? []
        var seen: Set<String> = []
        let clean = raw.filter { !$0.isEmpty && seen.insert($0).inserted }
        return clean.isEmpty ? [defaultWidgetID] : Array(clean.prefix(maxWidgets))
    }

    static func saveIDs(_ ids: [String], to defaults: UserDefaults = .standard) {
        var seen: Set<String> = []
        let clean = ids.filter { !$0.isEmpty && seen.insert($0).inserted }
        let finalIDs = clean.isEmpty ? [defaultWidgetID] : Array(clean.prefix(maxWidgets))
        defaults.set(finalIDs, forKey: storageKey)
    }

    /// Tạo một ID mới chưa trùng (tối đa `maxWidgets` khung).
    static func addID(to existing: [String]) -> (newID: String, updated: [String])? {
        guard existing.count < maxWidgets else { return nil }
        let existingSet = Set(existing)
        var candidate = ""
        for idx in 2...999 {
            let id = "w\(idx)"
            if !existingSet.contains(id) {
                candidate = id
                break
            }
        }
        if candidate.isEmpty {
            candidate = "w\(UUID().uuidString.prefix(8))"
        }
        return (candidate, existing + [candidate])
    }

    /// Xoá một ID khỏi danh sách — luôn giữ lại ít nhất 1 khung cuối cùng.
    static func removeID(_ id: String, from existing: [String]) -> [String] {
        guard existing.count > 1 else { return existing }
        let remaining = existing.filter { $0 != id }
        return remaining.isEmpty ? [defaultWidgetID] : remaining
    }

    /// Chọn vị trí đặt khung mới sao cho tách xa các khung đang có trên màn hình,
    /// ưu tiên các ô lưới hợp lệ từ `GridSnapper`.
    static func nextOrigin(existingFrames: [NSRect],
                           widgetSize: NSSize,
                           visibleFrame: NSRect) -> NSPoint {
        let slots = GridSnapper.slots(widgetSize: widgetSize, visibleFrame: visibleFrame)
        if !slots.isEmpty {
            if existingFrames.isEmpty {
                return slots.last ?? NSPoint(x: visibleFrame.maxX - widgetSize.width - 36,
                                             y: visibleFrame.maxY - widgetSize.height - 36)
            }
            var bestOrigin = slots[0]
            var bestScore: CGFloat = -1
            for s in slots {
                let candidate = NSRect(origin: s, size: widgetSize)
                let overlaps = existingFrames.contains { $0.intersects(candidate) }
                let cx = candidate.midX, cy = candidate.midY
                let minDist = existingFrames.map { f in
                    hypot(cx - f.midX, cy - f.midY)
                }.min() ?? 0
                // Ưu tiên tuyệt đối ô không đè lên khung nào; giữa các ô trống chọn ô thoáng nhất.
                let score = (overlaps ? 0 : 1_000_000) + minDist
                if score > bestScore {
                    bestScore = score
                    bestOrigin = s
                }
            }
            return bestOrigin
        }

        // Fallback khi widget quá to so với màn hình: đặt lệch chéo so với khung cuối.
        let baseX = (existingFrames.last?.minX ?? (visibleFrame.maxX - widgetSize.width - 36)) - 44
        let baseY = (existingFrames.last?.minY ?? (visibleFrame.maxY - widgetSize.height - 36)) - 44
        let x = min(max(baseX, visibleFrame.minX + 12), max(visibleFrame.minX + 12, visibleFrame.maxX - widgetSize.width - 12))
        let y = min(max(baseY, visibleFrame.minY + 12), max(visibleFrame.minY + 12, visibleFrame.maxY - widgetSize.height - 12))
        return NSPoint(x: x, y: y)
    }
}

/// Toàn bộ tuỳ chọn nằm trong UserDefaults — không file cấu hình phức tạp.
///
/// Mỗi khung ảnh có một `widgetID` riêng; riêng khung mặc định (`"default"`)
/// giữ nguyên bộ khoá không có tiền tố để tương thích 100% với dữ liệu người dùng cũ.
final class Settings {
    static let defaultWidgetID = WidgetRegistry.defaultWidgetID
    static let shared = Settings(widgetID: defaultWidgetID)

    let widgetID: String
    private let d: UserDefaults

    init(widgetID: String = defaultWidgetID, defaults: UserDefaults = .standard) {
        self.widgetID = widgetID
        self.d = defaults
    }

    private enum K {
        static let folders       = "folders"
        static let files         = "files"
        static let interval      = "interval"
        static let randomOn      = "randomInterval"
        static let minInterval   = "minInterval"
        static let maxInterval   = "maxInterval"
        static let sizeMode      = "sizeMode"
        static let width         = "width"
        static let height        = "height"
        static let maxEdge       = "maxEdge"
        static let opacity       = "opacity"
        static let snapToGrid   = "snapToGrid"
        static let renderScale  = "renderScale"
        static let fillMode     = "fillMode"
        static let levelMode    = "levelMode"
        static let changeOnWake = "changeOnWake"
        static let pinned     = "pinnedURL"
        static let frameStyle = "frameStyle"
        static let posX          = "posX"
        static let posY          = "posY"
        static let includeSubfolders = "includeSubfolders"
        static let excludedPaths     = "excludedPaths"
        static let animationMode     = "animationMode"
        static let animationMaxFPS   = "animationMaxFPS"
        static let animationQuality  = "animationQuality"
        static let animationLoopLimit = "animationLoopLimit"
        static let animationSpeed    = "animationSpeed"
        static let animationPauseOnLowPower = "animationPauseOnLowPower"
        static let animationPauseOnBattery  = "animationPauseOnBattery"
        static let clickThrough      = "clickThrough"
        static let ghostOnHover      = "ghostOnHover"
        static let isHidden          = "isHidden"

        static let allKeys: [String] = [
            folders, files, interval, randomOn, minInterval, maxInterval,
            sizeMode, width, height, maxEdge, opacity,
            snapToGrid, renderScale, fillMode, levelMode, changeOnWake,
            pinned, frameStyle, posX, posY, includeSubfolders, excludedPaths,
            animationMode, animationMaxFPS, animationQuality, animationLoopLimit,
            animationSpeed, animationPauseOnLowPower, animationPauseOnBattery,
            clickThrough, ghostOnHover, isHidden,
        ]
    }

    private func k(_ name: String) -> String {
        widgetID == Self.defaultWidgetID ? name : "w.\(widgetID).\(name)"
    }

    static func filesNamespace(for widgetID: String) -> String {
        "\(widgetID).files"
    }

    private var filesBookmarkNamespace: String {
        Self.filesNamespace(for: widgetID)
    }

    /// Dọn sạch toàn bộ dữ liệu UserDefaults & bookmark khi người dùng xoá một khung phụ.
    func removeAllData() {
        for raw in K.allKeys {
            d.removeObject(forKey: k(raw))
        }
        Bookmarks.clear(namespace: widgetID)
        Bookmarks.clear(namespace: filesBookmarkNamespace)
    }

    // MARK: - Nguồn ảnh

    /// Thư mục ảnh.
    ///
    /// `folderPaths` là nguồn sự thật về thứ tự và thành phần. Bookmark chỉ dùng
    /// để sửa đường dẫn khi thư mục đã bị di chuyển — không bao giờ thay thế danh
    /// sách, vì nếu thay thế thì "Bỏ thư mục" sẽ không bao giờ có tác dụng.
    var folders: [URL] {
        let paths = folderPaths
        let located = Bookmarks.resolve(paths, namespace: widgetID)
        return paths.map { located[$0] ?? URL(fileURLWithPath: $0) }
    }

    var folderPaths: [String] {
        get { d.stringArray(forKey: k(K.folders)) ?? [] }
        set {
            d.set(newValue, forKey: k(K.folders))
            Bookmarks.save(newValue.map { URL(fileURLWithPath: $0) }, namespace: widgetID)
        }
    }

    /// Các file ảnh riêng lẻ do người dùng chọn trực tiếp (không quét cả thư mục cha).
    var files: [URL] {
        let paths = filePaths
        let located = Bookmarks.resolve(paths, namespace: filesBookmarkNamespace)
        return paths.map { located[$0] ?? URL(fileURLWithPath: $0) }
    }

    var filePaths: [String] {
        get { d.stringArray(forKey: k(K.files)) ?? [] }
        set {
            d.set(newValue, forKey: k(K.files))
            Bookmarks.save(newValue.map { URL(fileURLWithPath: $0) }, namespace: filesBookmarkNamespace)
        }
    }

    var hasSources: Bool { !folderPaths.isEmpty || !filePaths.isEmpty }

    /// Thư mục đã chọn nhưng hiện không đọc được (ổ chưa mount, thư mục đã xoá).
    var missingFolders: [String] { Bookmarks.missing(folderPaths, namespace: widgetID) }
    var missingFiles: [String] { Bookmarks.missing(filePaths, namespace: filesBookmarkNamespace) }
    var missingSources: [String] { missingFolders + missingFiles }

    // MARK: - Tần suất đổi ảnh

    var interval: TimeInterval {
        get { d.object(forKey: k(K.interval)) == nil ? 30 : d.double(forKey: k(K.interval)) }
        set { d.set(newValue, forKey: k(K.interval)) }
    }

    var randomInterval: Bool {
        get { d.bool(forKey: k(K.randomOn)) }
        set { d.set(newValue, forKey: k(K.randomOn)) }
    }

    var minInterval: TimeInterval {
        get { d.object(forKey: k(K.minInterval)) == nil ? 15 : d.double(forKey: k(K.minInterval)) }
        set { d.set(newValue, forKey: k(K.minInterval)) }
    }

    var maxInterval: TimeInterval {
        get { d.object(forKey: k(K.maxInterval)) == nil ? 300 : d.double(forKey: k(K.maxInterval)) }
        set { d.set(newValue, forKey: k(K.maxInterval)) }
    }

    // MARK: - Hiển thị

    var sizeMode: SizeMode {
        get { SizeMode(rawValue: d.integer(forKey: k(K.sizeMode))) ?? .fitImage }
        set { d.set(newValue.rawValue, forKey: k(K.sizeMode)) }
    }

    var width: CGFloat {
        get { d.object(forKey: k(K.width)) == nil ? 480 : CGFloat(d.double(forKey: k(K.width))) }
        set { d.set(Double(newValue), forKey: k(K.width)) }
    }

    var height: CGFloat {
        get { d.object(forKey: k(K.height)) == nil ? 480 : CGFloat(d.double(forKey: k(K.height))) }
        set { d.set(Double(newValue), forKey: k(K.height)) }
    }

    /// Cạnh dài tối đa cho chế độ fitImage.
    var maxEdge: CGFloat {
        get { d.object(forKey: k(K.maxEdge)) == nil ? 600 : CGFloat(d.double(forKey: k(K.maxEdge))) }
        set { d.set(Double(newValue), forKey: k(K.maxEdge)) }
    }

    var opacity: CGFloat {
        get { d.object(forKey: k(K.opacity)) == nil ? 1 : CGFloat(d.double(forKey: k(K.opacity))) }
        set { d.set(Double(newValue), forKey: k(K.opacity)) }
    }

    /// Bật thì widget luôn "hít" vào ô lưới gần nhất khi thả — không đặt tùy ý.
    var snapToGrid: Bool {
        get { d.object(forKey: k(K.snapToGrid)) == nil ? true : d.bool(forKey: k(K.snapToGrid)) }
        set { d.set(newValue, forKey: k(K.snapToGrid)) }
    }

    /// Hệ số render: 2 = sắc nét trên Retina nhưng giải mã nặng hơn ~4 lần;
    /// 1 = nhẹ hơn nhiều, đổi lại hơi mềm trên màn Retina.
    var renderScale: CGFloat {
        get { d.object(forKey: k(K.renderScale)) == nil ? 2 : CGFloat(d.double(forKey: k(K.renderScale))) }
        set { d.set(Double(newValue), forKey: k(K.renderScale)) }
    }

    /// Chỉ có tác dụng ở chế độ *Kích thước cứng* — hai chế độ còn lại tính
    /// kích thước cửa sổ theo đúng tỉ lệ ảnh nên không bao giờ thừa hay thiếu.
    var fillMode: FillMode {
        get { FillMode(rawValue: d.integer(forKey: k(K.fillMode))) ?? .fit }
        set { d.set(newValue.rawValue, forKey: k(K.fillMode)) }
    }

    var levelMode: LevelMode {
        get {
            guard d.object(forKey: k(K.levelMode)) != nil else { return .floating }
            return LevelMode(rawValue: d.integer(forKey: k(K.levelMode))) ?? .floating
        }
        set { d.set(newValue.rawValue, forKey: k(K.levelMode)) }
    }

    /// Đổi ảnh mỗi lần thức Mac khỏi chế độ ngủ.
    var changeOnWake: Bool {
        get { d.bool(forKey: k(K.changeOnWake)) }
        set { d.set(newValue, forKey: k(K.changeOnWake)) }
    }

    var frameStyle: FrameStyle {
        get {
            guard d.object(forKey: k(K.frameStyle)) != nil else { return .shadow }
            return FrameStyle(rawValue: d.integer(forKey: k(K.frameStyle))) ?? .shadow
        }
        set { d.set(newValue.rawValue, forKey: k(K.frameStyle)) }
    }

    /// Ảnh đang ghim — không bị đổi bởi timer cho tới khi bỏ ghim.
    var pinnedURL: String? {
        get { d.string(forKey: k(K.pinned)) }
        set { d.set(newValue, forKey: k(K.pinned)) }
    }

    var savedOrigin: NSPoint? {
        get {
            guard d.object(forKey: k(K.posX)) != nil, d.object(forKey: k(K.posY)) != nil else { return nil }
            return NSPoint(x: CGFloat(d.double(forKey: k(K.posX))),
                           y: CGFloat(d.double(forKey: k(K.posY))))
        }
        set {
            guard let newValue else { return }
            d.set(Double(newValue.x), forKey: k(K.posX))
            d.set(Double(newValue.y), forKey: k(K.posY))
        }
    }

    /// Quét đệ quy toàn bộ thư mục con khi liệt kê ảnh.
    var includeSubfolders: Bool {
        get { d.object(forKey: k(K.includeSubfolders)) == nil ? true : d.bool(forKey: k(K.includeSubfolders)) }
        set { d.set(newValue, forKey: k(K.includeSubfolders)) }
    }

    /// Danh sách đường dẫn ảnh người dùng chọn "Bỏ qua ảnh này" (không chiếu, không xoá đĩa).
    var excludedPaths: Set<String> {
        get { Set(d.stringArray(forKey: k(K.excludedPaths)) ?? []) }
        set { d.set(Array(newValue), forKey: k(K.excludedPaths)) }
    }

    // MARK: - Khoá xuyên chuột & Ẩn khung

    /// Khoá vị trí và cho phép bấm chuột xuyên qua widget xuống app bên dưới.
    var clickThrough: Bool {
        get { d.bool(forKey: k(K.clickThrough)) }
        set { d.set(newValue, forKey: k(K.clickThrough)) }
    }

    /// Khi đang bật `clickThrough`, tự làm mờ nhẹ khung khi con trỏ chuột đi ngang qua
    /// để dễ đọc chữ bên dưới (chỉ gắn mouse monitor khi bật, 0% CPU lúc tắt).
    var ghostOnHover: Bool {
        get { d.bool(forKey: k(K.ghostOnHover)) }
        set { d.set(newValue, forKey: k(K.ghostOnHover)) }
    }

    /// Ẩn riêng khung ảnh này (0% CPU, 0 wake-up khi đang ẩn).
    var isHidden: Bool {
        get { d.bool(forKey: k(K.isHidden)) }
        set { d.set(newValue, forKey: k(K.isHidden)) }
    }

    // MARK: - Ảnh động (tiết kiệm năng lượng)

    var animationMode: AnimationMode {
        get { AnimationMode(rawValue: d.integer(forKey: k(K.animationMode))) ?? .auto }
        set { d.set(newValue.rawValue, forKey: k(K.animationMode)) }
    }

    /// Trần FPS tối đa cho ảnh động (mặc định 15fps — giảm ~75% wake-up so với 60fps).
    var animationMaxFPS: Int {
        get { d.object(forKey: k(K.animationMaxFPS)) == nil ? 15 : max(5, min(60, d.integer(forKey: k(K.animationMaxFPS)))) }
        set { d.set(max(5, min(60, newValue)), forKey: k(K.animationMaxFPS)) }
    }

    var animationQuality: AnimationQuality {
        get {
            d.object(forKey: k(K.animationQuality)) == nil
                ? .balanced
                : (AnimationQuality(rawValue: d.integer(forKey: k(K.animationQuality))) ?? .balanced)
        }
        set { d.set(newValue.rawValue, forKey: k(K.animationQuality)) }
    }

    /// Số vòng lặp tối đa trước khi tự ngủ đông về 0% CPU (0 = lặp vô hạn).
    var animationLoopLimit: Int {
        get { max(0, d.integer(forKey: k(K.animationLoopLimit))) }
        set { d.set(max(0, newValue), forKey: k(K.animationLoopLimit)) }
    }

    /// Hệ số tốc độ phát (0.5×, 0.75×, 1.0×, 1.5×).
    var animationSpeed: Double {
        get {
            guard d.object(forKey: k(K.animationSpeed)) != nil else { return 1.0 }
            let v = d.double(forKey: k(K.animationSpeed))
            return v > 0 ? max(0.25, min(4.0, v)) : 1.0
        }
        set { d.set(max(0.25, min(4.0, newValue)), forKey: k(K.animationSpeed)) }
    }

    /// Tự động đóng băng ảnh động khi macOS bật Low Power Mode (mặc định bật).
    var animationPauseOnLowPower: Bool {
        get { d.object(forKey: k(K.animationPauseOnLowPower)) == nil ? true : d.bool(forKey: k(K.animationPauseOnLowPower)) }
        set { d.set(newValue, forKey: k(K.animationPauseOnLowPower)) }
    }

    /// Chỉ chạy ảnh động khi cắm sạc (khi dùng pin sẽ giữ khung tĩnh, 0% CPU).
    var animationPauseOnBattery: Bool {
        get { d.bool(forKey: k(K.animationPauseOnBattery)) }
        set { d.set(newValue, forKey: k(K.animationPauseOnBattery)) }
    }
}