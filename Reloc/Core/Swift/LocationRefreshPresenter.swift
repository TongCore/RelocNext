import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// Floating live guidance while switching system Location Services off and on.
@MainActor
final class LocationRefreshPresenter: NSObject, ObservableObject {
    static let shared = LocationRefreshPresenter()

    @Published private(set) var isSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false

    /// Called when the PiP guide closes, fails to start, or tears down so view-model refresh flags never stick.
    var onGuideClosed: (() -> Void)?

    private var hostView: SampleBufferHostView?
    private var pipController: AVPictureInPictureController?
    private var possibleObserver: NSKeyValueObservation?
    private var dismissTimer: DispatchSourceTimer?
    private var heartbeatTimer: DispatchSourceTimer?
    private var countdownDeadline: Date?
    private var countdownCompletion: (() -> Void)?
    private var countdownGeneration = 0
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var silentPlayer: AVAudioPlayer?
    private var guideStartedAt: TimeInterval = 0
    private var foregroundObserver: NSObjectProtocol?

    private struct RenderCacheKey: Equatable {
        let outcome: Outcome
        let stepIndex: Int
        let headline: String
        let subtitle: String
        let countdownSeconds: Int?
        let languageCode: String
    }

    private static let sharedColorSpace = CGColorSpaceCreateDeviceRGB()

    private var stepIndex: Int = 1
    private var headline: String = L10n.tr("pip.preparing.headline")
    private var subtitle: String = L10n.tr("pip.preparing.subtitle")
    private var countdownSeconds: Int?
    private var outcome: Outcome = .inProgress
    private var frameCounter: Int64 = 0
    private var wantsAutoStart = false
    private var pixelBufferPool: CVPixelBufferPool?
    private var cachedRenderKey: RenderCacheKey?
    private var cachedPixelBuffer: CVPixelBuffer?
    private var cachedFormatDescription: CMVideoFormatDescription?

    enum Outcome: Equatable {
        case inProgress
        case succeeded
        case failed
    }

    private override init() {
        super.init()
        // Catch up immediately on return to foreground: recompute countdown
        // from its wall-clock deadline instead of trusting tick counts.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func startLocationRefreshGuide(countdownSeconds: Int = 7, isDistant: Bool = false, wifiGuidance: String? = nil) {
        dismissTimer?.cancel()
        dismissTimer = nil
        cancelCountdown()
        stopHeartbeat()
        guideStartedAt = CACurrentMediaTime()
        beginGuideBackgroundTask()

        let clampedSecs = max(5, min(30, countdownSeconds))
        self.stepIndex = 1
        self.headline = L10n.tr("pip.step1.headline")
        let baseSubtitle = isDistant
            ? L10n.format("pip.step1.distant_subtitle_seconds", clampedSecs)
            : L10n.format("pip.step1.subtitle_seconds", clampedSecs)
        if let wifiGuidance, !wifiGuidance.isEmpty {
            self.subtitle = baseSubtitle + "\n" + wifiGuidance
        } else {
            self.subtitle = baseSubtitle
        }
        self.countdownSeconds = nil
        self.outcome = .inProgress
        self.wantsAutoStart = true

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            isSupported = false
            wantsAutoStart = false
            onGuideClosed?()
            return
        }
        isSupported = true

        guard ensureControllerAttached() else {
            wantsAutoStart = false
            onGuideClosed?()
            return
        }
        configureAudioSession()
        startSilentAudio()
        enqueueCurrentFrame()
        startHeartbeat()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.tryStartPiPIfDesired()
        }
    }

    private func startHeartbeat() {
        stopHeartbeat()
        // DispatchSourceTimer on the main queue, not a RunLoop Timer: it keeps
        // firing while the user is in Settings (PiP + silent audio + background
        // task keep the process alive) and is immune to run-loop mode stalls.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    /// One heartbeat: advance the countdown from its wall-clock deadline
    /// (so a delayed/suspended tick self-corrects instead of freezing the
    /// displayed seconds) and push a fresh PiP frame.
    private func tick() {
        guard outcome == .inProgress, hostView != nil else { return }
        if let deadline = countdownDeadline {
            let remaining = Int(ceil(deadline.timeIntervalSinceNow))
            if remaining <= 0 {
                countdownDeadline = nil
                countdownSeconds = 0
                enqueueCurrentFrame()
                let completion = countdownCompletion
                countdownCompletion = nil
                completion?()
                return
            }
            if countdownSeconds != remaining {
                countdownSeconds = remaining
            }
        }
        enqueueCurrentFrame()
    }

    /// Presenter-owned countdown: deadline-based, ticked by the dispatch
    /// heartbeat. Callers must not drive seconds with Task.sleep — a
    /// MainActor sleep freezes while the app is backgrounded in Settings.
    func beginCountdown(seconds: Int, step: Int = 2, headline: String, subtitle: String,
                        onFinished: @escaping () -> Void) {
        countdownGeneration += 1
        let generation = countdownGeneration
        stepIndex = step
        self.headline = headline
        self.subtitle = subtitle
        outcome = .inProgress
        countdownSeconds = max(0, seconds)
        countdownDeadline = Date().addingTimeInterval(TimeInterval(max(0, seconds)))
        countdownCompletion = { [weak self] in
            guard let self, self.countdownGeneration == generation else { return }
            onFinished()
        }
        beginGuideBackgroundTask()
        if heartbeatTimer == nil { startHeartbeat() }
        enqueueCurrentFrame()
    }

    func cancelCountdown() {
        countdownGeneration += 1
        countdownDeadline = nil
        countdownCompletion = nil
    }

    private func beginGuideBackgroundTask() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "RelocNext.PiPRefreshGuide") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.backgroundTaskID != .invalid else { return }
                UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
                self.backgroundTaskID = .invalid
            }
        }
    }

    private func endGuideBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    /// Silent loop under the .playback session: without actual audio the
    /// process is suspended in Settings once Location Services go off,
    /// freezing every timer. mixWithOthers keeps user audio untouched.
    private func startSilentAudio() {
        guard silentPlayer == nil, let data = Self.silentWAVData() else { return }
        let player = try? AVAudioPlayer(data: data)
        player?.numberOfLoops = -1
        player?.volume = 0.001
        player?.prepareToPlay()
        player?.play()
        silentPlayer = player
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        silentPlayer = nil
    }

    private static func silentWAVData() -> Data? {
        // 1s of 8kHz mono 16-bit silence, built in memory (no bundled asset).
        let sampleRate = 8000
        var data = Data()
        func appendLE32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func appendLE16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        let byteCount = UInt32(sampleRate * 2)
        data.append(Data("RIFF".utf8)); appendLE32(36 + byteCount)
        data.append(Data("WAVEfmt ".utf8)); appendLE32(16); appendLE16(1); appendLE16(1)
        appendLE32(UInt32(sampleRate)); appendLE32(UInt32(sampleRate * 2)); appendLE16(2); appendLE16(16)
        data.append(Data("data".utf8)); appendLE32(byteCount)
        data.append(Data(count: Int(byteCount)))
        return data
    }

    func updateLocationRefresh(step: Int, headline: String, subtitle: String, countdown: Int? = nil) {
        if let countdown {
            // Legacy callers driving seconds themselves: still arm the
            // deadline so the heartbeat self-ticks if their task freezes.
            if countdownCompletion == nil {
                countdownDeadline = Date().addingTimeInterval(TimeInterval(max(0, countdown)))
            }
        } else {
            cancelCountdown()
        }
        if self.outcome == .inProgress,
           self.stepIndex == step,
           self.headline == headline,
           self.subtitle == subtitle,
           self.countdownSeconds == countdown {
            return
        }
        self.stepIndex = step
        self.headline = headline
        self.subtitle = subtitle
        self.countdownSeconds = countdown
        self.outcome = .inProgress
        enqueueCurrentFrame()
    }

    func finishLocationRefresh(succeeded: Bool, message: String, headline: String? = nil) {
        stopHeartbeat()
        cancelCountdown()
        self.outcome = succeeded ? .succeeded : .failed
        self.stepIndex = succeeded ? 3 : self.stepIndex
        self.headline = headline ?? (succeeded ? L10n.tr("pip.finish.succeeded.headline") : L10n.tr("pip.finish.cancelled.headline"))
        self.subtitle = message
        self.countdownSeconds = nil
        self.wantsAutoStart = false
        enqueueCurrentFrame()

        dismissTimer?.cancel()
        let dTimer = DispatchSource.makeTimerSource(queue: .main)
        dTimer.schedule(deadline: .now() + (succeeded ? 3.5 : 2.5), leeway: .milliseconds(100))
        dTimer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.teardown() }
        }
        dTimer.resume()
        dismissTimer = dTimer
    }

    func togglePiP() {
        guard let pip = pipController else {
            guard ensureControllerAttached() else { return }
            configureAudioSession()
            enqueueCurrentFrame()
            wantsAutoStart = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.tryStartPiPIfDesired()
            }
            return
        }
        if pip.isPictureInPictureActive {
            wantsAutoStart = false
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            configureAudioSession()
            pip.startPictureInPicture()
        } else {
            configureAudioSession()
            wantsAutoStart = true
            enqueueCurrentFrame()
        }
    }

    func teardown() {
        cleanupControllerResources(stopActivePiP: true)
    }

    private func cleanupControllerResources(stopActivePiP: Bool) {
        dismissTimer?.cancel()
        dismissTimer = nil
        cancelCountdown()
        stopHeartbeat()
        stopSilentAudio()
        endGuideBackgroundTask()
        wantsAutoStart = false

        if let pip = pipController {
            pip.delegate = nil
            if stopActivePiP && pip.isPictureInPictureActive {
                pip.stopPictureInPicture()
            }
        }
        possibleObserver?.invalidate()
        possibleObserver = nil
        pipController = nil
        hostView?.removeFromSuperview()
        hostView = nil
        pixelBufferPool = nil
        cachedRenderKey = nil
        cachedPixelBuffer = nil
        cachedFormatDescription = nil
        isActive = false
        isPossible = false
        deactivateAudioSession()
    }

    // MARK: - Setup & Frame Rendering

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @discardableResult
    private func ensureControllerAttached() -> Bool {
        guard let window = Self.activeKeyWindow() else { return false }

        if hostView == nil {
            let view = SampleBufferHostView(frame: CGRect(x: 16, y: 120, width: 320, height: 112))
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.alpha = 0.02 // Must stay non-zero & attached in window hierarchy for PiP eligibility
            window.addSubview(view)
            hostView = view
        } else if hostView?.superview == nil {
            window.addSubview(hostView!)
        }

        guard let displayLayer = hostView?.displayLayer else { return false }
        displayLayer.videoGravity = .resizeAspect

        if pipController == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            controller.requiresLinearPlayback = true
            possibleObserver = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
                let possible = ctrl.isPictureInPicturePossible
                Task { @MainActor in
                    guard let self, self.pipController === ctrl else { return }
                    self.isPossible = possible
                    if possible {
                        self.tryStartPiPIfDesired()
                    }
                }
            }
            pipController = controller
        }
        return true
    }

    private func tryStartPiPIfDesired() {
        guard wantsAutoStart, let pip = pipController else { return }
        if !pip.isPictureInPictureActive && pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        }
    }

    private func enqueueCurrentFrame() {
        guard let displayLayer = hostView?.displayLayer else { return }
        if #available(iOS 17.0, *) {
            let renderer = displayLayer.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
            }
            guard let buffer = renderSampleBuffer() else { return }
            renderer.enqueue(buffer)
        } else {
            if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
                displayLayer.flush()
            }
            guard let buffer = renderSampleBuffer() else { return }
            displayLayer.enqueue(buffer)
        }
    }

    private func ensurePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pixelBufferPool {
            return pixelBufferPool
        }
        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3,
        ]
        let bufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess else { return nil }
        pixelBufferPool = pool
        return pool
    }

    private func renderSampleBuffer() -> CMSampleBuffer? {
        let width = 640
        let height = 224

        let renderKey = RenderCacheKey(
            outcome: outcome,
            stepIndex: stepIndex,
            headline: headline,
            subtitle: subtitle,
            countdownSeconds: countdownSeconds,
            languageCode: L10n.resolvedLanguageCode
        )

        let pb: CVPixelBuffer
        let format: CMVideoFormatDescription

        if renderKey == cachedRenderKey,
           let existingPB = cachedPixelBuffer,
           let existingFormat = cachedFormatDescription {
            pb = existingPB
            format = existingFormat
        } else {
            var pixelBuffer: CVPixelBuffer?
            let status: CVReturn
            if let pool = ensurePixelBufferPool(width: width, height: height) {
                status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            } else {
                let attrs: [CFString: Any] = [
                    kCVPixelBufferCGImageCompatibilityKey: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                    kCVPixelBufferIOSurfacePropertiesKey: [:],
                ]
                status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_32BGRA,
                    attrs as CFDictionary,
                    &pixelBuffer
                )
            }
            guard status == kCVReturnSuccess, let newPB = pixelBuffer else { return nil }

            CVPixelBufferLockBaseAddress(newPB, [])
            let drewSuccessfully: Bool = {
                defer { CVPixelBufferUnlockBaseAddress(newPB, []) }
                guard let base = CVPixelBufferGetBaseAddress(newPB) else { return false }
                let bytesPerRow = CVPixelBufferGetBytesPerRow(newPB)
                let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

                guard let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: Self.sharedColorSpace,
                    bitmapInfo: bitmapInfo
                ) else { return false }

                // Flip coordinates so UIKit/NSString drawing is upright
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1.0, y: -1.0)

                UIGraphicsPushContext(ctx)
                drawCard(in: CGRect(x: 0, y: 0, width: width, height: height))
                UIGraphicsPopContext()
                return true
            }()
            guard drewSuccessfully else { return nil }

            var formatDesc: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: newPB,
                formatDescriptionOut: &formatDesc
            ) == noErr, let newFormat = formatDesc else { return nil }

            cachedRenderKey = renderKey
            cachedPixelBuffer = newPB
            cachedFormatDescription = newFormat
            pb = newPB
            format = newFormat
        }

        frameCounter += 1
        // Wall-clock PTS: frameCounter/30 advanced far slower than real time
        // at heartbeat rate, which PiP treats as a stalled/paused stream.
        let elapsed = guideStartedAt > 0 ? CACurrentMediaTime() - guideStartedAt : Double(frameCounter) / 2
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: CMTime(seconds: max(0, elapsed), preferredTimescale: 600),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
        }
        return sb
    }

    private func drawCard(in rect: CGRect) {
        // Dark sleek surface gradient
        let bgColors: [CGColor]
        switch outcome {
        case .inProgress:
            bgColors = [
                UIColor(red: 0.08, green: 0.10, blue: 0.16, alpha: 1).cgColor,
                UIColor(red: 0.05, green: 0.06, blue: 0.11, alpha: 1).cgColor,
            ]
        case .succeeded:
            bgColors = [
                UIColor(red: 0.05, green: 0.22, blue: 0.16, alpha: 1).cgColor,
                UIColor(red: 0.04, green: 0.13, blue: 0.10, alpha: 1).cgColor,
            ]
        case .failed:
            bgColors = [
                UIColor(red: 0.24, green: 0.08, blue: 0.09, alpha: 1).cgColor,
                UIColor(red: 0.14, green: 0.05, blue: 0.06, alpha: 1).cgColor,
            ]
        }

        if let ctx = UIGraphicsGetCurrentContext(),
           let grad = CGGradient(colorsSpace: Self.sharedColorSpace, colors: bgColors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
        }

        // Top accent bar
        let accentColor: UIColor
        switch outcome {
        case .inProgress:
            accentColor = UIColor(red: 0.30, green: 0.56, blue: 1.0, alpha: 1)
        case .succeeded:
            accentColor = UIColor(red: 0.16, green: 0.82, blue: 0.54, alpha: 1)
        case .failed:
            accentColor = UIColor(red: 0.96, green: 0.34, blue: 0.34, alpha: 1)
        }
        accentColor.setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: rect.width, height: 6))

        let isRTL = L10n.isRTL
        let writingDirection: NSWritingDirection = isRTL ? .rightToLeft : .leftToRight

        // Header badge
        let dotRect = CGRect(x: isRTL ? rect.width - 36 : 24, y: 26, width: 12, height: 12)
        UIBezierPath(ovalIn: dotRect).fill()

        let headerPara = NSMutableParagraphStyle()
        headerPara.alignment = isRTL ? .right : .left
        headerPara.baseWritingDirection = writingDirection
        headerPara.lineBreakMode = .byTruncatingTail

        let headerText = L10n.tr("pip.header") as NSString
        headerText.draw(
            in: CGRect(x: isRTL ? 24 : 46, y: 20, width: rect.width - 70, height: 32),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 21, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.88),
                .paragraphStyle: headerPara,
            ]
        )

        // Trailing countdown or step pill
        if outcome == .inProgress {
            let statusBadge = L10n.format("pip.step_badge", stepIndex) as NSString
            let badgePara = NSMutableParagraphStyle()
            badgePara.alignment = isRTL ? .left : .right
            badgePara.baseWritingDirection = writingDirection
            statusBadge.draw(
                in: CGRect(x: 24, y: 22, width: rect.width - 48, height: 30),
                withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold),
                    .foregroundColor: accentColor,
                    .paragraphStyle: badgePara,
                ]
            )
        }

        // Subtle divider
        UIColor.white.withAlphaComponent(0.12).setFill()
        UIRectFill(CGRect(x: 24, y: 58, width: rect.width - 48, height: 1.5))

        if let secs = countdownSeconds {
            let text = (secs > 0 ? L10n.format("pip.countdown.seconds", secs) : L10n.tr("pip.countdown.now")) as NSString
            let bigPara = NSMutableParagraphStyle()
            bigPara.alignment = .center
            bigPara.baseWritingDirection = writingDirection
            let bigAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: secs > 0 ? 68 : 44, weight: .bold),
                .foregroundColor: secs > 0
                    ? UIColor(red: 1.0, green: 0.80, blue: 0.28, alpha: 1)
                    : UIColor(red: 0.16, green: 0.86, blue: 0.56, alpha: 1),
                .paragraphStyle: bigPara,
            ]
            text.draw(
                in: CGRect(x: 24, y: secs > 0 ? 70 : 84, width: rect.width - 48, height: secs > 0 ? 86 : 64),
                withAttributes: bigAttrs
            )

            let hint = subtitle as NSString
            let hintPara = NSMutableParagraphStyle()
            hintPara.alignment = .center
            hintPara.lineBreakMode = .byWordWrapping
            hintPara.baseWritingDirection = writingDirection
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.82),
                .paragraphStyle: hintPara,
            ]
            hint.draw(
                in: CGRect(x: 24, y: 158, width: rect.width - 48, height: 54),
                withAttributes: hintAttrs
            )
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.alignment = isRTL ? .right : .left
            paragraph.baseWritingDirection = writingDirection

            (headline as NSString).draw(
                in: CGRect(x: 24, y: 74, width: rect.width - 48, height: 46),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph,
                ]
            )

            let subPara = NSMutableParagraphStyle()
            subPara.lineSpacing = 4
            subPara.alignment = isRTL ? .right : .left
            subPara.baseWritingDirection = writingDirection
            (subtitle as NSString).draw(
                in: CGRect(x: 24, y: 124, width: rect.width - 48, height: 84),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 22, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.76),
                    .paragraphStyle: subPara,
                ]
            )
        }
    }

    private static func activeKeyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first
    }
}

extension LocationRefreshPresenter: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.isActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.cleanupControllerResources(stopActivePiP: false)
            self.onGuideClosed?()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.cleanupControllerResources(stopActivePiP: false)
            self.onGuideClosed?()
        }
    }
}

extension LocationRefreshPresenter: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.enqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

private final class SampleBufferHostView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}
