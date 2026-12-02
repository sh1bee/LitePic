import AppKit
import ImageIO

/// Thuật toán lập lịch khung hình thuần toán cho ảnh động.
///
/// Tách riêng khỏi `AnimatedPlayer` để kiểm thử được độc lập bằng phép tính:
/// chuẩn hoá delay hỏng (0ms/10ms), áp dụng tốc độ phát, và gộp/bỏ qua frame thừa
/// khi file gốc vượt quá trần FPS — giảm trực tiếp số lần đánh thức CPU và giải mã.
enum AnimationPlan {
    struct Step: Equatable {
        let frameIndex: Int
        let duration: TimeInterval
    }

    /// Chuẩn hoá thời lượng 1 frame theo quy ước trình duyệt/ImageIO:
    /// nhiều file GIF ghi delay 0s hoặc 0.01s; nếu giữ nguyên sẽ ép CPU chạy 100–1000fps.
    static func clampDelay(_ raw: TimeInterval) -> TimeInterval {
        if !raw.isFinite || raw <= 0.011 { return 0.10 }
        return min(raw, 10.0)
    }

    /// Tạo danh sách bước phát đã giới hạn FPS và áp dụng tốc độ.
    ///
    /// Ví dụ: WebP 60fps (60 frame × 16.7ms) với `maxFPS = 15` (66.7ms/bước) được
    /// gộp thành 15 bước (frame 0, 4, 8…), giữ nguyên tổng thời lượng 1.0s nhưng
    /// giảm 75% số lần đánh thức CPU và 75% lượt giải mã pixel.
    static func build(rawDelays: [TimeInterval], maxFPS: Int, speed: Double) -> [Step] {
        guard !rawDelays.isEmpty else { return [] }
        if rawDelays.count == 1 {
            return [Step(frameIndex: 0, duration: clampDelay(rawDelays[0]))]
        }

        let safeFPS = max(1, min(60, maxFPS))
        let safeSpeed = max(0.25, min(4.0, speed))
        let minStep = 1.0 / Double(safeFPS)

        var out: [Step] = []
        out.reserveCapacity(rawDelays.count)

        var i = 0
        while i < rawDelays.count {
            let frameIdx = i
            var acc = clampDelay(rawDelays[i]) / safeSpeed
            i += 1
            while i < rawDelays.count && acc < minStep {
                acc += clampDelay(rawDelays[i]) / safeSpeed
                i += 1
            }
            out.append(Step(frameIndex: frameIdx, duration: max(minStep, acc)))
        }

        // Bảo vệ ảnh ngắn (vd 2 frame rất nhanh): không bao giờ bị gộp thành 1 frame đứng im.
        if out.count == 1 && rawDelays.count >= 2 {
            let mid = rawDelays.count / 2
            let half = max(minStep, out[0].duration / 2)
            return [
                Step(frameIndex: 0, duration: half),
                Step(frameIndex: mid, duration: half),
            ]
        }

        return out
    }
}

/// Bộ phát ảnh động siêu tiết kiệm năng lượng (GIF, Animated WebP, APNG, HEICS).
///
/// Nguyên tắc thiết kế:
///   1. Streaming 2-frame: chỉ giữ tối đa 1 frame kế tiếp đã giải mã sẵn trên RAM
///      cộng với 1 frame đang hiển thị trên GPU (`CALayer.contents`) — RAM nằm phẳng
///      ~3–6 MB bất kể file dài 10 hay 500 frame.
///   2. Giải mã hoàn toàn trên serial queue QoS `.utility` (nhân E-core Apple Silicon),
///      tắt `kCGImageSourceShouldCache` để ImageIO không tích trữ cả bộ ảnh trong RAM.
///   3. Dùng `DispatchSourceTimer` one-shot với `leeway` 15% thay cho `CVDisplayLink`,
///      cho phép kernel macOS gom wake-up chung với các tác vụ hệ thống.
///   4. Khi tạm dừng (`setPlaying(false)`) hoặc hết giới hạn vòng lặp: huỷ hẳn timer
///      và bỏ `nextFrame` → **0% CPU, 0 wake-up/giây**.
final class AnimatedPlayer {
    /// Chỉ các định dạng có thể chứa nhiều frame mới cần mở header ImageIO.
    static let animatableExtensions: Set<String> = [
        "gif", "webp", "png", "apng", "heic", "heif",
    ]

    /// Kiểm tra nhanh qua header (<0.2ms, không giải mã pixel) xem file có nhiều frame không.
    static func isAnimated(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard animatableExtensions.contains(ext) else { return false }
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts) else { return false }
        return CGImageSourceGetCount(src) > 1
    }

    /// Đọc danh sách thời lượng từng frame từ header của `CGImageSource`.
    static func frameDelays(of src: CGImageSource) -> [TimeInterval] {
        let count = CGImageSourceGetCount(src)
        guard count > 0 else { return [] }
        var delays: [TimeInterval] = []
        delays.reserveCapacity(count)
        for i in 0..<count {
            delays.append(frameDelay(of: src, at: i))
        }
        return delays
    }

    private static func frameDelay(of src: CGImageSource, at index: Int) -> TimeInterval {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any] else {
            return 0.10
        }
        let lookup: [(CFString, CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
        ]
        for (dictKey, unclampedKey, clampedKey) in lookup {
            if let dict = props[dictKey] as? [CFString: Any] {
                if let u = (dict[unclampedKey] as? NSNumber)?.doubleValue, u > 0 {
                    return AnimationPlan.clampDelay(u)
                }
                if let c = (dict[clampedKey] as? NSNumber)?.doubleValue, c > 0 {
                    return AnimationPlan.clampDelay(c)
                }
            }
        }
        return 0.10
    }

    // MARK: - Trạng thái

    /// Hàng đợi giải mã nối tiếp trên nhân E-core.
    private let decodeQueue = DispatchQueue(label: "local.litepic.anim", qos: .utility)

    /// Chỉ chạm trên `decodeQueue` để không cần lock.
    private var source: CGImageSource?
    private var sourceGeneration: UInt64 = 0
    private var decodeMaxPixel: CGFloat = 640

    /// Chỉ đọc/ghi trên Main Thread.
    private var generation: UInt64 = 0
    private var playGeneration: UInt64 = 0
    private var steps: [AnimationPlan.Step] = []
    private var stepCursor: Int = 0
    private var loopLimit: Int = 0
    private var timer: DispatchSourceTimer?
    private var prefetchedStep: Int?
    private var prefetchedImage: CGImage?
    private var isPrefetching = false
    private var prefetchingStep: Int?
    private var displayPrefetchOnArrival = false

    private(set) var currentURL: URL?
    private(set) var hasAnimation = false
    private(set) var isPlaying = false
    private(set) var completedLoops = 0
    private(set) var finishedLoops = false

    var stepCount: Int { steps.count }

    /// Gọi trên Main Thread mỗi khi tới hạn hiển thị một `CGImage` mới.
    var onFrame: ((CGImage) -> Void)?
    /// Gọi trên Main Thread sau khi đọc xong header file (`true` = ảnh động hợp lệ).
    var onReady: ((Bool) -> Void)?
    /// Gọi trên Main Thread khi đã chạy đủ `loopLimit` vòng và tự ngủ đông.
    var onLoopFinished: (() -> Void)?

    // MARK: - API (gọi trên Main Thread)

    /// Nạp header của ảnh động ngoài luồng chính; giữ nguyên khung tĩnh nếu chỉ có 1 frame.
    func load(url: URL,
              maxPixel: CGFloat,
              maxFPS: Int,
              speed: Double,
              loopLimit: Int) {
        unload()
        let ext = url.pathExtension.lowercased()
        guard Self.animatableExtensions.contains(ext) else {
            onReady?(false)
            return
        }

        generation &+= 1
        let gen = generation
        currentURL = url
        self.loopLimit = max(0, loopLimit)
        let targetPixel = max(64, maxPixel)

        decodeQueue.async { [weak self] in
            autoreleasepool {
                let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts),
                      CGImageSourceGetCount(src) > 1 else {
                    DispatchQueue.main.async {
                        guard let self, self.generation == gen else { return }
                        self.hasAnimation = false
                        self.onReady?(false)
                    }
                    return
                }

                let rawDelays = Self.frameDelays(of: src)
                let plan = AnimationPlan.build(rawDelays: rawDelays, maxFPS: maxFPS, speed: speed)
                guard plan.count > 1 else {
                    DispatchQueue.main.async {
                        guard let self, self.generation == gen else { return }
                        self.hasAnimation = false
                        self.onReady?(false)
                    }
                    return
                }

                // Lưu `source` kèm `sourceGeneration` ngay trên `decodeQueue`.
                self?.source = src
                self?.sourceGeneration = gen
                self?.decodeMaxPixel = targetPixel

                DispatchQueue.main.async {
                    guard let self, self.generation == gen else { return }
                    self.steps = plan
                    self.stepCursor = 0
                    self.completedLoops = 0
                    self.finishedLoops = false
                    self.hasAnimation = true
                    self.onReady?(true)
                }
            }
        }
    }

    /// Bật hoặc dừng phát. Khi dừng: huỷ hẳn timer và giải phóng frame chờ → 0% CPU.
    func setPlaying(_ play: Bool) {
        guard hasAnimation, steps.count > 1 else {
            stopTimerAndPrefetch()
            return
        }
        if play {
            guard !isPlaying, !finishedLoops else { return }
            isPlaying = true
            let nextIdx = (stepCursor + 1) % steps.count
            prefetch(stepIndex: nextIdx)
            scheduleNextTick(after: steps[stepCursor].duration)
        } else {
            stopTimerAndPrefetch()
        }
    }

    /// Đánh thức lại ảnh đã nghỉ sau khi hết `loopLimit` (ví dụ khi người dùng rê chuột vào).
    func resetLoopsAndPlay() {
        guard hasAnimation, steps.count > 1 else { return }
        completedLoops = 0
        finishedLoops = false
        setPlaying(true)
    }

    /// Giải phóng hoàn toàn tài nguyên ảnh động (timer, buffer, CGImageSource).
    func unload() {
        generation &+= 1
        let gen = generation
        stopTimerAndPrefetch()
        currentURL = nil
        steps = []
        stepCursor = 0
        completedLoops = 0
        finishedLoops = false
        hasAnimation = false

        decodeQueue.async { [weak self] in
            guard let self else { return }
            if self.sourceGeneration < gen {
                self.source = nil
                self.sourceGeneration = gen
            }
        }
    }

    deinit {
        timer?.cancel()
        timer = nil
    }

    // MARK: - Vòng phát 2-frame

    private func stopTimerAndPrefetch() {
        isPlaying = false
        playGeneration &+= 1
        timer?.cancel()
        timer = nil
        prefetchedStep = nil
        prefetchedImage = nil
        isPrefetching = false
        prefetchingStep = nil
        displayPrefetchOnArrival = false
    }

    private func scheduleNextTick(after duration: TimeInterval) {
        timer?.cancel()
        timer = nil
        guard isPlaying, !steps.isEmpty else { return }

        let gen = generation
        let t = DispatchSource.makeTimerSource(queue: .main)
        let delayMs = max(16, Int((duration * 1000).rounded()))
        // Leeway 15% giúp macOS gom nhịp đánh thức CPU với hệ thống.
        let leewayMs = max(4, Int((duration * 150).rounded()))
        t.schedule(deadline: .now() + .milliseconds(delayMs),
                   repeating: .never,
                   leeway: .milliseconds(leewayMs))
        t.setEventHandler { [weak self] in
            guard let self, self.generation == gen, self.isPlaying else { return }
            self.advanceFrame()
        }
        timer = t
        t.resume()
    }

    private func advanceFrame() {
        guard isPlaying, steps.count > 1 else { return }

        let nextIdx = (stepCursor + 1) % steps.count

        // Kiểm tra giới hạn vòng lặp khi quay về frame 0.
        if nextIdx == 0 {
            completedLoops += 1
            if loopLimit > 0 && completedLoops >= loopLimit {
                // Trả về frame 0 sạch sẽ nếu đã có sẵn, sau đó ngủ đông hoàn toàn (0 wake-up).
                if prefetchedStep == 0, let cg = prefetchedImage {
                    onFrame?(cg)
                }
                stepCursor = 0
                finishedLoops = true
                stopTimerAndPrefetch()
                onLoopFinished?()
                return
            }
        }

        if prefetchedStep == nextIdx, let cg = prefetchedImage {
            // Đã giải mã sẵn trên E-core: đẩy thẳng lên CALayer.contents (không chặn UI).
            prefetchedStep = nil
            prefetchedImage = nil
            stepCursor = nextIdx
            onFrame?(cg)

            let followingIdx = (stepCursor + 1) % steps.count
            prefetch(stepIndex: followingIdx)
            scheduleNextTick(after: steps[stepCursor].duration)
        } else {
            // Nếu E-core đang bận giải mã chưa xong: không tạo backlog, đợi giải mã xong rồi tiếp.
            prefetch(stepIndex: nextIdx, displayImmediatelyWhenReady: true)
        }
    }

    private func prefetch(stepIndex: Int, displayImmediatelyWhenReady: Bool = false) {
        guard isPlaying, steps.indices.contains(stepIndex) else { return }
        if prefetchedStep == stepIndex && prefetchedImage != nil { return }
        if isPrefetching {
            if prefetchingStep == stepIndex {
                if displayImmediatelyWhenReady { displayPrefetchOnArrival = true }
                return
            }
            if !displayImmediatelyWhenReady { return }
        }

        isPrefetching = true
        prefetchingStep = stepIndex
        displayPrefetchOnArrival = displayImmediatelyWhenReady
        let gen = generation
        let playGen = playGeneration
        let frameIndex = steps[stepIndex].frameIndex

        decodeQueue.async { [weak self] in
            autoreleasepool {
                guard let self, self.sourceGeneration == gen, let src = self.source else { return }
                let maxPx = self.decodeMaxPixel
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform:  true,
                    kCGImageSourceThumbnailMaxPixelSize:         maxPx,
                    kCGImageSourceShouldCacheImmediately:        false,
                    kCGImageSourceShouldCache:                   false,
                ]
                let cg = CGImageSourceCreateThumbnailAtIndex(src, frameIndex, opts as CFDictionary)
                DispatchQueue.main.async {
                    guard self.generation == gen, self.playGeneration == playGen else { return }
                    let showNow = self.displayPrefetchOnArrival && self.prefetchingStep == stepIndex
                    if self.prefetchingStep == stepIndex {
                        self.isPrefetching = false
                        self.prefetchingStep = nil
                        self.displayPrefetchOnArrival = false
                    }
                    guard self.isPlaying else { return }
                    if let cg {
                        if showNow || displayImmediatelyWhenReady {
                            self.stepCursor = stepIndex
                            self.onFrame?(cg)
                            let followingIdx = (stepIndex + 1) % self.steps.count
                            self.prefetch(stepIndex: followingIdx)
                            self.scheduleNextTick(after: self.steps[stepIndex].duration)
                        } else {
                            self.prefetchedStep = stepIndex
                            self.prefetchedImage = cg
                        }
                    } else if showNow || displayImmediatelyWhenReady {
                        // Frame lỗi: bỏ qua êm ái, tiếp tục ở nhịp kế tiếp.
                        self.stepCursor = stepIndex
                        self.scheduleNextTick(after: self.steps[stepIndex].duration)
                    }
                }
            }
        }
    }
}
