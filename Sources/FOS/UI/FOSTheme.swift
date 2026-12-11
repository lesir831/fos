import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Window Identifiers

/// Stable AppKit window identifiers so `DialogMonitor` reliably ignores FOS's own windows.
public enum FOSWindowIdentifiers {
    public static let floatingBarPanel = NSUserInterfaceItemIdentifier("FOSFloatingBarPanel")
    public static let preferencesWindow = NSUserInterfaceItemIdentifier("FOSPreferencesWindow")
    public static let testOpenPanel = NSUserInterfaceItemIdentifier("FOSTestOpenPanel")
    public static let testSavePanel = NSUserInterfaceItemIdentifier("FOSTestSavePanel")
}

// MARK: - Docking Geometry

/// Pure, deterministic docking geometry calculator for positioning the floating quick-jump bar
/// relative to an Open/Save dialog in AppKit global screen coordinates (bottom-left origin, `+Y` up).
///
/// Behavior:
/// - Resolves panel width from `settings.barWidthMode`:
///   - `.matchDialog`: matches `dialogFrame.width`, clamped to `[420, 880]` pt.
///   - `.compact`: `460` pt.
///   - `.wide`: `640` pt.
/// - Finds the screen (`visibleFrame`) containing `dialogFrame` (largest intersection area, or nearest center).
/// - Docks directly below `dialogFrame` with `settings.barVerticalOffset` gap.
/// - If insufficient room exists below the dialog (`barOriginY < screen.minY`), flips cleanly above `dialogFrame`.
/// - If neither below nor above fits cleanly (e.g. full-height dialog), hugs the bottom of `screen.visibleFrame`
///   so the panel is ALWAYS 100% visible and never clipped off-screen.
/// - Clamps horizontally within `screen.visibleFrame`.
public func computePanelFrame(
    for dialogFrame: CGRect,
    barHeight: CGFloat,
    settings: FOSSettings,
    screens: [CGRect]
) -> CGRect {
    let minMatchWidth: CGFloat = 420
    let maxMatchWidth: CGFloat = 880
    let gap = max(0, settings.barVerticalOffset)

    let desiredWidth: CGFloat
    switch settings.barWidthMode {
    case .matchDialog:
        desiredWidth = min(max(dialogFrame.width, minMatchWidth), maxMatchWidth)
    case .compact:
        desiredWidth = settings.barWidthMode.resolvedWidth(forDialogWidth: dialogFrame.width)
    case .wide:
        desiredWidth = settings.barWidthMode.resolvedWidth(forDialogWidth: dialogFrame.width)
    }

    let safeBarHeight = max(44, barHeight)

    guard let screen = selectContainingScreen(for: dialogFrame, in: screens) else {
        let originX = (dialogFrame.midX - desiredWidth / 2.0).rounded()
        let originY = (dialogFrame.minY - gap - safeBarHeight).rounded()
        return CGRect(x: originX, y: originY, width: desiredWidth.rounded(), height: safeBarHeight.rounded())
    }

    // Clamp size so the panel never exceeds the containing screen's visible bounds.
    let clampedWidth = min(desiredWidth, max(1, screen.width)).rounded()
    let clampedHeight = min(safeBarHeight, max(1, screen.height)).rounded()

    // Center horizontally under the dialog (flush when matching dialog width) and clamp to screen visibleFrame.
    let idealX = dialogFrame.midX - clampedWidth / 2.0
    let minX = screen.minX
    let maxX = max(screen.minX, screen.maxX - clampedWidth)
    let clampedX = min(max(idealX, minX), maxX).rounded()

    // Primary position: directly below the dialog.
    let belowY = dialogFrame.minY - gap - clampedHeight
    let aboveY = dialogFrame.maxY + gap

    let chosenY: CGFloat
    if belowY >= screen.minY {
        // Fits below dialog; clamp upper edge in case dialog extends above the screen.
        let maxY = max(screen.minY, screen.maxY - clampedHeight)
        chosenY = min(belowY, maxY)
    } else if aboveY + clampedHeight <= screen.maxY {
        // Insufficient room below -> flip cleanly above the dialog.
        chosenY = max(aboveY, screen.minY)
    } else {
        // Neither below nor above has full clearance -> hug the bottom of screen.visibleFrame.
        chosenY = screen.minY
    }

    let finalY = min(max(chosenY, screen.minY), max(screen.minY, screen.maxY - clampedHeight)).rounded()
    return CGRect(x: clampedX, y: finalY, width: clampedWidth, height: clampedHeight)
}

/// Selects the screen rectangle that best contains `dialogFrame`:
/// 1. Largest positive intersection area with `dialogFrame`.
/// 2. Fallback: nearest screen bounds to `dialogFrame`'s center point.
private func selectContainingScreen(for dialogFrame: CGRect, in screens: [CGRect]) -> CGRect? {
    guard !screens.isEmpty else { return nil }
    if screens.count == 1 { return screens[0] }

    var bestScreen: CGRect?
    var bestArea: CGFloat = 0

    for screen in screens {
        let intersection = dialogFrame.intersection(screen)
        if !intersection.isNull && !intersection.isEmpty {
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestScreen = screen
            }
        }
    }

    if let bestScreen {
        return bestScreen
    }

    // No intersection: pick the screen closest to dialog center.
    let center = CGPoint(x: dialogFrame.midX, y: dialogFrame.midY)
    return screens.min { lhs, rhs in
        squaredDistance(from: center, to: lhs) < squaredDistance(from: center, to: rhs)
    }
}

private func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
    let clampedX = min(max(point.x, rect.minX), rect.maxX)
    let clampedY = min(max(point.y, rect.minY), rect.maxY)
    let dx = point.x - clampedX
    let dy = point.y - clampedY
    return dx * dx + dy * dy
}

// MARK: - Private Sendable Color Helpers (Swift 6 Safe)

/// Pure `Sendable` sRGB components used inside `NSColor(name:dynamicProvider:)` closures
/// so dynamic color providers never call `@MainActor` helpers.
private struct SRGBSpec: Sendable {
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat
    let a: CGFloat

    init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    func makeColor(alpha overrideAlpha: CGFloat? = nil) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: overrideAlpha ?? a)
    }
}

private func dynamicSRGBColor(light: SRGBSpec, dark: SRGBSpec) -> NSColor {
    NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? dark.makeColor() : light.makeColor()
    }
}

private func dynamicAccentAlphaColor(lightAlpha: CGFloat, darkAlpha: CGFloat) -> NSColor {
    NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor.controlAccentColor.withAlphaComponent(isDark ? darkAlpha : lightAlpha)
    }
}

private func sourceSRGBSpec(for kind: FileManagerKind) -> SRGBSpec {
    switch kind {
    case .finder:
        // Crisp macOS sky blue
        return SRGBSpec(0.10, 0.52, 0.98)
    case .bloom:
        // Vibrant teal-cyan
        return SRGBSpec(0.04, 0.66, 0.80)
    case .qspace:
        // Refined indigo-violet
        return SRGBSpec(0.47, 0.36, 0.95)
    case .favorite:
        // Warm amber gold
        return SRGBSpec(0.94, 0.64, 0.12)
    case .recent:
        // Cool muted slate
        return SRGBSpec(0.44, 0.53, 0.62)
    }
}

// MARK: - Design System & Theme

/// Visual design tokens, adaptive Light & Dark colors, typography, layout metrics,
/// motion timings, and asset helpers for FOS pure-AppKit UI (macOS 14+).
@MainActor
public enum FOSTheme {
    // MARK: Layout Metrics Namespace

    public enum Metrics {
        public static let panelCornerRadius: CGFloat = 16
        public static let cardCornerRadius: CGFloat = 11
        public static let rowCornerRadius: CGFloat = 9
        public static let pillCornerRadius: CGFloat = 7
        public static let keycapCornerRadius: CGFloat = 5
        public static let calloutCornerRadius: CGFloat = 9
        public static let badgeCornerRadius: CGFloat = 5.5

        public static let searchHeaderHeight: CGFloat = 52
        public static let filterStripHeight: CGFloat = 32
        public static let permissionBannerHeight: CGFloat = 30
        public static let rowHeight: CGFloat = 44
        public static let rowVerticalSpacing: CGFloat = 2
        public static let listVerticalPadding: CGFloat = 6
        public static let emptyStateHeight: CGFloat = 118
        public static let footerBarHeight: CGFloat = 34
        public static let statusToastHeight: CGFloat = 0

        public static let rowHorizontalInset: CGFloat = 8
        public static let calloutHorizontalInset: CGFloat = 8
        public static let dividerThickness: CGFloat = 1
        public static let hairlineBorderWidth: CGFloat = 0.5
        public static let folderIconSize: CGFloat = 26
        public static let squircleDefaultSize: CGFloat = 26

        // v3/v4 strict floating bar grid metrics (in root surface coordinates)
        /// Shared outer horizontal inset (`16pt`) aligning filter pills, folder icons, row keycaps, and footer hints.
        public static let floatingContentInset: CGFloat = 16
        /// Strict left icon center-X axis (`28pt` in root coordinates) shared by header magnifier, row folder icon, and footer host icon.
        public static let floatingIconColumnCenterX: CGFloat = 28
        /// Strict left text leading-X axis (`48pt` in root coordinates) shared by search field, row title/path, and footer context label.
        public static let floatingTextColumnLeading: CGFloat = 48
        public static let rowFolderIconSize: CGFloat = 24
        public static let rowStarSlotSize: CGFloat = 20
        public static let rowKeycapWidth: CGFloat = 28
        public static let sourceAppIconSize: CGFloat = 16
        public static let sourceAppIconOverlap: CGFloat = 5
        public static let footerContextIconSize: CGFloat = 16
    }

    // MARK: Motion Namespace

    @MainActor
    public enum Motion {
        public static let hoverDuration: TimeInterval = 0.10
        public static let fastDuration: TimeInterval = 0.12
        public static let panelFadeInDuration: TimeInterval = 0.13
        public static let toastTransitionDuration: TimeInterval = 0.15
        public static let windowResizeDuration: TimeInterval = 0.18

        /// Returns `0` when macOS Reduce Motion is enabled, otherwise `base`.
        public static func duration(_ base: TimeInterval) -> TimeInterval {
            FOSTheme.prefersReducedMotion ? 0 : base
        }
    }

    /// True when the user has enabled macOS System Settings -> Accessibility -> Display -> Reduce motion.
    public static var prefersReducedMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: Flat Metric Tokens (Direct Access)

    public static let panelCornerRadius: CGFloat = Metrics.panelCornerRadius
    public static let cardCornerRadius: CGFloat = Metrics.cardCornerRadius
    public static let rowCornerRadius: CGFloat = Metrics.rowCornerRadius
    public static let pillCornerRadius: CGFloat = Metrics.pillCornerRadius
    public static let keycapCornerRadius: CGFloat = Metrics.keycapCornerRadius
    public static let calloutCornerRadius: CGFloat = Metrics.calloutCornerRadius
    public static let badgeCornerRadius: CGFloat = Metrics.badgeCornerRadius

    public static let searchHeaderHeight: CGFloat = Metrics.searchHeaderHeight
    public static let filterStripHeight: CGFloat = Metrics.filterStripHeight
    public static let permissionBannerHeight: CGFloat = Metrics.permissionBannerHeight
    public static let rowHeight: CGFloat = Metrics.rowHeight
    public static let rowVerticalSpacing: CGFloat = Metrics.rowVerticalSpacing
    public static let listVerticalPadding: CGFloat = Metrics.listVerticalPadding
    public static let emptyStateHeight: CGFloat = Metrics.emptyStateHeight
    public static let footerBarHeight: CGFloat = Metrics.footerBarHeight
    public static let statusToastHeight: CGFloat = Metrics.statusToastHeight

    // MARK: v3 Quiet Floating Surface & Interaction Tokens

    /// Glaze laid over the system Liquid Glass / vibrancy backdrop of the floating bar.
    ///
    /// Tuned so the bar reads near-white (Light) / deep graphite (Dark) even when nothing is blurred
    /// behind it (offscreen renders, Reduce Transparency, busy wallpapers), while still letting a hint
    /// of the live backdrop through on screen.
    public static var floatingGlazeColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.985, 0.985, 0.99, 0.80),
            dark: SRGBSpec(0.115, 0.115, 0.125, 0.80)
        )
    }

    /// Single hairline framing the floating bar (rendered at 0.5pt = 1 device pixel on Retina).
    public static var floatingEdgeColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.13),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.15)
        )
    }

    /// Whisper-quiet hairline separating the floating bar's chrome sections.
    public static var floatingDividerColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.085),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.09)
        )
    }

    /// Soft accent-tinted selection fill (no border) for quiet list rows.
    public static var quietSelectionFillColor: NSColor {
        dynamicAccentAlphaColor(lightAlpha: 0.13, darkAlpha: 0.20)
    }

    /// Neutral hover wash for quiet list rows.
    public static var quietHoverFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.04),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.055)
        )
    }

    /// Subtle filled capsule behind the selected quiet filter segment.
    public static var quietSegmentSelectedFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.07),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.12)
        )
    }

    /// Hover wash for quiet segments / icon buttons / text links.
    public static var quietControlHoverFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.045),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.07)
        )
    }

    /// Borderless, shadowless keycap fill used by `FOSKeycapView.Look.flat`.
    public static var flatKeycapFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.06),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.10)
        )
    }

    /// Flat keycap fill on an accent-tinted selected row (slightly lifted so it separates from the tint).
    public static var flatKeycapOnSelectionFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(1.0, 1.0, 1.0, 0.78),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.13)
        )
    }

    /// Accent used for fuzzy-matched characters: identical treatment on selected and unselected rows
    /// (no background box, no underline). Lifted toward white in Dark Mode so it stays legible on the
    /// accent-tinted selection, and nudged slightly deeper in Light Mode for contrast on white glass.
    public static var matchEmphasisColor: NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB)
                ?? NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1.0)
            if isDark {
                return accent.blended(withFraction: 0.30, of: .white) ?? accent
            }
            return accent.blended(withFraction: 0.10, of: .black) ?? accent
        }
    }

    /// Warm amber used only where it carries meaning (favorite star, permission shield).
    public static var favoriteStarColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.96, 0.62, 0.04, 1.0),
            dark: SRGBSpec(1.0, 0.76, 0.22, 1.0)
        )
    }

    // MARK: Appearance Detection

    public static func isDarkAppearance(_ appearance: NSAppearance? = NSApp?.effectiveAppearance) -> Bool {
        guard let appearance else { return false }
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // MARK: Surface, Glass & Divider Colors

    /// Adaptive luminous glaze layered directly above `.popover` vibrancy so Light Mode feels crisp
    /// rather than murky grey and Dark Mode has refined graphite depth.
    public static var panelGlazeColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(1.0, 1.0, 1.0, 0.34),
            dark: SRGBSpec(0.10, 0.105, 0.12, 0.42)
        )
    }

    /// Crisp 1pt outer hairline framing floating glass panels.
    public static var panelBorderColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.11),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.16)
        )
    }

    /// Subtle 1pt top inner glass rim catching overhead light along the top edge of floating surfaces.
    public static var panelTopSpecularColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(1.0, 1.0, 1.0, 0.72),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.20)
        )
    }

    /// Delicate hairline separator between floating bar chrome sections and grouped settings rows.
    public static var subtleDividerColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.075),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.095)
        )
    }

    /// Quiet recessed tint for the persistent bottom Raycast-style footer bar.
    public static var footerSurfaceColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.025),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.03)
        )
    }

    /// Secondary and tertiary adaptive ink helpers.
    public static var secondaryTextColor: NSColor { .secondaryLabelColor }
    public static var tertiaryTextColor: NSColor { .tertiaryLabelColor }

    // MARK: Row Interactive States (Soft Inset Capsule, No Harsh Box Outline)

    public static var rowSelectionFillColor: NSColor {
        dynamicAccentAlphaColor(lightAlpha: 0.15, darkAlpha: 0.26)
    }

    /// Intentionally transparent in Light Mode and ultra-subtle inner sheen in Dark Mode (zero harsh outline).
    public static var rowSelectionBorderColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.0),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.08)
        )
    }

    public static var rowHoverFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.045),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.065)
        )
    }

    public static var rowPressedFillColor: NSColor {
        dynamicAccentAlphaColor(lightAlpha: 0.22, darkAlpha: 0.36)
    }

    // MARK: Pills & Keycaps

    public static var pillInactiveFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.055),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.08)
        )
    }

    public static var pillPressedFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.10),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.14)
        )
    }

    public static var pillSelectedGlassFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(1.0, 1.0, 1.0, 0.78),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.16)
        )
    }

    public static var pillSelectedGlassBorderColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.08),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.16)
        )
    }

    public static var keycapFillColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(1.0, 1.0, 1.0, 0.72),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.09)
        )
    }

    public static var keycapBorderColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.12),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.16)
        )
    }

    public static var keycapTopHighlightColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(1.0, 1.0, 1.0, 0.88),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.15)
        )
    }

    public static var keycapBottomShadowColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.09),
            dark: SRGBSpec(0.0, 0.0, 0.0, 0.36)
        )
    }

    public static var keycapEmphasizedFillColor: NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor.white.withAlphaComponent(0.16)
                : NSColor.controlAccentColor.withAlphaComponent(0.12)
        }
    }

    public static var keycapEmphasizedBorderColor: NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor.white.withAlphaComponent(0.24)
                : NSColor.controlAccentColor.withAlphaComponent(0.25)
        }
    }

    /// Compatibility alias forwarding to `keycapFillColor`.
    public static var shortcutBadgeFillColor: NSColor {
        keycapFillColor
    }

    // MARK: Settings Cards

    public static var cardBackgroundColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(1.0, 1.0, 1.0, 0.92),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.055)
        )
    }

    public static var cardBorderColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.08),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.10)
        )
    }

    public static var cardShadowColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.0, 0.0, 0.06),
            dark: SRGBSpec(0.0, 0.0, 0.0, 0.0)
        )
    }

    // MARK: Selection-Aware Fuzzy Match Highlight Colors

    /// Default (unselected row) crisp accent text color for fuzzy-matched glyphs.
    public static var matchHighlightTextColor: NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 0.46, green: 0.80, blue: 1.0, alpha: 1.0)
                : NSColor.controlAccentColor
        }
    }

    /// Default (unselected row) delicate low-alpha highlight fill behind fuzzy-matched glyphs.
    public static var matchHighlightBackgroundColor: NSColor {
        dynamicAccentAlphaColor(lightAlpha: 0.10, darkAlpha: 0.16)
    }

    /// Selection-aware foreground color for fuzzy-matched characters:
    /// - Selected: pure white in Dark Mode / deep crisp accent in Light Mode for high contrast on tinted capsules.
    /// - Unselected: crisp adaptive accent (`matchHighlightTextColor`).
    public static func matchHighlightTextColor(isSelected: Bool) -> NSColor {
        guard isSelected else { return matchHighlightTextColor }
        return dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.32, 0.78, 1.0),
            dark: SRGBSpec(1.0, 1.0, 1.0, 1.0)
        )
    }

    /// Selection-aware background color for fuzzy-matched characters:
    /// - Selected: explicitly `nil` (zero boxy background clash on tinted selection rows!).
    /// - Unselected: delicate low-alpha soft highlight (`matchHighlightBackgroundColor`).
    public static func matchHighlightBackgroundColor(isSelected: Bool) -> NSColor? {
        isSelected ? nil : matchHighlightBackgroundColor
    }

    /// Selection-aware subtle underline tint used alongside bold foreground on selected rows.
    public static func matchHighlightUnderlineColor(isSelected: Bool) -> NSColor? {
        guard isSelected else { return nil }
        return dynamicSRGBColor(
            light: SRGBSpec(0.0, 0.32, 0.78, 0.62),
            dark: SRGBSpec(1.0, 1.0, 1.0, 0.78)
        )
    }

    // MARK: Semantic Status Accents

    public static var warningAccentColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.82, 0.48, 0.04, 1.0),
            dark: SRGBSpec(0.98, 0.72, 0.24, 1.0)
        )
    }

    public static var errorAccentColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.84, 0.20, 0.19, 1.0),
            dark: SRGBSpec(1.0, 0.42, 0.39, 1.0)
        )
    }

    public static var successAccentColor: NSColor {
        dynamicSRGBColor(
            light: SRGBSpec(0.12, 0.62, 0.27, 1.0),
            dark: SRGBSpec(0.28, 0.84, 0.44, 1.0)
        )
    }

    // MARK: File Manager & Virtual Source Palette

    /// Primary source accent color:
    /// Finder sky blue / Bloom teal-cyan / QSpace indigo-violet / Favorite warm amber / Recent cool slate.
    public static func sourceAccentColor(for kind: FileManagerKind) -> NSColor {
        sourceSRGBSpec(for: kind).makeColor()
    }

    /// Low-noise translucent tinted glass fill for source badges (Light `0.11`, Dark `0.20`).
    public static func sourceBadgeFillColor(for kind: FileManagerKind) -> NSColor {
        let spec = sourceSRGBSpec(for: kind)
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return spec.makeColor(alpha: isDark ? 0.20 : 0.11)
        }
    }

    /// Subtle tinted hairline border framing source micro-badges (Light `0.18`, Dark `0.26`).
    public static func sourceBadgeBorderColor(for kind: FileManagerKind) -> NSColor {
        let spec = sourceSRGBSpec(for: kind)
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return spec.makeColor(alpha: isDark ? 0.26 : 0.18)
        }
    }

    /// High-contrast adaptive text color paired with `sourceBadgeFillColor(for:)`.
    public static func sourceBadgeTextColor(for kind: FileManagerKind) -> NSColor {
        switch kind {
        case .finder:
            return dynamicSRGBColor(
                light: SRGBSpec(0.05, 0.38, 0.80, 1.0),
                dark: SRGBSpec(0.52, 0.80, 1.0, 1.0)
            )
        case .bloom:
            return dynamicSRGBColor(
                light: SRGBSpec(0.02, 0.47, 0.60, 1.0),
                dark: SRGBSpec(0.40, 0.88, 0.96, 1.0)
            )
        case .qspace:
            return dynamicSRGBColor(
                light: SRGBSpec(0.36, 0.23, 0.80, 1.0),
                dark: SRGBSpec(0.76, 0.66, 1.0, 1.0)
            )
        case .favorite:
            return dynamicSRGBColor(
                light: SRGBSpec(0.68, 0.43, 0.03, 1.0),
                dark: SRGBSpec(1.0, 0.81, 0.36, 1.0)
            )
        case .recent:
            return dynamicSRGBColor(
                light: SRGBSpec(0.30, 0.39, 0.48, 1.0),
                dark: SRGBSpec(0.72, 0.80, 0.88, 1.0)
            )
        }
    }

    // MARK: Typography Scale

    @MainActor
    public enum Typography {
        public static let searchInput = NSFont.systemFont(ofSize: 18, weight: .regular)
        public static let rowTitle = NSFont.systemFont(ofSize: 13, weight: .medium)
        public static let rowTitleHighlight = NSFont.systemFont(ofSize: 13, weight: .semibold)
        public static let rowPath = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        public static let rowPathHighlight = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        public static let quietSegment = NSFont.systemFont(ofSize: 12, weight: .regular)
        public static let quietSegmentSelected = NSFont.systemFont(ofSize: 12, weight: .medium)
        public static let quietCaption = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        public static let pillLabel = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        public static let badge = NSFont.systemFont(ofSize: 10, weight: .semibold)
        public static let keycap: NSFont = {
            let base = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            if let rounded = base.fontDescriptor.withDesign(.rounded),
               let font = NSFont(descriptor: rounded, size: 10.5) {
                return font
            }
            return NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        }()
        public static let footerHint = NSFont.systemFont(ofSize: 11, weight: .regular)
        public static let sectionHeader = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        public static let settingsTitle = NSFont.systemFont(ofSize: 13, weight: .medium)
        public static let settingsSubtitle = NSFont.systemFont(ofSize: 11, weight: .regular)
        public static let monoSmall = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        public static let aboutTitle = NSFont.systemFont(ofSize: 24, weight: .bold)
    }

    public static let searchFieldFont = Typography.searchInput
    public static let rowTitleFont = Typography.rowTitle
    public static let rowTitleHighlightFont = Typography.rowTitleHighlight
    public static let rowPathFont = Typography.rowPath
    public static let rowPathHighlightFont = Typography.rowPathHighlight
    public static let badgeFont = Typography.badge
    public static let filterPillFont = Typography.pillLabel
    public static let shortcutHintFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
    public static let countBadgeFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    public static let footerHintFont = Typography.footerHint
    public static let keycapFont = Typography.keycap
    public static let sectionHeaderFont = Typography.sectionHeader
    public static let settingsTitleFont = Typography.settingsTitle
    public static let settingsSubtitleFont = Typography.settingsSubtitle
    public static let monoSmallFont = Typography.monoSmall
    public static let aboutTitleFont = Typography.aboutTitle

    // MARK: Attributed String Highlighting (CJK / Unicode Safe, Selection-Aware)

    /// Builds a CJK/Unicode-safe `NSAttributedString` for `text` applying highlight attributes to every valid
    /// `Range<String.Index>`.
    ///
    /// Pass `highlightBackground: nil` and `underlineMatches: true` on selected rows so matched text renders
    /// with crisp high-contrast bold + subtle underline and zero muddy background boxes.
    public static func highlightedAttributedString(
        text: String,
        matchedRanges: [Range<String.Index>],
        baseFont: NSFont,
        highlightFont: NSFont,
        baseColor: NSColor,
        highlightColor: NSColor = matchHighlightTextColor,
        highlightBackground: NSColor? = matchHighlightBackgroundColor,
        underlineMatches: Bool = false,
        lineBreakMode: NSLineBreakMode = .byTruncatingTail
    ) -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = lineBreakMode
        paragraphStyle.allowsDefaultTighteningForTruncation = true

        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: baseColor,
                .paragraphStyle: paragraphStyle
            ]
        )

        guard !matchedRanges.isEmpty, !text.isEmpty else {
            return attributed
        }

        let fullLength = attributed.length
        for range in matchedRanges {
            guard range.lowerBound >= text.startIndex,
                  range.upperBound <= text.endIndex,
                  range.lowerBound < range.upperBound else {
                continue
            }
            let nsRange = NSRange(range, in: text)
            guard nsRange.location != NSNotFound,
                  nsRange.length > 0,
                  nsRange.location + nsRange.length <= fullLength else {
                continue
            }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: highlightFont,
                .foregroundColor: highlightColor
            ]
            if let highlightBackground {
                attrs[.backgroundColor] = highlightBackground
            }
            if underlineMatches {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attrs[.underlineColor] = highlightColor
            }
            attributed.addAttributes(attrs, range: nsRange)
        }

        return attributed
    }

    /// Selection-aware convenience wrapper for `highlightedAttributedString(...)`:
    /// - Unselected: crisp accent bold + delicate low-alpha soft highlight.
    /// - Selected: high-contrast bold foreground + subtle crisp underline + `nil` background.
    public static func highlightedAttributedString(
        text: String,
        matchedRanges: [Range<String.Index>],
        baseFont: NSFont,
        highlightFont: NSFont,
        baseColor: NSColor,
        isSelected: Bool,
        lineBreakMode: NSLineBreakMode = .byTruncatingTail
    ) -> NSAttributedString {
        let result = highlightedAttributedString(
            text: text,
            matchedRanges: matchedRanges,
            baseFont: baseFont,
            highlightFont: highlightFont,
            baseColor: baseColor,
            highlightColor: matchHighlightTextColor(isSelected: isSelected),
            highlightBackground: matchHighlightBackgroundColor(isSelected: isSelected),
            underlineMatches: isSelected,
            lineBreakMode: lineBreakMode
        )
        if isSelected,
           let underlineColor = matchHighlightUnderlineColor(isSelected: true),
           let mutable = result.mutableCopy() as? NSMutableAttributedString,
           !matchedRanges.isEmpty,
           !text.isEmpty {
            let fullLength = mutable.length
            for range in matchedRanges {
                guard range.lowerBound >= text.startIndex,
                      range.upperBound <= text.endIndex,
                      range.lowerBound < range.upperBound else { continue }
                let nsRange = NSRange(range, in: text)
                guard nsRange.location != NSNotFound,
                      nsRange.length > 0,
                      nsRange.location + nsRange.length <= fullLength else { continue }
                mutable.addAttribute(.underlineColor, value: underlineColor, range: nsRange)
            }
            return mutable
        }
        return result
    }

    // MARK: Asset & Symbol Loaders

    private static var statusDotCache: [String: NSImage] = [:]
    private static let maxStatusDotCacheEntries = 16

    /// Evicts cached status dot bitmaps when the menu bar closes or the system sleeps.
    public static func clearStatusDotCache() {
        statusDotCache.removeAll(keepingCapacity: false)
    }

    /// Rasterizes a potentially huge multi-representation `NSImage` (such as `NSWorkspace.shared.icon(forFile:)`
    /// or `AppIcon.icns`, which carry 512×512 / 1024×1024 bitmaps up to 4 MB each) into a single compact
    /// `@2x` `NSBitmapImageRep` inside an `autoreleasepool` (e.g. `24×24@2x` = ~9 KB, `16×16@2x` = ~4 KB).
    public static func rasterizedImage(
        from source: NSImage,
        size: NSSize,
        scale: CGFloat = 2.0
    ) -> NSImage {
        let widthPt = max(1, ceil(size.width))
        let heightPt = max(1, ceil(size.height))
        let effectiveScale = max(1.0, min(scale, 2.0))
        let pixelsWide = max(1, Int((widthPt * effectiveScale).rounded()))
        let pixelsHigh = max(1, Int((heightPt * effectiveScale).rounded()))

        return autoreleasepool {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelsWide,
                pixelsHigh: pixelsHigh,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                let copy = source.copy() as? NSImage ?? source
                copy.size = NSSize(width: widthPt, height: heightPt)
                return copy
            }
            rep.size = NSSize(width: widthPt, height: heightPt)

            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                ctx.imageInterpolation = .high
                source.draw(
                    in: NSRect(x: 0, y: 0, width: widthPt, height: heightPt),
                    from: .zero,
                    operation: .copy,
                    fraction: 1.0
                )
            }
            NSGraphicsContext.restoreGraphicsState()

            let output = NSImage(size: NSSize(width: widthPt, height: heightPt))
            output.addRepresentation(rep)
            return output
        }
    }

    /// Renders a crisp antialiased circular status dot image (cached as a tiny `@2x` bitmap).
    public static func statusDotImage(color: NSColor, diameter: CGFloat = 8) -> NSImage {
        let safeDiameter = max(4, diameter)
        let resolvedRGB = color.usingColorSpace(.sRGB)
        let colorKey: String
        if let c = resolvedRGB {
            colorKey = String(
                format: "%.2f_%.2f_%.2f_%.2f_%.1f",
                c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent, safeDiameter
            )
        } else {
            colorKey = "\(color.description)_\(safeDiameter)"
        }
        if let cached = statusDotCache[colorKey] {
            return cached
        }

        let canvasSide = max(12, safeDiameter + 4)
        let size = NSSize(width: canvasSide, height: canvasSide)
        let pixels = max(1, Int((canvasSide * 2.0).rounded()))
        let rasterized: NSImage = autoreleasepool {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixels,
                pixelsHigh: pixels,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                let fallback = NSImage(size: size)
                fallback.isTemplate = false
                return fallback
            }
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                let inset = (canvasSide - safeDiameter) / 2.0
                let circleRect = NSRect(x: inset, y: inset, width: safeDiameter, height: safeDiameter)
                color.setFill()
                NSBezierPath(ovalIn: circleRect).fill()
            }
            NSGraphicsContext.restoreGraphicsState()

            let output = NSImage(size: size)
            output.addRepresentation(rep)
            output.isTemplate = false
            return output
        }
        if statusDotCache.count >= maxStatusDotCacheEntries {
            statusDotCache.removeAll(keepingCapacity: false)
        }
        statusDotCache[colorKey] = rasterized
        return rasterized
    }

    /// Loads the template menu bar icon directly from the compact `MenuBarIcon@2x.png` / `MenuBarIcon.png`
    /// bundle resource first (avoiding mapping the 1.78 MB `Assets.car` / CoreUI asset catalog at startup),
    /// falling back to `Bundle.main.image(forResource:)` or an SF Symbol.
    public static func menuBarIconImage() -> NSImage {
        for candidate in ["MenuBarIcon@2x", "MenuBarIcon"] {
            if let url = Bundle.main.url(forResource: candidate, withExtension: "png") {
                let image: NSImage? = autoreleasepool {
                    guard let data = try? Data(contentsOf: url),
                          let rep = NSBitmapImageRep(data: data) else {
                        return nil
                    }
                    let targetSize = NSSize(width: 18, height: 18)
                    rep.size = targetSize
                    let img = NSImage(size: targetSize)
                    img.addRepresentation(rep)
                    img.isTemplate = true
                    return img
                }
                if let image {
                    return image
                }
            }
        }

        if let named = Bundle.main.image(forResource: NSImage.Name("MenuBarIcon")) {
            let copy = named.copy() as? NSImage ?? named
            copy.size = NSSize(width: 18, height: 18)
            copy.isTemplate = true
            return copy
        }

        if let symbol = NSImage(
            systemSymbolName: "folder.badge.gearshape",
            accessibilityDescription: "FOS"
        ) {
            let configured = symbol.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            ) ?? symbol
            configured.isTemplate = true
            return configured
        }

        let fallback = NSImage(size: NSSize(width: 18, height: 18))
        fallback.isTemplate = true
        return fallback
    }

    /// Loads the application icon for the Preferences About view, rasterized down to `128×128@2x`
    /// (~256 KB) inside an `autoreleasepool` so `1024×1024` `icns` bitmaps (~4 MB) are never retained.
    public static func appIconImage() -> NSImage {
        let targetSize = NSSize(width: 128, height: 128)
        return autoreleasepool {
            if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
               let loaded = NSImage(contentsOf: icnsURL) {
                return rasterizedImage(from: loaded, size: targetSize, scale: 2.0)
            }
            if let named = Bundle.main.image(forResource: NSImage.Name("AppIcon")) {
                return rasterizedImage(from: named, size: targetSize, scale: 2.0)
            }
            if let appIcon = NSApp?.applicationIconImage, appIcon.size.width > 0 {
                return rasterizedImage(from: appIcon, size: targetSize, scale: 2.0)
            }
            return NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "FOS")
                ?? NSImage(size: NSSize(width: 64, height: 64))
        }
    }

    /// Returns an SF Symbol configured cleanly for small UI controls.
    public static func symbolImage(
        _ name: String,
        pointSize: CGFloat,
        weight: NSFont.Weight = .medium,
        tintColor: NSColor? = nil
    ) -> NSImage? {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            return nil
        }
        var config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        if let tintColor {
            config = config.applying(NSImage.SymbolConfiguration(hierarchicalColor: tintColor))
        }
        let configured = image.withSymbolConfiguration(config) ?? image
        if tintColor == nil {
            configured.isTemplate = true
        }
        return configured
    }

    /// Resolves the app icon for a file manager if installed on disk (rasterized to exact `@2x` pixels),
    /// otherwise a tinted SF Symbol fallback.
    public static func fileManagerIcon(for kind: FileManagerKind, size: NSSize = NSSize(width: 28, height: 28)) -> NSImage {
        for bundleID in kind.bundleIdentifiers {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return autoreleasepool {
                    let icon = NSWorkspace.shared.icon(forFile: appURL.path(percentEncoded: false))
                    return rasterizedImage(from: icon, size: size, scale: 2.0)
                }
            }
        }
        if let symbol = symbolImage(
            kind.sfSymbolName,
            pointSize: size.width * 0.62,
            weight: .semibold,
            tintColor: sourceAccentColor(for: kind)
        ) {
            return symbol
        }
        return NSImage(size: size)
    }

    /// Real application icon for a file manager source (Finder / Bloom / QSpace) at `side` points, or a
    /// tidy generated app-icon-style squircle when the app is not installed. Virtual sources
    /// (`.favorite`, `.recent`) return a small SF Symbol glyph. Results are cached.
    public static func sourceAppIcon(for kind: FileManagerKind, side: CGFloat = Metrics.sourceAppIconSize) -> NSImage {
        AppIconCache.shared.sourceIcon(for: kind, side: side)
    }

    /// Icon of the application hosting an Open/Save dialog (resolved from its bundle ID, then PID).
    public static func hostAppIcon(for dialog: OpenSaveDialogInfo, side: CGFloat = Metrics.footerContextIconSize) -> NSImage? {
        AppIconCache.shared.hostIcon(bundleID: dialog.appBundleID, pid: dialog.hostAppPID ?? dialog.pid, side: side)
    }

    /// Opens macOS System Settings directly to Privacy & Security -> Accessibility.
    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Opens macOS System Settings directly to Privacy & Security -> Automation.
    public static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - App Icon Cache

/// Compact MainActor cache for file-manager source icons and dialog host-app icons.
/// Every icon is rasterized immediately to exact `@2x` pixel dimensions (4–9 KB) so multi-rep
/// `1024×1024` `NSWorkspace` bitmaps (4 MB each) are never held in memory.
@MainActor
public final class AppIconCache {
    public static let shared = AppIconCache()

    public let maxSourceEntries = 16
    public let maxHostEntries = 16

    private var sourceCache: [String: NSImage] = [:]
    private var sourceKeyOrder: [String] = []
    private var hostCache: [String: NSImage] = [:]
    private var hostKeyOrder: [String] = []

    public var cachedCount: Int {
        sourceCache.count + hostCache.count
    }

    public init() {}

    public func sourceIcon(for kind: FileManagerKind, side: CGFloat) -> NSImage {
        let key = "\(kind.rawValue)@\(Int((side * 2).rounded()))"
        if let cached = sourceCache[key] { return cached }

        let size = NSSize(width: side, height: side)
        let image: NSImage = autoreleasepool {
            for bundleID in kind.bundleIdentifiers {
                if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                    let icon = NSWorkspace.shared.icon(forFile: appURL.path(percentEncoded: false))
                    return FOSTheme.rasterizedImage(from: icon, size: size, scale: 2.0)
                }
            }
            return FOSTheme.rasterizedImage(
                from: Self.generatedSourceIcon(for: kind, side: side),
                size: size,
                scale: 2.0
            )
        }

        if sourceCache.count >= maxSourceEntries, let oldest = sourceKeyOrder.first {
            sourceKeyOrder.removeFirst()
            sourceCache.removeValue(forKey: oldest)
        }
        sourceKeyOrder.append(key)
        sourceCache[key] = image
        return image
    }

    public func hostIcon(bundleID: String?, pid: pid_t, side: CGFloat) -> NSImage? {
        let key = "\(bundleID ?? "pid:\(pid)")@\(Int((side * 2).rounded()))"
        if let cached = hostCache[key] { return cached }

        let size = NSSize(width: side, height: side)
        let rasterized: NSImage? = autoreleasepool {
            var icon: NSImage?
            if let bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                icon = NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
            } else if pid > 0, let app = NSRunningApplication(processIdentifier: pid) {
                icon = app.icon
            }
            guard let base = icon else { return nil }
            return FOSTheme.rasterizedImage(from: base, size: size, scale: 2.0)
        }
        guard let image = rasterized else { return nil }

        if hostCache.count >= maxHostEntries, let oldest = hostKeyOrder.first {
            hostKeyOrder.removeFirst()
            hostCache.removeValue(forKey: oldest)
        }
        hostKeyOrder.append(key)
        hostCache[key] = image
        return image
    }

    public func clear() {
        sourceCache.removeAll(keepingCapacity: false)
        sourceKeyOrder.removeAll(keepingCapacity: false)
        hostCache.removeAll(keepingCapacity: false)
        hostKeyOrder.removeAll(keepingCapacity: false)
    }

    /// App-icon-style continuous squircle (accent gradient + white glyph) for sources whose app is not
    /// installed, and quiet glyphs for virtual sources.
    private static func generatedSourceIcon(for kind: FileManagerKind, side: CGFloat) -> NSImage {
        let accent = kind.badgeColor
        let symbolName = kind.sfSymbolName
        let isVirtual = !kind.isExternalFileManager
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            if isVirtual {
                guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(
                        NSImage.SymbolConfiguration(pointSize: side * 0.66, weight: .semibold)
                            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .secondaryLabelColor))
                    ) else { return true }
                let glyphSize = symbol.size
                symbol.draw(in: NSRect(
                    x: rect.midX - glyphSize.width / 2,
                    y: rect.midY - glyphSize.height / 2,
                    width: glyphSize.width,
                    height: glyphSize.height
                ))
                return true
            }

            // Mirror macOS app-icon proportions: ~10% transparent margin, continuous corners.
            let body = rect.insetBy(dx: side * 0.09, dy: side * 0.09)
            let radius = body.width * 0.225
            let path = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
            let top = accent.blended(withFraction: 0.18, of: .white) ?? accent
            let bottom = accent.blended(withFraction: 0.12, of: .black) ?? accent
            NSGradient(starting: top, ending: bottom)?.draw(in: path, angle: -90)

            if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: body.width * 0.52, weight: .bold)
                        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
                ) {
                let glyphSize = symbol.size
                symbol.draw(in: NSRect(
                    x: body.midX - glyphSize.width / 2,
                    y: body.midY - glyphSize.height / 2,
                    width: glyphSize.width,
                    height: glyphSize.height
                ))
            }
            return true
        }
        return image
    }
}

// MARK: - Folder Icon Cache

/// Tightly-capped, rasterized MainActor icon cache for `NSWorkspace.shared.icon(forFile:)`.
/// Rasterizes each icon down to exact `@2x` dimensions (4–9 KB) inside `autoreleasepool` and
/// caps storage at `maxEntries = 24` (~216 KB worst-case) with FIFO eviction and idle purge.
@MainActor
public final class FolderIconCache {
    public static let shared = FolderIconCache()

    private struct CacheKey: Hashable {
        let path: String
        let width: Int
        let height: Int
    }

    private var cache: [CacheKey: NSImage] = [:]
    private var keyOrder: [CacheKey] = []
    private var genericCache: [Int: NSImage] = [:]
    public let maxEntries = 24
    private let defaultIconSize = NSSize(width: FOSTheme.Metrics.folderIconSize, height: FOSTheme.Metrics.folderIconSize)

    public var cachedCount: Int {
        cache.count
    }

    public init() {}

    /// Returns a cached rasterized `@2x` icon for the given POSIX directory path (default `26×26pt`).
    /// Falls back safely to the generic macOS folder icon if the path does not exist on disk.
    public func icon(forPath path: String, size: NSSize? = nil) -> NSImage {
        let targetSize = size ?? defaultIconSize
        let key = CacheKey(
            path: path,
            width: max(1, Int(targetSize.width.rounded())),
            height: max(1, Int(targetSize.height.rounded()))
        )

        if let cached = cache[key] {
            return cached
        }

        let resolved: NSImage = autoreleasepool {
            if FileManager.default.fileExists(atPath: path) {
                let raw = NSWorkspace.shared.icon(forFile: path)
                return FOSTheme.rasterizedImage(from: raw, size: targetSize, scale: 2.0)
            } else {
                return genericFolderIcon(size: targetSize)
            }
        }

        if cache.count >= maxEntries, let oldest = keyOrder.first {
            keyOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        keyOrder.append(key)
        cache[key] = resolved
        return resolved
    }

    public func clear() {
        cache.removeAll(keepingCapacity: false)
        keyOrder.removeAll(keepingCapacity: false)
        genericCache.removeAll(keepingCapacity: false)
    }

    private func genericFolderIcon(size: NSSize) -> NSImage {
        let sideKey = max(1, Int(size.width.rounded())) * 1000 + max(1, Int(size.height.rounded()))
        if let existing = genericCache[sideKey] {
            return existing
        }
        let icon = autoreleasepool {
            let raw = NSWorkspace.shared.icon(for: .folder)
            return FOSTheme.rasterizedImage(from: raw, size: size, scale: 2.0)
        }
        if genericCache.count >= 8 {
            genericCache.removeAll(keepingCapacity: false)
        }
        genericCache[sideKey] = icon
        return icon
    }
}
