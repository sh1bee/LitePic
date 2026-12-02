import AppKit

/// Bộ điều phối trung tâm của LitePic:
/// - Quản lý danh sách khung ảnh độc lập (`[WidgetInstance]`) trong chế độ Đa khung ảnh.
/// - Điều phối sự kiện hệ thống dùng chung (nguồn điện `PowerMonitor`, ngủ/thức màn hình, đổi màn hình).
/// - Quản lý chế độ Ẩn/Hiện nhanh toàn bộ và bộ theo dõi con trỏ 0%-CPU-khi-tắt cho Ghost Mode.
final class AppController: NSObject, NSApplicationDelegate {
    private var instances: [WidgetInstance] = []
    private var status: NSStatusItem?
    private var allHidden = false

    /// Theo dõi Low Power Mode & Pin/Sạc dùng chung cho mọi khung ảnh.
    private let powerMonitor = PowerMonitor()

    /// Token của các observer hệ thống — giữ lại để gỡ sạch trong `deinit`.
    private var observerTokens: [NSObjectProtocol] = []

    /// Chỉ gắn khi có ít nhất 1 khung đang hiển thị bật `clickThrough && ghostOnHover`.
    /// Khi không cần: gỡ bỏ hoàn toàn → 0% CPU, 0 sự kiện chuột được xử lý.
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?

    // MARK: - Vòng đời

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStatusItem()
        watchScreenState()

        powerMonitor.onChange = { [weak self] in
            guard let self else { return }
            let lowPower = PowerMonitor.currentIsLowPowerMode()
            let onBattery = PowerMonitor.currentIsOnBattery()
            for inst in self.instances {
                inst.setPowerState(lowPower: lowPower, onBattery: onBattery)
            }
            self.rebuildMenus()
        }
        powerMonitor.start()

        let ids = WidgetRegistry.loadIDs()
        WidgetRegistry.saveIDs(ids)

        let lowPower = PowerMonitor.currentIsLowPowerMode()
        let onBattery = PowerMonitor.currentIsOnBattery()

        for id in ids {
            let inst = makeInstance(id: id)
            instances.append(inst)
            inst.start(lowPower: lowPower, onBattery: onBattery, globallyHidden: allHidden)
        }

        rebuildMenus()
        syncGhostMonitor()
    }

    func applicationWillTerminate(_ notification: Notification) {
        teardownGhostMonitor()
        powerMonitor.stop()
        for inst in instances {
            inst.shutdown()
        }
        instances.removeAll()
    }

    deinit {
        teardownGhostMonitor()
        for t in observerTokens {
            NotificationCenter.default.removeObserver(t)
            NSWorkspace.shared.notificationCenter.removeObserver(t)
        }
    }

    // MARK: - Quản lý đa khung ảnh

    private func makeInstance(id: String) -> WidgetInstance {
        let inst = WidgetInstance(id: id)
        inst.onStateChanged = { [weak self] in
            self?.rebuildMenus()
            self?.syncGhostMonitor()
        }
        inst.onPruneCacheNeeded = { [weak self] in
            self?.pruneCache()
        }
        inst.onRequestDelete = { [weak self] target in
            self?.removeWidget(target)
        }
        return inst
    }

    @objc private func addNewWidget() {
        guard let added = WidgetRegistry.addID(to: instances.map(\.id)) else { return }
        WidgetRegistry.saveIDs(added.updated)

        if allHidden {
            allHidden = false
            for inst in instances {
                inst.setGlobalHidden(false)
            }
            updateStatusIconAppearance()
        }

        let inst = makeInstance(id: added.newID)

        // Đặt khung mới vào ô thoáng nhất trên màn hình để không đè lên các khung đang có.
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let existingFrames = instances.map { $0.widget.window.frame }
            let defaultSize = NSSize(width: 360, height: 260)
            let origin = WidgetRegistry.nextOrigin(
                existingFrames: existingFrames,
                widgetSize: defaultSize,
                visibleFrame: screen.visibleFrame
            )
            inst.settings.savedOrigin = origin
            inst.widget.window.setFrameOrigin(origin)
        }

        instances.append(inst)
        inst.start(
            lowPower: PowerMonitor.currentIsLowPowerMode(),
            onBattery: PowerMonitor.currentIsOnBattery(),
            globallyHidden: allHidden
        )

        rebuildMenus()
        syncGhostMonitor()
    }

    private func removeWidget(_ target: WidgetInstance) {
        guard instances.count > 1 else { return }
        target.shutdown()
        target.settings.removeAllData()
        instances.removeAll { $0.id == target.id }
        WidgetRegistry.saveIDs(instances.map(\.id))
        pruneCache()
        rebuildMenus()
        syncGhostMonitor()
    }

    /// Dọn cache đĩa nhưng luôn giữ lại toàn bộ mức pixel đang được các khung sử dụng.
    private func pruneCache() {
        let buckets = Set(instances.map(\.pixelBucket))
        guard !buckets.isEmpty else { return }
        ImageStore.pruneCache(keepBuckets: buckets)
    }

    // MARK: - Ghost Mode (mờ khi rê chuột qua khung đang khoá xuyên chuột)

    private func syncGhostMonitor() {
        let needed = instances.contains { $0.needsGhostMonitor }
        if needed {
            if globalMouseMonitor == nil {
                globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                    self?.handleMouseMoved()
                }
            }
            if localMouseMonitor == nil {
                localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                    self?.handleMouseMoved()
                    return event
                }
            }
            handleMouseMoved()
        } else {
            teardownGhostMonitor()
            for inst in instances {
                inst.widget.setGhosted(false, animated: true)
            }
        }
    }

    private func teardownGhostMonitor() {
        if let m = globalMouseMonitor {
            NSEvent.removeMonitor(m)
            globalMouseMonitor = nil
        }
        if let m = localMouseMonitor {
            NSEvent.removeMonitor(m)
            localMouseMonitor = nil
        }
    }

    private func handleMouseMoved() {
        let loc = NSEvent.mouseLocation
        for inst in instances {
            inst.updateGhostForMouseLocation(loc)
        }
    }

    // MARK: - Thanh menu & Hệ thống

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "photo", accessibilityDescription: "LitePic")
        item.button?.imagePosition = .imageOnly
        status = item
        updateStatusIconAppearance()
    }

    private func updateStatusIconAppearance() {
        status?.button?.alphaValue = allHidden ? 0.45 : 1.0
    }

    private func watchScreenState() {
        // Cắm/rút màn hình, đổi độ phân giải: kéo mọi khung rơi ngoài màn hình về vùng thấy được.
        observerTokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            var recovered = false
            for inst in self.instances {
                if inst.widget.recoverIfOffscreen() { recovered = true }
            }
            if recovered { self.rebuildMenus() }
        })

        let nc = NSWorkspace.shared.notificationCenter
        observerTokens.append(nc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            for inst in self.instances {
                inst.setScreenAsleep(true)
            }
            self.syncGhostMonitor()
        })
        observerTokens.append(nc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            for inst in self.instances {
                inst.handleScreenWake()
            }
            self.syncGhostMonitor()
        })
    }

    private func rebuildMenus() {
        let multi = instances.count > 1
        for (idx, inst) in instances.enumerated() {
            inst.updateContextMenu(
                title: multi ? inst.displayTitle(index: idx) : nil,
                showIndividualHide: multi,
                canDelete: multi
            )
        }
        status?.menu = buildStatusMenu()
        updateStatusIconAppearance()
    }

    private func buildStatusMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false

        let multi = instances.count > 1
        if multi {
            add(m, allHidden ? "Hiện tất cả khung ảnh (\(instances.count))" : "Ẩn tất cả khung ảnh (\(instances.count))",
                #selector(toggleHideAll), state: allHidden ? .on : .off)
            let allLocked = instances.allSatisfy { $0.settings.clickThrough }
            add(m, allLocked ? "Mở khoá xuyên chuột tất cả" : "Khoá xuyên chuột tất cả",
                #selector(toggleLockAll), state: allLocked ? .on : .off)
            if instances.count < WidgetRegistry.maxWidgets {
                add(m, "+ Thêm khung ảnh mới", #selector(addNewWidget))
            }
            m.addItem(.separator())

            for (idx, inst) in instances.enumerated() {
                let sub = NSMenu()
                sub.autoenablesItems = false
                inst.populateMenu(sub, headerTitle: nil, showIndividualHide: true, canDelete: true)
                let mi = NSMenuItem(title: inst.displayTitle(index: idx), action: nil, keyEquivalent: "")
                mi.submenu = sub
                m.addItem(mi)
            }
        } else if let only = instances.first {
            add(m, allHidden ? "Hiện khung ảnh" : "Ẩn khung ảnh",
                #selector(toggleHideAll), state: allHidden ? .on : .off)
            add(m, "+ Thêm khung ảnh mới", #selector(addNewWidget))
            m.addItem(.separator())
            only.populateMenu(m, headerTitle: nil, showIndividualHide: false, canDelete: false)
        }

        m.addItem(.separator())
        add(m, "Xoá cache ảnh", #selector(clearImageCache))
        m.addItem(.separator())
        add(m, "Tự chạy khi đăng nhập", #selector(toggleLaunchAtLogin),
            state: LaunchAtLogin.isEnabled ? .on : .off)
        if LaunchAtLogin.isEnabled {
            let note = NSMenuItem(title: "Có hiệu lực từ lần đăng nhập kế tiếp",
                                  action: nil, keyEquivalent: "")
            note.isEnabled = false
            m.addItem(note)
        }
        add(m, "Thoát LitePic", #selector(quitApp))

        return m
    }

    private func add(_ menu: NSMenu,
                     _ title: String,
                     _ action: Selector,
                     state: NSControl.StateValue = .off) {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
        mi.target = self
        mi.state = state
        menu.addItem(mi)
    }

    // MARK: - Hành động toàn cục

    @objc private func toggleHideAll() {
        allHidden.toggle()
        for inst in instances {
            inst.setGlobalHidden(allHidden)
        }
        rebuildMenus()
        syncGhostMonitor()
    }

    @objc private func toggleLockAll() {
        let shouldLock = !instances.allSatisfy { $0.settings.clickThrough }
        for inst in instances {
            inst.setClickThrough(shouldLock)
        }
        rebuildMenus()
        syncGhostMonitor()
    }

    @objc private func clearImageCache() {
        ImageStore.clearCache()
    }

    @objc private func toggleLaunchAtLogin() {
        let want = !LaunchAtLogin.isEnabled
        if let err = LaunchAtLogin.set(want) {
            let a = NSAlert()
            a.messageText = "Không đổi được tự chạy"
            a.informativeText = err
            a.alertStyle = .warning
            a.runModal()
        }
        rebuildMenus()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}