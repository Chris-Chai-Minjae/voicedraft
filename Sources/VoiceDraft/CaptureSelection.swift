import AppKit

/// A single-display selection in AppKit global coordinates (origin at lower left).
struct CaptureRegion {
    let displayID: CGDirectDisplayID
    let rect: CGRect
    let displayFrame: CGRect
    let scale: CGFloat
    var sourceRect: CGRect {
        CGRect(x: rect.minX - displayFrame.minX, y: displayFrame.maxY - rect.maxY,
               width: rect.width, height: rect.height)
    }
}

@MainActor final class CaptureSelection {
    private var panels: [SelectionPanel] = []
    private var continuation: CheckedContinuation<CaptureRegion, any Error>?
    private var escapeMonitor: Any?

    func select() async throws -> CaptureRegion {
        guard continuation == nil else { throw CancellationError() }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                for screen in NSScreen.screens {
                    guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
                    let panel = SelectionPanel(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
                    panel.level = .screenSaver; panel.backgroundColor = .clear; panel.isOpaque = false
                    panel.hasShadow = false; panel.isReleasedWhenClosed = false
                    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                    let view = SelectionView(frame: CGRect(origin: .zero, size: screen.frame.size))
                    view.onFinish = { [weak self] rectangle in
                        guard let rectangle else { self?.finish(.failure(CancellationError())); return }
                        let global = rectangle.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
                        self?.finish(.success(CaptureRegion(displayID: number.uint32Value, rect: global,
                                                           displayFrame: screen.frame, scale: screen.backingScaleFactor)))
                    }
                    panel.contentView = view; panels.append(panel)
                    panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(view)
                }
                guard !panels.isEmpty else { finish(.failure(ScreenToolError.noDisplay)); return }
                NSApp.activate(ignoringOtherApps: true)
                escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    if event.keyCode == 53 { self?.finish(.failure(CancellationError())); return nil }
                    return event
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }
    private func finish(_ result: Result<CaptureRegion, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor); self.escapeMonitor = nil }
        for panel in panels { panel.orderOut(nil); panel.close() }
        panels.removeAll(); continuation.resume(with: result)
    }
}

private final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor private final class SelectionView: NSView {
    var onFinish: ((CGRect?) -> Void)?
    private var start: CGPoint?
    private var selection: CGRect?
    override var acceptsFirstResponder: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil); selection = nil; needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let point = convert(event.locationInWindow, from: nil)
        selection = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                           width: abs(start.x - point.x), height: abs(start.y - point.y)).intersection(bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        guard let selection, selection.width >= 16, selection.height >= 16 else {
            onFinish?(nil); return
        }
        onFinish?(selection.integral)
    }
    override func rightMouseDown(with event: NSEvent) { onFinish?(nil) }
    override func cancelOperation(_ sender: Any?) { onFinish?(nil) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.4).setFill(); bounds.fill()
        if let selection {
            NSColor.clear.setFill(); selection.fill(using: .copy)
            NSColor.controlAccentColor.setStroke()
            let path = NSBezierPath(rect: selection); path.lineWidth = 2; path.stroke()
        }
        let text = "드래그하여 캡처 영역 선택 · Esc 또는 오른쪽 클릭으로 취소\n스크롤 캡처는 고정된 머리글·바닥글을 제외해 주세요."
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: NSColor.white]
        (text as NSString).draw(in: CGRect(x: 24, y: bounds.height - 80, width: max(0, bounds.width - 48), height: 56),
                               withAttributes: attributes)
    }
}
