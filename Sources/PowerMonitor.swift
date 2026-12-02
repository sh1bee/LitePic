import Foundation
import IOKit.ps

/// Theo dõi trạng thái năng lượng của máy (Low Power Mode & Pin/Sạc) bằng cơ chế
/// sự kiện thuần tuý — không dùng timer, 0% CPU lúc nghỉ.
final class PowerMonitor {
    private var powerObserver: NSObjectProtocol?
    private var runLoopSource: CFRunLoopSource?

    /// Gọi trên Main Thread mỗi khi trạng thái Low Power Mode hoặc nguồn điện thay đổi.
    var onChange: (() -> Void)?

    /// Máy đang bật chế độ Nguồn điện thấp (Low Power Mode) hay không.
    static func currentIsLowPowerMode() -> Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// Máy đang chạy bằng pin (không cắm sạc) hay không.
    /// Máy Mac để bàn không có pin (iMac, Mac mini, Mac Studio) luôn trả `false`.
    static func currentIsOnBattery() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef],
              !sources.isEmpty else {
            return false
        }
        for ps in sources {
            guard let desc = IOPSGetPowerSourceDescription(snapshot, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let state = desc[kIOPSPowerSourceStateKey] as? String,
               state == kIOPSBatteryPowerValue {
                return true
            }
        }
        return false
    }

    func start() {
        stop()

        powerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.onChange?()
        }

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.onChange?()
        }, ctx)?.takeRetainedValue() {
            runLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        }
    }

    func stop() {
        if let o = powerObserver {
            NotificationCenter.default.removeObserver(o)
            powerObserver = nil
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            CFRunLoopSourceInvalidate(src)
            runLoopSource = nil
        }
    }

    deinit {
        stop()
    }
}
