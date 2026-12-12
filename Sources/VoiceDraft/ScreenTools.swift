import AppKit
import ApplicationServices
import Carbon
import Combine
import CryptoKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision
import VoiceDraftCore

enum ScreenToolError: LocalizedError {
    case permission, accessibility, noDisplay, noTarget, busy, invalidImage, koreanUnavailable
    var errorDescription: String? {
        switch self {
        case .permission: "시스템 설정 → 개인정보 보호 및 보안 → 화면 및 시스템 오디오 녹음에서 VoiceDraft를 허용해 주세요."
        case .accessibility: "스크롤 캡처를 사용하려면 시스템 설정에서 VoiceDraft의 손쉬운 사용 권한을 허용해 주세요."
        case .noDisplay: "선택한 화면을 찾을 수 없습니다."
        case .noTarget: "스크롤할 앱을 먼저 열어 주세요."
        case .busy: "이미 캡처 또는 문자 인식을 진행하고 있습니다."
        case .invalidImage: "이미지를 읽거나 저장하지 못했습니다."
        case .koreanUnavailable: "이 macOS의 Vision에서 한국어 문자 인식을 지원하지 않습니다."
        }
    }
}

@MainActor final class ScreenTools: ObservableObject {
    @Published var lastImage: URL?
    @Published var ocrText = ""
    private let store: WorkspaceStore
    private var busy = false
    private var scrollCancelled = false
    init(store: WorkspaceStore) { self.store = store }

    func capture(region: Bool) async throws -> ClipboardEntry {
        guard !busy else { throw ScreenToolError.busy }
        busy = true; defer { busy = false }
        try authorize()
        let wasActive = NSApp.isActive, wasHidden = NSApp.isHidden
        let previousTarget = NSWorkspace.shared.frontmostApplication
        if !wasHidden { NSApp.hide(nil) }
        defer { restoreApplication(active: wasActive, hidden: wasHidden, target: previousTarget) }
        try await Task.sleep(for: .milliseconds(180))
        let area: CaptureRegion
        if region { area = try await CaptureSelection().select() } else { area = try currentDisplay() }
        try await Task.sleep(for: .milliseconds(140)) // Overlay must disappear before capture.
        let image = try await screenshot(area, scaleLimit: 2)
        try Task.checkCancellation()
        return try persist(image)
    }

    func recognize(_ url: URL) async throws -> String {
        guard !busy else { throw ScreenToolError.busy }
        busy = true; defer { busy = false }
        // This action consumes only the selected image, never clipboard contents.
        let job = Task.detached(priority: .userInitiated) { () throws -> String in
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0,
                  width <= ImageStitcher.maximumPixels / height,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ScreenToolError.invalidImage }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate; request.usesLanguageCorrection = true
            guard try request.supportedRecognitionLanguages().contains("ko-KR") else { throw ScreenToolError.koreanUnavailable }
            request.recognitionLanguages = ["ko-KR", "en-US"]
            let orientationValue = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
            let orientation = CGImagePropertyOrientation(rawValue: orientationValue) ?? .up
            try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
            try Task.checkCancellation()
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }
        let text = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation(); ocrText = text; return text
    }

    func scrollCapture(frames: Int = 4) async throws -> ClipboardEntry {
        guard !busy else { throw ScreenToolError.busy }
        guard (2...ImageStitcher.maximumFrames).contains(frames) else { throw ImageStitcher.StitchError.invalidFrames }
        busy = true; scrollCancelled = false; defer { busy = false }
        try authorize()
        guard AXIsProcessTrusted() else { throw ScreenToolError.accessibility }
        let wasActive = NSApp.isActive, wasHidden = NSApp.isHidden
        let previousTarget = NSWorkspace.shared.frontmostApplication
        if !wasHidden { NSApp.hide(nil) }
        defer { restoreApplication(active: wasActive, hidden: wasHidden, target: previousTarget) }
        try await Task.sleep(for: .milliseconds(200))
        guard let target = NSWorkspace.shared.frontmostApplication,
              target.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw ScreenToolError.noTarget }
        let area = try await CaptureSelection().select()
        guard target.activate(options: []) else { throw ScreenToolError.noTarget }
        try await Task.sleep(for: .milliseconds(250))
        let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { MainActor.assumeIsolated { self?.scrollCancelled = true } }
        }
        let localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.scrollCancelled = true; return nil }; return event
        }
        defer {
            if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
            if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        }
        var images: [CGImage] = []
        let mainTop = NSScreen.screens.first?.frame.maxY ?? area.displayFrame.maxY
        let point = CGPoint(x: area.rect.midX, y: mainTop - area.rect.midY)
        for index in 0..<frames {
            try checkScrollCancellation()
            guard !target.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
                throw ScreenToolError.noTarget
            }
            if index > 0 {
                guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: -Int32(area.rect.height * 0.55), wheel2: 0, wheel3: 0) else {
                    throw ScreenToolError.accessibility
                }
                event.location = point; event.postToPid(target.processIdentifier)
                try await Task.sleep(for: .milliseconds(450))
            }
            let frame = try await screenshot(area, scaleLimit: 1)
            guard images.reduce(0, { $0 + $1.width * $1.height }) + frame.width * frame.height <= ImageStitcher.maximumPixels else {
                throw ImageStitcher.StitchError.sizeLimit
            }
            if let previous = images.last {
                let comparison = Task.detached(priority: .userInitiated) {
                    try ImageStitcher.overlap(previous: previous, next: frame)
                }
                let overlap = try await withTaskCancellationHandler { try await comparison.value } onCancel: { comparison.cancel() }
                if overlap == frame.height { break }
            }
            images.append(frame)
        }
        try checkScrollCancellation()
        let job = Task.detached(priority: .userInitiated) { try ImageStitcher.stitch(images) }
        let stitched = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try checkScrollCancellation()
        return try persist(stitched)
    }

    private func authorize() throws {
        try Task.checkCancellation()
        guard !IsSecureEventInputEnabled() else { throw ClipboardFailure.protectedContent }
        // Permission request occurs only in an explicit capture action.
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { throw ScreenToolError.permission }
    }
    private func checkScrollCancellation() throws {
        try Task.checkCancellation()
        if scrollCancelled { throw CancellationError() }
        guard !IsSecureEventInputEnabled() else { throw ClipboardFailure.protectedContent }
    }
    private func restoreApplication(active: Bool, hidden: Bool, target: NSRunningApplication?) {
        if hidden { NSApp.hide(nil) } else { NSApp.unhideWithoutActivation() }
        if active { NSApp.activate(ignoringOtherApps: true) }
        else if let target, !target.isTerminated { target.activate(options: []) }
    }
    private func currentDisplay() throws -> CaptureRegion {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            throw ScreenToolError.noDisplay
        }
        return CaptureRegion(displayID: id.uint32Value, rect: screen.frame, displayFrame: screen.frame, scale: screen.backingScaleFactor)
    }
    private func screenshot(_ area: CaptureRegion, scaleLimit: CGFloat) async throws -> CGImage {
        try Task.checkCancellation()
        guard !IsSecureEventInputEnabled() else { throw ClipboardFailure.protectedContent }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == area.displayID }) else { throw ScreenToolError.noDisplay }
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
        let config = SCStreamConfiguration()
        config.sourceRect = area.sourceRect
        let scale = min(area.scale, scaleLimit, 2560 / max(area.rect.width, area.rect.height))
        config.width = max(1, Int(area.rect.width * scale)); config.height = max(1, Int(area.rect.height * scale))
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation(); return image
    }
    private func persist(_ image: CGImage) throws -> ClipboardEntry {
        guard let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ScreenToolError.invalidImage
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ScreenToolError.invalidImage }
        let png = data as Data
        let fingerprint = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let name = try store.saveAsset(png, extension: "png")
        let previous = store.state.clips
        let entry = ClipboardEntry(kind: .image, text: "화면 캡처", asset: name, sourceApp: "VoiceDraft", fingerprint: fingerprint)
        do {
            try store.update { state in state.clips.insert(entry, at: 0); ClipboardModel.trim(&state) }
        } catch {
            if let url = try? store.assetURL(name) { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        lastImage = try store.assetURL(name); ocrText = ""
        try ClipboardModel.removeDiscardedAssets(previous, store: store)
        return entry
    }
}
