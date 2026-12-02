import AppKit

/// Một phiên khung ảnh độc lập (mỗi cửa sổ trong chế độ Đa khung ảnh là 1 `WidgetInstance`).
///
/// Mỗi instance sở hữu `Settings(widgetID:)`, `WidgetWindow`, `FolderWatcher`,
/// lịch sử ảnh và bộ hẹn giờ riêng — nhưng dùng chung 1 `ImageStore` cache và 1 tiến trình
/// để giữ RAM/CPU ở mức tối thiểu.
final class WidgetInstance: NSObject {
    let id: String
    let settings: Settings
    let widget: WidgetWindow

    private var timer: Timer?
    private(set) var images: [URL] = []
    private var lastIndex: Int = -1
    /// Lịch sử các ảnh đã xem gần đây (để nút ‹ lùi đúng về ảnh vừa chiếu).
    private var history: [String] = []

    var isPinned: Bool { settings.pinnedURL != nil }
    private(set) var paused = false
    private var screenAsleep = false
    private var isOccluded = false
    private var isGloballyHidden = false

    private var retryScheduled = false
    private var rescanPending = false
    private var rescanScheduled = false
    private var reloadToken = 0

    /// Hàng đợi nền dùng chung giữa các widget để tránh quét đồng loạt nhiều thư mục lớn cùng lúc.
    private static let scanQueue = DispatchQueue(label: "local.litepic.scan", qos: .userInitiated)

    private let watcher = FolderWatcher()
    private var occlusionObserver: NSObjectProtocol?

    var onStateChanged: (() -> Void)?
    var onPruneCacheNeeded: (() -> Void)?
    var onRequestDelete: ((WidgetInstance) -> Void)?

    var isEffectivelyHidden: Bool { isGloballyHidden || settings.isHidden }

    var needsGhostMonitor: Bool {
        !isEffectivelyHidden && !screenAsleep && settings.clickThrough && settings.ghostOnHover
    }

    var pixelBucket: Int {
        ImageStore.pixelBucket(for: widget.displayMaxPixel)
    }

    private static let intervalChoices: [(String, Int)] = [
        ("15 giây", 15), ("30 giây", 30), ("1 phút", 60),
        ("5 phút", 300), ("10 phút", 600), ("30 phút", 1800),
    ]
    private static let maxEdgeChoices = [360, 520, 700, 900]
    private static let widthChoices: [CGFloat] = [320, 480, 700]
    private static let fixedChoices: [(String, CGFloat, CGFloat)] = [
        ("Dọc 360×480", 360, 480),
        ("Ngang 480×360", 480, 360),
        ("Vuông 480×480", 480, 480),
        ("Rộng 640×360", 640, 360),
    ]
    private static let opacityChoices: [Int] = [40, 60, 80, 100]
    private static let animFPSChoices: [(String, Int)] = [
        ("10 FPS (siêu tiết kiệm)", 10),
        ("15 FPS (cân bằng)", 15),
        ("24 FPS (mượt)", 24),
        ("30 FPS (tối đa)", 30),
    ]
    private static let animLoopChoices: [(String, Int)] = [
        ("Lặp vô hạn", 0),
        ("1 vòng rồi nghỉ", 1),
        ("3 vòng rồi nghỉ", 3),
        ("5 vòng rồi nghỉ", 5),
    ]
    private static let animSpeedChoices: [(String, Int)] = [
        ("0.5× (chậm)", 50),
        ("0.75× (dịu)", 75),
        ("1× (gốc)", 100),
        ("1.5× (nhanh)", 150),
    ]

    init(id: String) {
        self.id = id
        let s = Settings(widgetID: id)
        self.settings = s
        self.widget = WidgetWindow(settings: s)
        super.init()
    }

    deinit {
        if let o = occlusionObserver {
            NotificationCenter.default.removeObserver(o)
        }
    }

    // MARK: - Vòng đời

    func start(lowPower: Bool, onBattery: Bool, globallyHidden: Bool) {
        isGloballyHidden = globallyHidden

        watcher.onChange = { [weak self] in
            guard let self else { return }
            self.rescanPending = true
            if !self.rescanScheduled {
                self.rescanScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self else { return }
                    self.rescanScheduled = false
                    guard self.rescanPending else { return }
                    self.rescanPending = false
                    self.reload(fromWatcher: true)
                }
            }
        }

        // Tạm dừng đổi ảnh và đóng băng ảnh động khi khung này bị che khuất 100%.
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: widget.window,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            guard self.widget.window.isVisible else { return }
            let visible = self.widget.window.occlusionState.contains(.visible)
            if !visible {
                if !self.isOccluded {
                    self.isOccluded = true
                    self.timer?.invalidate()
                    self.timer = nil
                    self.syncAnimationEnvironment()
                }
            } else if self.isOccluded {
                self.isOccluded = false
                self.syncAnimationEnvironment()
                self.scheduleTimer()
            }
        }

        widget.updatePowerState(lowPower: lowPower, onBattery: onBattery)
        widget.setUserHidden(isEffectivelyHidden)
        widget.applyClickThrough()

        widget.wireControls(
            onPrev: { [weak self] in self?.step(-1) },
            onNext: { [weak self] in self?.step(1) },
            onPin: { [weak self] in self?.togglePin() }
        )
        widget.wireDrop { [weak self] urls in self?.adoptDroppedFiles(urls) }
        widget.onLevelChanged = { [weak self] in self?.onStateChanged?() }
        widget.onSizeChanged = { [weak self] in
            self?.onPruneCacheNeeded?()
            self?.onStateChanged?()
        }
        widget.setControlsVisible(false)
        widget.setPinned(isPinned)

        reload()
    }

    func shutdown() {
        timer?.invalidate()
        timer = nil
        watcher.stop()
        if let o = occlusionObserver {
            NotificationCenter.default.removeObserver(o)
            occlusionObserver = nil
        }
        widget.closeAndCleanup()
    }

    // MARK: - Trạng thái toàn cục do AppController điều phối

    func setPowerState(lowPower: Bool, onBattery: Bool) {
        widget.updatePowerState(lowPower: lowPower, onBattery: onBattery)
    }

    func setScreenAsleep(_ asleep: Bool) {
        screenAsleep = asleep
        if asleep {
            timer?.invalidate()
            timer = nil
            widget.setGhosted(false, animated: false)
        } else {
            scheduleTimer()
        }
        syncAnimationEnvironment()
    }

    func handleScreenWake() {
        screenAsleep = false
        syncAnimationEnvironment()
        if settings.changeOnWake && !isEffectivelyHidden {
            advance()
        }
        scheduleTimer()
    }

    func setGlobalHidden(_ hidden: Bool) {
        guard isGloballyHidden != hidden else { return }
        isGloballyHidden = hidden
        applyVisibilityState()
    }

    func setClickThrough(_ enabled: Bool) {
        guard settings.clickThrough != enabled else { return }
        settings.clickThrough = enabled
        widget.applyClickThrough()
    }

    func updateGhostForMouseLocation(_ mouseInScreen: NSPoint) {
        guard needsGhostMonitor, widget.window.isVisible else {
            widget.setGhosted(false, animated: true)
            return
        }
        let visualInScreen = widget.window.convertToScreen(widget.visualWidgetRect)
        widget.setGhosted(NSPointInRect(mouseInScreen, visualInScreen), animated: true)
    }

    private func applyVisibilityState() {
        let hidden = isEffectivelyHidden
        widget.setUserHidden(hidden)
        if hidden {
            timer?.invalidate()
            timer = nil
        } else {
            scheduleTimer()
        }
        syncAnimationEnvironment()
    }

    private func syncAnimationEnvironment() {
        widget.setAnimationEnvironmentPaused(paused || screenAsleep || isOccluded || isEffectivelyHidden)
    }

    /// Nhãn ngắn gọn phân biệt khung ảnh trong Menu Bar khi có nhiều khung.
    func displayTitle(index: Int) -> String {
        var title = "Khung \(index + 1)"
        if let first = settings.folderPaths.first {
            let name = URL(fileURLWithPath: first).lastPathComponent
            if !name.isEmpty {
                title += " — \(name)"
            }
        } else if let firstFile = settings.filePaths.first {
            let name = URL(fileURLWithPath: firstFile).lastPathComponent
            if !name.isEmpty {
                title += settings.filePaths.count > 1
                    ? " — \(name) (+\(settings.filePaths.count - 1))"
                    : " — \(name)"
            }
        } else {
            title += " (trống)"
        }
        if settings.clickThrough {
            title += " 🔒"
        }
        if settings.isHidden {
            title += " (ẩn)"
        }
        return title
    }

    // MARK: - Dựng menu cho riêng khung này

    func updateContextMenu(title: String?, showIndividualHide: Bool, canDelete: Bool) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        populateMenu(menu, headerTitle: title, showIndividualHide: showIndividualHide, canDelete: canDelete)
        widget.setContextMenu(menu)
    }

    func populateMenu(_ m: NSMenu,
                      headerTitle: String? = nil,
                      showIndividualHide: Bool,
                      canDelete: Bool) {
        if let headerTitle {
            let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
            header.isEnabled = false
            m.addItem(header)
            m.addItem(.separator())
        }

        let levelMenu = NSMenu()
        for mode in LevelMode.allCases {
            add(levelMenu, mode.title, #selector(pickLevel), tag: mode.rawValue,
                state: settings.levelMode == mode ? .on : .off)
        }
        m.addItem(submenu("Hiển thị", levelMenu))

        add(m, "Khoá xuyên chuột", #selector(toggleClickThrough),
            state: settings.clickThrough ? .on : .off)
        add(m, "Mờ khi rê chuột qua", #selector(toggleGhostOnHover),
            state: (settings.clickThrough && settings.ghostOnHover) ? .on : .off)
        if showIndividualHide {
            add(m, settings.isHidden ? "Hiện khung này" : "Ẩn khung này",
                #selector(toggleIndividualHidden),
                state: settings.isHidden ? .on : .off)
        }
        m.addItem(.separator())

        add(m, "Chọn file ảnh…", #selector(chooseFiles))
        add(m, "Chọn thư mục ảnh…", #selector(chooseFolders))
        if settings.hasSources {
            add(m, "Thêm ảnh / thư mục…", #selector(addSources))
            add(m, "Bỏ nguồn ảnh (\(images.count) ảnh)", #selector(clearSources))
        }
        let gone = settings.missingSources
        if !gone.isEmpty {
            let note = NSMenuItem(
                title: "\(gone.count) nguồn ảnh không mở được (ổ chưa mount?)",
                action: nil, keyEquivalent: "")
            note.isEnabled = false
            m.addItem(note)
        }
        m.addItem(.separator())

        m.addItem(submenu("Đổi ảnh", intervalMenu()))
        m.addItem(submenu("Kích thước", sizeMenu()))

        let qualityMenu = NSMenu()
        for (label, value) in [("Sắc nét (2×)", 2), ("Tiết kiệm (1×)", 1)] {
            add(qualityMenu, label, #selector(pickRenderScale), tag: value,
                state: Int(settings.renderScale) == value ? .on : .off)
        }
        m.addItem(submenu("Chất lượng", qualityMenu))

        if settings.sizeMode == .fixed {
            let fillMenu = NSMenu()
            for f in FillMode.allCases {
                add(fillMenu, f.title, #selector(pickFillMode), tag: f.rawValue,
                    state: settings.fillMode == f ? .on : .off)
            }
            m.addItem(submenu("Cách điền ảnh", fillMenu))
        }

        let opacityMenu = NSMenu()
        for pct in Self.opacityChoices {
            add(opacityMenu, "\(pct)%", #selector(pickOpacity), tag: pct,
                state: Int(settings.opacity * 100) == pct ? .on : .off)
        }
        m.addItem(submenu("Độ mờ", opacityMenu))

        let frameMenu = NSMenu()
        for f in FrameStyle.allCases {
            add(frameMenu, f.title, #selector(pickFrame), tag: f.rawValue,
                state: settings.frameStyle == f ? .on : .off)
        }
        m.addItem(submenu("Khung ảnh", frameMenu))
        m.addItem(submenu("Ảnh động", animationMenu()))

        add(m, "Đổi ảnh khi thức dậy", #selector(toggleChangeOnWake),
            state: settings.changeOnWake ? .on : .off)
        add(m, "Bao gồm thư mục con", #selector(toggleIncludeSubfolders),
            state: settings.includeSubfolders ? .on : .off)
        m.addItem(.separator())

        let hint = NSMenuItem(title: "Kéo xong là tự hít vào lưới", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        m.addItem(hint)
        add(m, "Đặt tự do (không hít lưới)", #selector(toggleSnap),
            state: settings.snapToGrid ? .off : .on)
        add(m, paused ? "Tiếp tục phát" : "Tạm dừng",
            #selector(togglePause), state: paused ? .on : .off)

        m.addItem(.separator())
        if widget.currentURL != nil {
            add(m, "Mở ảnh trong Finder", #selector(revealCurrent))
            add(m, "Sao chép ảnh", #selector(copyCurrentImage))
            add(m, "Bỏ qua ảnh này", #selector(excludeCurrentPhoto))
        }
        if !settings.excludedPaths.isEmpty {
            add(m, "Khôi phục \(settings.excludedPaths.count) ảnh đã bỏ qua", #selector(resetExcludedPhotos))
        }

        if canDelete {
            m.addItem(.separator())
            add(m, "Xoá khung ảnh này", #selector(deleteSelf))
        }
    }

    private func intervalMenu() -> NSMenu {
        let sub = NSMenu()
        add(sub, "Ngẫu nhiên", #selector(toggleRandom), state: settings.randomInterval ? .on : .off)
        sub.addItem(.separator())
        for (label, secs) in Self.intervalChoices {
            add(sub, label, #selector(pickInterval), tag: secs,
                state: !settings.randomInterval && settings.interval == Double(secs) ? .on : .off)
        }
        return sub
    }

    private func animationMenu() -> NSMenu {
        let sub = NSMenu()
        for mode in AnimationMode.allCases {
            add(sub, mode.title, #selector(pickAnimationMode), tag: mode.rawValue,
                state: settings.animationMode == mode ? .on : .off)
        }
        sub.addItem(.separator())

        let fpsMenu = NSMenu()
        for (label, fps) in Self.animFPSChoices {
            add(fpsMenu, label, #selector(pickAnimationFPS), tag: fps,
                state: settings.animationMaxFPS == fps ? .on : .off)
        }
        sub.addItem(submenu("Giới hạn FPS", fpsMenu))

        let animQualityMenu = NSMenu()
        for q in AnimationQuality.allCases {
            add(animQualityMenu, q.title, #selector(pickAnimationQuality), tag: q.rawValue,
                state: settings.animationQuality == q ? .on : .off)
        }
        sub.addItem(submenu("Chất lượng ảnh động", animQualityMenu))

        let loopMenu = NSMenu()
        for (label, limit) in Self.animLoopChoices {
            add(loopMenu, label, #selector(pickAnimationLoopLimit), tag: limit,
                state: settings.animationLoopLimit == limit ? .on : .off)
        }
        sub.addItem(submenu("Giới hạn vòng lặp", loopMenu))

        let speedMenu = NSMenu()
        let curSpeedPct = Int((settings.animationSpeed * 100).rounded())
        for (label, pct) in Self.animSpeedChoices {
            add(speedMenu, label, #selector(pickAnimationSpeed), tag: pct,
                state: curSpeedPct == pct ? .on : .off)
        }
        sub.addItem(submenu("Tốc độ phát", speedMenu))

        sub.addItem(.separator())
        add(sub, "Dừng khi Nguồn điện thấp", #selector(toggleAnimationPauseLowPower),
            state: settings.animationPauseOnLowPower ? .on : .off)
        add(sub, "Chỉ chạy khi cắm sạc", #selector(toggleAnimationPauseBattery),
            state: settings.animationPauseOnBattery ? .on : .off)

        if let reason = widget.animationPowerThrottleReason {
            let note = NSMenuItem(title: reason, action: nil, keyEquivalent: "")
            note.isEnabled = false
            sub.addItem(note)
        }
        return sub
    }

    private func sizeMenu() -> NSMenu {
        let sub = NSMenu()
        for mode in SizeMode.allCases {
            add(sub, mode.title, #selector(pickSizeMode), tag: mode.rawValue,
                state: settings.sizeMode == mode ? .on : .off)
        }
        sub.addItem(.separator())

        switch settings.sizeMode {
        case .fitImage:
            for edge in Self.maxEdgeChoices {
                add(sub, "Cạnh lớn \(edge)pt", #selector(pickMaxEdge), tag: edge,
                    state: Int(settings.maxEdge) == edge ? .on : .off)
            }
        case .fitWidth:
            for w in Self.widthChoices {
                add(sub, "Rộng \(Int(w))pt", #selector(pickWidth), tag: Int(w),
                    state: Int(settings.width) == Int(w) ? .on : .off)
            }
        case .fixed:
            for (label, w, h) in Self.fixedChoices {
                let mi = NSMenuItem(title: label, action: #selector(pickFixed), keyEquivalent: "")
                mi.target = self
                mi.tag = Int(w)
                mi.representedObject = ["w": w, "h": h]
                mi.state = (Int(settings.width), Int(settings.height)) == (Int(w), Int(h)) ? .on : .off
                sub.addItem(mi)
            }
        }
        return sub
    }

    private func add(_ menu: NSMenu,
                     _ title: String,
                     _ action: Selector,
                     tag: Int = 0,
                     state: NSControl.StateValue = .off) {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
        mi.target = self
        mi.tag = tag
        mi.state = state
        menu.addItem(mi)
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        mi.submenu = menu
        return mi
    }

    // MARK: - Nguồn ảnh

    func reload(fromWatcher: Bool = false,
                suppressAutoAdvance: Bool = false,
                onComplete: (() -> Void)? = nil) {
        let folders = settings.folders
        let singleFiles = settings.files
        let includeSub = settings.includeSubfolders
        let excluded = settings.excludedPaths
        let activeURL = widget.currentURL

        watcher.watch(Self.watchDirectories(folders: folders, files: singleFiles))

        reloadToken += 1
        let token = reloadToken

        if folders.isEmpty && singleFiles.isEmpty {
            finishReload(newImages: [],
                         sourceSummary: "0 nguon",
                         currentFileChanged: false,
                         suppressAutoAdvance: suppressAutoAdvance,
                         onComplete: onComplete)
            return
        }

        Self.scanQueue.async { [weak self] in
            var currentFileChanged = false
            if fromWatcher {
                let prevKey = activeURL.flatMap { ImageStore.cachedKey(for: $0) }
                ImageStore.invalidateMetadata()
                if let cur = activeURL, let prevKey {
                    currentFileChanged = (ImageStore.contentKey(for: cur) != prevKey)
                }
            }
            let newImages = ImageStore.files(in: folders,
                                             files: singleFiles,
                                             includeSubfolders: includeSub,
                                             excludedPaths: excluded)
            DispatchQueue.main.async {
                guard let self, self.reloadToken == token else { return }
                self.finishReload(newImages: newImages,
                                  sourceSummary: "\(folders.count) thu muc, \(singleFiles.count) file le",
                                  currentFileChanged: currentFileChanged,
                                  suppressAutoAdvance: suppressAutoAdvance,
                                  onComplete: onComplete)
            }
        }
    }

    private func finishReload(newImages: [URL],
                              sourceSummary: String,
                              currentFileChanged: Bool,
                              suppressAutoAdvance: Bool,
                              onComplete: (() -> Void)?) {
        let oldImages = images
        let currentPath = images.indices.contains(lastIndex) ? images[lastIndex].path : nil

        Diag.log("reload[\(id)]: \(newImages.count) anh tu \(sourceSummary)")

        if newImages == oldImages && (!newImages.isEmpty || widget.isEmptyState) {
            onStateChanged?()
            if currentFileChanged, let cur = widget.currentURL {
                widget.show(cur)
            }
            onComplete?()
            return
        }

        images = newImages
        onStateChanged?()
        scheduleTimer()
        onPruneCacheNeeded?()

        if !images.isEmpty {
            ImageStore.invalidateMetadata()
            if let currentPath, let idx = images.firstIndex(where: { $0.path == currentPath }) {
                lastIndex = idx
                if currentFileChanged {
                    widget.show(images[idx])
                }
            } else {
                lastIndex = -1
                if !suppressAutoAdvance {
                    advance()
                }
            }
        } else {
            lastIndex = -1
            history.removeAll()
            isOccluded = false
            widget.showEmpty { [weak self] in
                self?.chooseSources()
            }
        }
        onComplete?()
    }

    private static func watchDirectories(folders: [URL], files: [URL]) -> [URL] {
        var seen: Set<String> = []
        var out: [URL] = []
        for u in folders {
            let std = u.standardizedFileURL.path
            if seen.insert(std).inserted { out.append(u) }
        }
        var extraParents: [URL] = []
        for f in files {
            let parent = f.deletingLastPathComponent()
            let std = parent.standardizedFileURL.path
            if seen.insert(std).inserted { extraParents.append(parent) }
        }
        extraParents.sort { $0.path < $1.path }
        out.append(contentsOf: extraParents)
        return out
    }

    private final class SourcePanelDelegate: NSObject, NSOpenSavePanelDelegate {
        func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if vals?.isPackage == true { return false }
            if vals?.isDirectory == true { return true }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return true
            }
            return ImageStore.supported.contains(url.pathExtension.lowercased())
        }
    }

    private func pickSourceURLs(allowFiles: Bool, allowFolders: Bool, message: String) -> [URL]? {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        let delegate = SourcePanelDelegate()
        panel.delegate = delegate
        panel.canChooseDirectories = allowFolders
        panel.canChooseFiles = allowFiles
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = "Chọn"
        panel.message = message
        let response = withExtendedLifetime(delegate) {
            panel.runModal()
        }
        return response == .OK ? panel.urls : nil
    }

    private func replaceSources(folders: [URL], files: [URL]) {
        guard !folders.isEmpty || !files.isEmpty else { return }
        _ = unexclude(files)
        settings.pinnedURL = nil
        widget.setPinned(false)
        history.removeAll()
        let folderList = folders.map(\.path)
        let includeSub = settings.includeSubfolders
        settings.folderPaths = folderList
        settings.filePaths = files
            .filter { !isFile($0, coveredBy: folderList, includeSubfolders: includeSub) }
            .map(\.path)
        reload()
    }

    @objc func chooseFiles() {
        guard let urls = pickSourceURLs(
            allowFiles: true,
            allowFolders: false,
            message: "Chọn một hoặc nhiều file ảnh / ảnh động"
        ) else { return }
        replaceSources(folders: [], files: partitionURLs(urls).files)
    }

    @objc func chooseFolders() {
        guard let urls = pickSourceURLs(
            allowFiles: false,
            allowFolders: true,
            message: "Chọn một hoặc nhiều thư mục chứa ảnh"
        ) else { return }
        replaceSources(folders: partitionURLs(urls).folders, files: [])
    }

    @objc func chooseSources() {
        guard let urls = pickSourceURLs(
            allowFiles: true,
            allowFolders: true,
            message: "Chọn file ảnh hoặc thư mục chứa ảnh"
        ) else { return }
        let (folders, files) = partitionURLs(urls)
        replaceSources(folders: folders, files: files)
    }

    @objc private func addSources() {
        guard let urls = pickSourceURLs(
            allowFiles: true,
            allowFolders: true,
            message: "Chọn thêm file ảnh hoặc thư mục"
        ) else { return }
        mergeAddedURLs(urls, pinSingleFile: false)
    }

    @objc private func clearSources() {
        reloadToken += 1
        settings.folderPaths = []
        settings.filePaths = []
        settings.pinnedURL = nil
        widget.setPinned(false)
        images = []
        lastIndex = -1
        history.removeAll()
        isOccluded = false
        watcher.stop()
        timer?.invalidate()
        timer = nil
        widget.showEmpty { [weak self] in
            self?.chooseSources()
        }
        onStateChanged?()
    }

    // MARK: - Timer & chuyển ảnh

    private func scheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard !paused, !screenAsleep, !isOccluded, !isEffectivelyHidden, images.count > 1 else { return }

        let interval: TimeInterval
        if settings.randomInterval {
            let lo = min(settings.minInterval, settings.maxInterval)
            let hi = max(settings.minInterval, settings.maxInterval)
            interval = Double.random(in: lo...max(lo + 1, hi))
        } else {
            interval = settings.interval
        }

        let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.advance()
            self.scheduleTimer()
        }
        t.tolerance = interval * 0.15
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func advance() {
        guard !images.isEmpty else { return }
        if widget.busy {
            guard !retryScheduled else { return }
            retryScheduled = true
            Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
                self?.retryScheduled = false
                self?.advance()
            }
            return
        }
        if isPinned { showPinnedIfNeeded(); return }
        var idx: Int
        if images.count == 1 {
            idx = 0
        } else {
            idx = Int.random(in: 0..<images.count)
            if idx == lastIndex { idx = (idx + 1) % images.count }
        }
        if images.indices.contains(lastIndex) {
            history.append(images[lastIndex].path)
            if history.count > 30 { history.removeFirst() }
        }
        lastIndex = idx
        widget.show(images[idx])
    }

    private func showPinnedIfNeeded() {
        guard let p = settings.pinnedURL,
              images.contains(where: { $0.path == p }) else { return }
        let curPath = images.indices.contains(lastIndex) ? images[lastIndex].path : nil
        if curPath != p, let i = images.firstIndex(where: { $0.path == p }) {
            lastIndex = i
            widget.show(images[i])
        }
    }

    private func step(_ delta: Int) {
        guard !images.isEmpty else { return }
        if isPinned {
            settings.pinnedURL = nil
            widget.setPinned(false)
        }
        let cur = images.indices.contains(lastIndex) ? lastIndex : 0
        let next: Int
        if delta < 0 {
            var foundPrev: Int? = nil
            while let prevPath = history.popLast() {
                if let idx = images.firstIndex(where: { $0.path == prevPath }), idx != cur {
                    foundPrev = idx
                    break
                }
            }
            next = foundPrev ?? (((cur + delta) % images.count + images.count) % images.count)
        } else {
            if images.indices.contains(lastIndex) {
                history.append(images[lastIndex].path)
                if history.count > 30 { history.removeFirst() }
            }
            next = (cur + delta) % images.count
        }
        lastIndex = next
        widget.show(images[next], userInitiated: true)
        scheduleTimer()
        onStateChanged?()
    }

    private func partitionURLs(_ urls: [URL]) -> (folders: [URL], files: [URL]) {
        let fm = FileManager.default
        var folders: [URL] = []
        var files: [URL] = []
        var seenFolders: Set<String> = []
        var seenFiles: Set<String> = []

        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else {
                Diag.log("bo qua (khong ton tai): \(u.path)")
                continue
            }
            let std = u.standardizedFileURL.path
            if isDir.boolValue {
                if seenFolders.insert(std).inserted { folders.append(u) }
            } else if ImageStore.supported.contains(u.pathExtension.lowercased()) {
                if seenFiles.insert(std).inserted { files.append(u) }
            }
        }
        return (folders, files)
    }

    private func isFile(_ file: URL, coveredBy folderPaths: [String], includeSubfolders: Bool) -> Bool {
        let fileStd = file.standardizedFileURL.path
        let parentStd = file.deletingLastPathComponent().standardizedFileURL.path
        for dirPath in folderPaths {
            let dirStd = URL(fileURLWithPath: dirPath).standardizedFileURL.path
            if includeSubfolders {
                let prefix = dirStd == "/" ? "/" : dirStd + "/"
                if fileStd.hasPrefix(prefix) { return true }
            } else if parentStd == dirStd {
                return true
            }
        }
        return false
    }

    private func unexclude(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, !settings.excludedPaths.isEmpty else { return false }
        var excluded = settings.excludedPaths
        var changed = false
        let stdTargets = Set(urls.map { $0.standardizedFileURL.path })
        for u in urls where excluded.remove(u.path) != nil { changed = true }
        for std in stdTargets where excluded.remove(std) != nil { changed = true }
        for existing in Array(excluded) where stdTargets.contains(URL(fileURLWithPath: existing).standardizedFileURL.path) {
            excluded.remove(existing)
            changed = true
        }
        if changed { settings.excludedPaths = excluded }
        return changed
    }

    func adoptDroppedFiles(_ urls: [URL], onComplete: (() -> Void)? = nil) {
        mergeAddedURLs(urls, pinSingleFile: true, onComplete: onComplete)
    }

    private func mergeAddedURLs(_ urls: [URL], pinSingleFile: Bool, onComplete: (() -> Void)? = nil) {
        let (droppedDirs, droppedFiles) = partitionURLs(urls)
        let excludedChanged = unexclude(droppedFiles)

        var folderPaths = settings.folderPaths
        var folderStdSet = Set(folderPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        var foldersChanged = false
        for dir in droppedDirs {
            let std = dir.standardizedFileURL.path
            if !folderPaths.contains(dir.path) && folderStdSet.insert(std).inserted {
                folderPaths.append(dir.path)
                foldersChanged = true
            }
        }

        let includeSub = settings.includeSubfolders
        var filePaths = settings.filePaths
        var filesChanged = false
        if foldersChanged && !filePaths.isEmpty {
            let kept = filePaths.filter {
                !isFile(URL(fileURLWithPath: $0), coveredBy: folderPaths, includeSubfolders: includeSub)
            }
            if kept.count != filePaths.count {
                filePaths = kept
                filesChanged = true
            }
        }

        var fileStdSet = Set(filePaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        for f in droppedFiles {
            guard !isFile(f, coveredBy: folderPaths, includeSubfolders: includeSub) else { continue }
            let std = f.standardizedFileURL.path
            if !filePaths.contains(f.path) && fileStdSet.insert(std).inserted {
                filePaths.append(f.path)
                filesChanged = true
            }
        }

        let changed = foldersChanged || filesChanged || excludedChanged
        Diag.log("source[\(id)]: \(urls.count) muc, \(changed ? "co thay doi" : "khong doi gi")")

        let applySelection: () -> Void = { [weak self] in
            guard let self else { return }
            guard let pick = droppedFiles.first else {
                if foldersChanged { self.widget.settleNow() }
                self.onStateChanged?()
                onComplete?()
                return
            }
            let pickStd = pick.standardizedFileURL.path
            if let i = self.images.firstIndex(where: {
                $0.path == pick.path || $0.standardizedFileURL.path == pickStd
            }) {
                self.lastIndex = i
                self.widget.show(self.images[i], evenIfBusy: true, userInitiated: true)
                if pinSingleFile && droppedFiles.count == 1 && self.images.count > 1 {
                    self.settings.pinnedURL = self.images[i].path
                    self.widget.setPinned(true)
                }
            } else if !self.images.isEmpty && self.lastIndex < 0 {
                self.advance()
            }
            self.onStateChanged?()
            onComplete?()
        }

        if foldersChanged { settings.folderPaths = folderPaths }
        if filesChanged { settings.filePaths = filePaths }
        if changed {
            reload(suppressAutoAdvance: droppedFiles.first != nil, onComplete: applySelection)
        } else {
            applySelection()
        }
    }

    private func togglePin() {
        if isPinned {
            settings.pinnedURL = nil
        } else if images.indices.contains(lastIndex) {
            settings.pinnedURL = images[lastIndex].path
        }
        widget.setPinned(isPinned)
        onStateChanged?()
    }

    private func applyAppearance() {
        widget.applyAll()
        if lastIndex >= 0 && lastIndex < images.count {
            widget.show(images[lastIndex], evenIfBusy: true, userInitiated: true)
        }
        onPruneCacheNeeded?()
        onStateChanged?()
    }

    // MARK: - Hành động menu

    @objc private func toggleClickThrough() {
        settings.clickThrough.toggle()
        widget.applyClickThrough()
        onStateChanged?()
    }

    @objc private func toggleGhostOnHover() {
        if !settings.clickThrough {
            // Bật "Mờ khi rê chuột qua" tự bật luôn Khoá xuyên chuột để hiệu quả ngay lập tức.
            settings.clickThrough = true
            settings.ghostOnHover = true
            widget.applyClickThrough()
        } else {
            settings.ghostOnHover.toggle()
            if !settings.ghostOnHover {
                widget.setGhosted(false, animated: true)
            }
        }
        onStateChanged?()
    }

    @objc private func toggleIndividualHidden() {
        settings.isHidden.toggle()
        applyVisibilityState()
        onStateChanged?()
    }

    @objc private func deleteSelf() {
        onRequestDelete?(self)
    }

    @objc private func toggleRandom() {
        settings.randomInterval.toggle()
        scheduleTimer()
        onStateChanged?()
    }

    @objc private func pickInterval(_ sender: NSMenuItem) {
        settings.interval = Double(sender.tag)
        settings.randomInterval = false
        scheduleTimer()
        onStateChanged?()
    }

    @objc private func pickSizeMode(_ sender: NSMenuItem) {
        settings.sizeMode = SizeMode(rawValue: sender.tag) ?? .fitImage
        applyAppearance()
    }

    @objc private func pickMaxEdge(_ sender: NSMenuItem) {
        settings.maxEdge = CGFloat(sender.tag)
        applyAppearance()
    }

    @objc private func pickWidth(_ sender: NSMenuItem) {
        settings.width = CGFloat(sender.tag)
        applyAppearance()
    }

    @objc private func pickFixed(_ sender: NSMenuItem) {
        if let d = sender.representedObject as? [String: CGFloat] {
            settings.width = d["w"] ?? 480
            settings.height = d["h"] ?? 480
        }
        applyAppearance()
    }

    @objc private func pickFillMode(_ sender: NSMenuItem) {
        settings.fillMode = FillMode(rawValue: sender.tag) ?? .fit
        widget.applyAll()
        onStateChanged?()
    }

    @objc private func revealCurrent(_ sender: Any?) {
        widget.revealCurrentInFinder()
    }

    @objc private func copyCurrentImage() {
        guard let url = widget.currentURL else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        var items: [NSPasteboardWriting] = [url as NSURL]
        if let img = widget.currentImageRef ?? NSImage(contentsOf: url) {
            items.append(img)
        }
        pb.writeObjects(items)
    }

    @objc private func excludeCurrentPhoto() {
        guard let path = widget.currentURL?.path else { return }
        var excluded = settings.excludedPaths
        excluded.insert(path)
        settings.excludedPaths = excluded

        images.removeAll { $0.path == path }
        history.removeAll { $0 == path }
        if isPinned && settings.pinnedURL == path {
            settings.pinnedURL = nil
            widget.setPinned(false)
        }
        lastIndex = -1
        if images.isEmpty {
            widget.showEmpty { [weak self] in self?.chooseSources() }
        } else {
            advance()
        }
        onStateChanged?()
    }

    @objc private func resetExcludedPhotos() {
        settings.excludedPaths = []
        reload()
    }

    @objc private func toggleIncludeSubfolders() {
        settings.includeSubfolders.toggle()
        reload()
    }

    @objc private func pickOpacity(_ sender: NSMenuItem) {
        settings.opacity = CGFloat(sender.tag) / 100
        widget.applyOpacity()
        onStateChanged?()
    }

    @objc private func pickRenderScale(_ sender: NSMenuItem) {
        settings.renderScale = CGFloat(sender.tag)
        onPruneCacheNeeded?()
        onStateChanged?()
        if lastIndex >= 0 && lastIndex < images.count {
            widget.show(images[lastIndex], evenIfBusy: true, userInitiated: true)
        }
    }

    @objc private func pickFrame(_ sender: NSMenuItem) {
        settings.frameStyle = FrameStyle(rawValue: sender.tag) ?? .shadow
        widget.applyAll()
        if lastIndex >= 0 && lastIndex < images.count {
            widget.show(images[lastIndex], evenIfBusy: true, userInitiated: true)
        }
        onStateChanged?()
    }

    @objc private func toggleChangeOnWake() {
        settings.changeOnWake.toggle()
        onStateChanged?()
    }

    @objc private func pickLevel(_ sender: NSMenuItem) {
        settings.levelMode = LevelMode(rawValue: sender.tag) ?? .floating
        widget.applyLevel()
        onStateChanged?()
    }

    @objc private func toggleSnap() {
        settings.snapToGrid.toggle()
        if settings.snapToGrid {
            widget.settleNow()
        }
        onStateChanged?()
    }

    @objc private func togglePause() {
        paused.toggle()
        syncAnimationEnvironment()
        scheduleTimer()
        onStateChanged?()
    }

    @objc private func pickAnimationMode(_ sender: NSMenuItem) {
        settings.animationMode = AnimationMode(rawValue: sender.tag) ?? .auto
        widget.reloadAnimationForCurrentImage()
        onStateChanged?()
    }

    @objc private func pickAnimationFPS(_ sender: NSMenuItem) {
        settings.animationMaxFPS = sender.tag
        widget.reloadAnimationForCurrentImage()
        onStateChanged?()
    }

    @objc private func pickAnimationQuality(_ sender: NSMenuItem) {
        settings.animationQuality = AnimationQuality(rawValue: sender.tag) ?? .balanced
        widget.reloadAnimationForCurrentImage()
        onStateChanged?()
    }

    @objc private func pickAnimationLoopLimit(_ sender: NSMenuItem) {
        settings.animationLoopLimit = sender.tag
        widget.reloadAnimationForCurrentImage()
        onStateChanged?()
    }

    @objc private func pickAnimationSpeed(_ sender: NSMenuItem) {
        settings.animationSpeed = Double(sender.tag) / 100.0
        widget.reloadAnimationForCurrentImage()
        onStateChanged?()
    }

    @objc private func toggleAnimationPauseLowPower() {
        settings.animationPauseOnLowPower.toggle()
        widget.syncAnimationPlayback()
        onStateChanged?()
    }

    @objc private func toggleAnimationPauseBattery() {
        settings.animationPauseOnBattery.toggle()
        widget.syncAnimationPlayback()
        onStateChanged?()
    }
}
