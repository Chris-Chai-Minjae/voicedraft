import AppKit
import SwiftUI

struct AccessibilityDisplayOverride: Equatable, Sendable {
    var increasedContrast: Bool?
    var reduceTransparency: Bool?
    var reduceMotion: Bool?
}

enum Theme {
    static let sidebarWidth: CGFloat = 220
    static let minReadableFontSize: CGFloat = 12
    static let pageTitle = Font.system(size: 28, weight: .semibold)
    static let sectionTitle = Font.system(size: 20, weight: .semibold)
    static func contentInset(for width: CGFloat) -> CGFloat { width >= 800 ? 40 : 28 }
    static func heroFont(for width: CGFloat) -> Font { .system(size: width >= 800 ? 46 : 42, weight: .semibold) }
    static let navy = Color(red: 16 / 255, green: 30 / 255, blue: 56 / 255)
    static let selected = Color(red: 34 / 255, green: 54 / 255, blue: 83 / 255)
    static let ink = Color(red: 23 / 255, green: 36 / 255, blue: 59 / 255)
    static let muted = Color(red: 104 / 255, green: 117 / 255, blue: 140 / 255)
    static let mutedOnInset = Color(red: 95 / 255, green: 108 / 255, blue: 131 / 255)
    static let mutedOnControl = Color(red: 85 / 255, green: 98 / 255, blue: 122 / 255)
    static let textOnNavy = Color(red: 247 / 255, green: 249 / 255, blue: 252 / 255)
    static let error = Color(red: 165 / 255, green: 30 / 255, blue: 36 / 255)
    static let errorSurface = Color(red: 253 / 255, green: 242 / 255, blue: 241 / 255)
    static let surface = Color(red: 245 / 255, green: 247 / 255, blue: 251 / 255)
    static let divider = Color(red: 226 / 255, green: 231 / 255, blue: 239 / 255)
    static let accentBlueWCAG = Color(red: 49 / 255, green: 111 / 255, blue: 214 / 255)
    static let hudErrorAccent = Color(red: 255 / 255, green: 105 / 255, blue: 97 / 255)
    static let hudErrorText = Color(red: 255 / 255, green: 214 / 255, blue: 211 / 255)

    // Dark Mode & Increase Contrast accessible tokens (WCAG AA compliant).
    static let darkSurface = Color(red: 22 / 255, green: 34 / 255, blue: 56 / 255)
    static let darkCard = Color(red: 16 / 255, green: 26 / 255, blue: 44 / 255)
    static let darkMutedText = Color(red: 190 / 255, green: 201 / 255, blue: 219 / 255)
    static let darkDivider = Color(red: 64 / 255, green: 84 / 255, blue: 115 / 255)
    static let highContrastMutedLight = Color(red: 58 / 255, green: 71 / 255, blue: 95 / 255)
    static let highContrastDividerLight = Color(red: 78 / 255, green: 92 / 255, blue: 116 / 255)
    static let highContrastBorderDark = Color(red: 215 / 255, green: 224 / 255, blue: 240 / 255)

    static func hudBorder(increasedContrast: Bool) -> Color {
        increasedContrast ? highContrastBorderDark : Color.white.opacity(0.32)
    }

    static func hudSurface(reduceTransparency: Bool) -> Color {
        navy.opacity(reduceTransparency ? 1.0 : 0.88)
    }

    static func borderWidth(increasedContrast: Bool) -> CGFloat {
        increasedContrast ? 2.0 : 1.0
    }

    static func borderColor(increasedContrast: Bool, dark: Bool = false) -> Color {
        if dark {
            return increasedContrast ? highContrastBorderDark : darkDivider
        }
        return increasedContrast ? highContrastDividerLight : divider
    }

    static func mutedText(increasedContrast: Bool, dark: Bool = false) -> Color {
        if dark {
            return increasedContrast ? textOnNavy : darkMutedText
        }
        return increasedContrast ? highContrastMutedLight : mutedOnInset
    }

    struct RGB: Equatable, Sendable {
        let r: Double
        let g: Double
        let b: Double

        init(byteRed: Int, byteGreen: Int, byteBlue: Int) {
            self.r = Double(byteRed) / 255.0
            self.g = Double(byteGreen) / 255.0
            self.b = Double(byteBlue) / 255.0
        }

        init(r: Double, g: Double, b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }

        static let white = RGB(byteRed: 255, byteGreen: 255, byteBlue: 255)
        static let surface = RGB(byteRed: 245, byteGreen: 247, byteBlue: 251)
        static let ink = RGB(byteRed: 23, byteGreen: 36, byteBlue: 59)
        static let navy = RGB(byteRed: 16, byteGreen: 30, byteBlue: 56)
        static let selected = RGB(byteRed: 34, byteGreen: 54, byteBlue: 83)
        static let muted = RGB(byteRed: 104, byteGreen: 117, byteBlue: 140)
        static let mutedOnInset = RGB(byteRed: 95, byteGreen: 108, byteBlue: 131)
        static let mutedOnControl = RGB(byteRed: 85, byteGreen: 98, byteBlue: 122)
        static let textOnNavy = RGB(byteRed: 247, byteGreen: 249, byteBlue: 252)
        static let error = RGB(byteRed: 165, byteGreen: 30, byteBlue: 36)
        static let errorSurface = RGB(byteRed: 253, byteGreen: 242, byteBlue: 241)
        static let divider = RGB(byteRed: 226, byteGreen: 231, byteBlue: 239)
        static let accentBlueWCAG = RGB(byteRed: 49, byteGreen: 111, byteBlue: 214)
        static let hudErrorAccent = RGB(byteRed: 255, byteGreen: 105, byteBlue: 97)
        static let hudErrorText = RGB(byteRed: 255, byteGreen: 214, byteBlue: 211)
        static let darkSurface = RGB(byteRed: 22, byteGreen: 34, byteBlue: 56)
        static let darkCard = RGB(byteRed: 16, byteGreen: 26, byteBlue: 44)
        static let darkMutedText = RGB(byteRed: 190, byteGreen: 201, byteBlue: 219)
        static let darkDivider = RGB(byteRed: 64, byteGreen: 84, byteBlue: 115)
        static let highContrastMutedLight = RGB(byteRed: 58, byteGreen: 71, byteBlue: 95)
        static let highContrastDividerLight = RGB(byteRed: 78, byteGreen: 92, byteBlue: 116)
        static let highContrastBorderDark = RGB(byteRed: 215, byteGreen: 224, byteBlue: 240)
    }

    static func relativeLuminance(_ rgb: RGB) -> Double {
        func linearize(_ channel: Double) -> Double {
            let clamped = max(0, min(1, channel))
            return clamped <= 0.03928 ? clamped / 12.92 : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(rgb.r) + 0.7152 * linearize(rgb.g) + 0.0722 * linearize(rgb.b)
    }

    static func contrastRatio(_ fg: RGB, over bg: RGB) -> Double {
        let l1 = relativeLuminance(fg)
        let l2 = relativeLuminance(bg)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    static func alphaBlend(_ fg: RGB, alpha: Double, over bg: RGB) -> RGB {
        let a = max(0, min(1, alpha))
        return RGB(
            r: fg.r * a + bg.r * (1 - a),
            g: fg.g * a + bg.g * (1 - a),
            b: fg.b * a + bg.b * (1 - a)
        )
    }
}

struct WindowAppearanceAccessor: NSViewRepresentable {
    let appearanceName: NSAppearance.Name
    var disablePersistence: Bool = false

    final class ObserverView: NSView {
        var appearanceName: NSAppearance.Name = .aqua
        var disablePersistence = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyAppearance()
        }

        func applyAppearance() {
            guard let window else { return }
            window.appearance = NSAppearance(named: appearanceName)
            if disablePersistence {
                Self.clearPersistence(in: window)
            }
        }

        static func clearPersistence(in window: NSWindow) {
            window.isRestorable = false
            window.tabbingMode = .disallowed
            window.setFrameAutosaveName("")
            window.toolbar?.autosavesConfiguration = false
            enforceSplitLayoutAndClearAutosave(in: window.contentView)
        }

        private static func enforceSplitLayoutAndClearAutosave(in view: NSView?) {
            guard let view else { return }
            if let split = view as? NSSplitView {
                if split.autosaveName != nil {
                    split.autosaveName = nil
                }
                if split.isVertical && split.arrangedSubviews.count == 2 {
                    let first = split.arrangedSubviews[0]
                    if !split.isSubviewCollapsed(first), abs(first.frame.width - Theme.sidebarWidth) > 1.0 {
                        split.setPosition(Theme.sidebarWidth, ofDividerAt: 0)
                    }
                }
            }
            for subview in view.subviews {
                enforceSplitLayoutAndClearAutosave(in: subview)
            }
        }
    }

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.appearanceName = appearanceName
        view.disablePersistence = disablePersistence
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.appearanceName = appearanceName
        view.disablePersistence = disablePersistence
        view.applyAppearance()
    }
}

@MainActor enum WorkspaceFormat {
    static let locale = Locale(identifier: "ko_KR")
    static let dateTime = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    static func timeString(_ date: Date) -> String { clock.string(from: date) }

    static func sourceTitle(_ source: String) -> String {
        switch source {
        case "microphone": "마이크"
        case "system": "시스템 음성"
        case "video": "화면 비디오"
        case "import": "가져온 파일"
        default: source
        }
    }
}

private struct WorkspaceContentInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 28
}

private struct AccessibilityDisplayOverrideKey: EnvironmentKey {
    static let defaultValue: AccessibilityDisplayOverride? = nil
}

extension EnvironmentValues {
    var workspaceContentInset: CGFloat {
        get { self[WorkspaceContentInsetKey.self] }
        set { self[WorkspaceContentInsetKey.self] = newValue }
    }

    var accessibilityDisplayOverride: AccessibilityDisplayOverride? {
        get { self[AccessibilityDisplayOverrideKey.self] }
        set { self[AccessibilityDisplayOverrideKey.self] = newValue }
    }
}
