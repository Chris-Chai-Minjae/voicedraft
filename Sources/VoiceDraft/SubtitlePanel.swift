import AppKit
import SwiftUI

@MainActor final class SubtitlePanel: ObservableObject {
    @Published var original = ""
    @Published var translation = ""
    private var panel: NSPanel?
    func show() {
        guard panel == nil else { panel?.orderFrontRegardless(); return }
        let panel = NSPanel(contentRect: NSRect(x: 120, y: 100, width: 700, height: 190),
                            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "VoiceDraft · 실시간 자막"; panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: SubtitleContent(model: self))
        self.panel = panel; panel.orderFrontRegardless()
    }
    func update(original: String, translation: String) { self.original = original; self.translation = translation }
    func close() { panel?.close(); panel = nil }
}
struct SubtitleContent: View {
    @ObservedObject var model: SubtitlePanel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
        let effectiveReduceTransparency = a11yOverride?.reduceTransparency ?? reduceTransparency
        VStack(alignment: .leading, spacing: 12) {
            Text(model.original.isEmpty ? "첫 음성을 기다리고 있어요…" : model.original)
                .font(.callout)
                .foregroundStyle(isDark ? Theme.textOnNavy : Theme.ink)
            Text(model.translation.isEmpty ? "번역 자막이 여기에 표시됩니다" : model.translation)
                .font(.title2)
                .foregroundStyle(isDark ? Theme.textOnNavy : Theme.ink)
                .textSelection(.enabled)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background {
            if effectiveReduceTransparency {
                isDark ? Theme.navy : Color.white
            } else {
                Rectangle().fill(.regularMaterial)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    Theme.borderColor(increasedContrast: increasedContrast, dark: isDark),
                    lineWidth: increasedContrast ? Theme.borderWidth(increasedContrast: true) : 1
                )
        )
    }
}
