import AppKit
import CoreText
import Foundation
import ImageIO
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
        // Floating-bar typography consolidates CJK system font weights strictly to `.regular` and
        // `.semibold` so CoreText never dirties extra ~1 MB per-weight PingFangSC tables (`.light`/`.medium`).
        public static let searchInput = NSFont.systemFont(ofSize: 18, weight: .regular)
        public static let rowTitle = NSFont.systemFont(ofSize: 13, weight: .regular)
        public static let rowTitleHighlight = NSFont.systemFont(ofSize: 13, weight: .semibold)
        public static let rowPath = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        public static let rowPathHighlight = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        public static let quietSegment = NSFont.systemFont(ofSize: 12, weight: .regular)
        public static let quietSegmentSelected = NSFont.systemFont(ofSize: 12, weight: .semibold)
        public static let quietCaption = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        public static let pillLabel = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        public static let badge = NSFont.systemFont(ofSize: 10, weight: .semibold)
        public static let keycap = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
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
    public static let shortcutHintFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    public static let countBadgeFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
    public static let footerHintFont = Typography.footerHint
    public static let keycapFont = Typography.keycap
    public static let sectionHeaderFont = Typography.sectionHeader
    public static let settingsTitleFont = Typography.settingsTitle
    public static let settingsSubtitleFont = Typography.settingsSubtitle
    public static let monoSmallFont = Typography.monoSmall
    public static let aboutTitleFont = Typography.aboutTitle

    /// Pure CoreText single-line text width measurement (`CTLineCreateWithAttributedString` +
    /// `CTLineGetTypographicBounds`). Avoids `(str as NSString).size(withAttributes:)`, which
    /// pulls in `UIFoundation` `NSStringDrawing` / `NSLayoutManager` / `NSATSTypesetter` (~1.5 MB).
    public static func measureTextWidth(_ text: String, font: NSFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let attrs = [kCTFontAttributeName: font as CTFont] as CFDictionary
        guard let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs) else {
            return 0
        }
        let line = CTLineCreateWithAttributedString(attrStr)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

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

    /// Evicts cached status dot bitmaps and vector glyph caches when idle or sleeping.
    public static func clearStatusDotCache() {
        statusDotCache.removeAll(keepingCapacity: false)
        FOSVectorGlyph.clearCache()
    }

    /// Thread-safe, pure-CoreGraphics rasterizer converting any `NSImage` (including multi-rep
    /// `NSWorkspace` icons up to 1024×1024) into a compact `@2x` `CGImage` (`Sendable`) inside an
    /// `autoreleasepool` without touching `NSGraphicsContext.current`.
    nonisolated public static func rasterizedCGImage(
        from source: NSImage,
        size: NSSize,
        scale: CGFloat = 2.0
    ) -> CGImage? {
        let widthPt = max(1, ceil(size.width))
        let heightPt = max(1, ceil(size.height))
        let effectiveScale = max(1.0, min(scale, 2.0))
        let pixelsWide = max(1, Int((widthPt * effectiveScale).rounded()))
        let pixelsHigh = max(1, Int((heightPt * effectiveScale).rounded()))

        return autoreleasepool {
            var proposedRect = NSRect(x: 0, y: 0, width: widthPt, height: heightPt)
            let hints: [NSImageRep.HintKey: Any] = [.ctm: AffineTransform(scale: effectiveScale)]
            guard let sourceCG = source.cgImage(forProposedRect: &proposedRect, context: nil, hints: hints) else {
                return nil
            }
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let ctx = CGContext(
                data: nil,
                width: pixelsWide,
                height: pixelsHigh,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return sourceCG
            }
            ctx.interpolationQuality = .high
            ctx.draw(sourceCG, in: CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh))
            return ctx.makeImage()
        }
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

// MARK: - Pure CoreGraphics Vector Glyphs (Zero SF Symbols / Zero CoreSVG / Zero CoreGlyphs)

/// Crisp, Retina-rendered (`@2x`) pure-CoreGraphics vector glyphs used exclusively throughout the
/// in-process floating quick-jump bar so `CoreSVG` and `CoreGlyphs` (~1–1.5 MB dirty + ~7 MB mapped)
/// are NEVER loaded into the resident `FOS` daemon.
@MainActor
public enum FOSVectorGlyph: String, Hashable, CaseIterable, Sendable {
    case magnifyingGlass
    case xmarkCircleFill
    case refreshArrows
    case gear
    case starOutline
    case starFilled
    case lockShield
    case warningTriangle
    case arrowForwardCircle
    case filterCircle
    case folderOutline
    case clock

    private struct RenderKey: Hashable {
        let glyph: FOSVectorGlyph
        let sizePx: Int
        let rgba: UInt32
    }

    private static var cgCache: [RenderKey: CGImage] = [:]
    private static var nsCache: [RenderKey: NSImage] = [:]
    private static var placeholderFolderCache: [Int: CGImage] = [:]
    private static var placeholderMonogramCache: [String: CGImage] = [:]
    private static let maxGlyphCacheEntries = 64

    /// Maps legacy SF Symbol names used by floating bar components to their zero-CoreSVG equivalents.
    public static func fromSymbolName(_ name: String) -> FOSVectorGlyph? {
        switch name {
        case "magnifyingglass": return .magnifyingGlass
        case "xmark.circle.fill": return .xmarkCircleFill
        case "arrow.clockwise": return .refreshArrows
        case "gearshape": return .gear
        case "star": return .starOutline
        case "star.fill": return .starFilled
        case "lock.shield.fill": return .lockShield
        case "exclamationmark.triangle.fill": return .warningTriangle
        case "arrow.forward.circle.fill": return .arrowForwardCircle
        case "line.3.horizontal.decrease.circle": return .filterCircle
        case "folder": return .folderOutline
        case "clock", "clock.arrow.circlepath": return .clock
        default: return nil
        }
    }

    public static func clearCache() {
        cgCache.removeAll(keepingCapacity: false)
        nsCache.removeAll(keepingCapacity: false)
        placeholderFolderCache.removeAll(keepingCapacity: false)
        placeholderMonogramCache.removeAll(keepingCapacity: false)
    }

    /// Renders (or returns cached) a crisp `@2x` `CGImage` for this glyph tinted with `tintColor`.
    public func cgImage(size: CGFloat, tintColor: NSColor) -> CGImage? {
        let sidePt = max(8, ceil(size))
        let pixels = max(16, Int((sidePt * 2.0).rounded()))
        let resolved = tintColor.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
        let r = UInt32(max(0, min(255, Int((resolved.redComponent * 255).rounded()))))
        let g = UInt32(max(0, min(255, Int((resolved.greenComponent * 255).rounded()))))
        let b = UInt32(max(0, min(255, Int((resolved.blueComponent * 255).rounded()))))
        let a = UInt32(max(0, min(255, Int((resolved.alphaComponent * 255).rounded()))))
        let rgba = (r << 24) | (g << 16) | (b << 8) | a
        let key = RenderKey(glyph: self, sizePx: pixels, rgba: rgba)

        if let cached = Self.cgCache[key] {
            return cached
        }

        let cgColor = CGColor(
            srgbRed: resolved.redComponent,
            green: resolved.greenComponent,
            blue: resolved.blueComponent,
            alpha: resolved.alphaComponent
        )
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Normalize into a 24×24 top-left coordinate canvas for crisp vector math.
        ctx.translateBy(x: 0, y: CGFloat(pixels))
        ctx.scaleBy(x: CGFloat(pixels) / 24.0, y: -CGFloat(pixels) / 24.0)
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        draw(in: ctx, tint: cgColor)

        guard let image = ctx.makeImage() else { return nil }
        if Self.cgCache.count >= Self.maxGlyphCacheEntries {
            Self.cgCache.removeAll(keepingCapacity: false)
            Self.nsCache.removeAll(keepingCapacity: false)
        }
        Self.cgCache[key] = image
        return image
    }

    /// Renders (or returns cached) a crisp `@2x` `NSImage` backed by a single `NSBitmapImageRep`.
    public func nsImage(size: CGFloat, tintColor: NSColor) -> NSImage {
        let sidePt = max(8, ceil(size))
        let pixels = max(16, Int((sidePt * 2.0).rounded()))
        let resolved = tintColor.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
        let r = UInt32(max(0, min(255, Int((resolved.redComponent * 255).rounded()))))
        let g = UInt32(max(0, min(255, Int((resolved.greenComponent * 255).rounded()))))
        let b = UInt32(max(0, min(255, Int((resolved.blueComponent * 255).rounded()))))
        let a = UInt32(max(0, min(255, Int((resolved.alphaComponent * 255).rounded()))))
        let key = RenderKey(glyph: self, sizePx: pixels, rgba: (r << 24) | (g << 16) | (b << 8) | a)

        if let cached = Self.nsCache[key] {
            return cached
        }

        let targetSize = NSSize(width: sidePt, height: sidePt)
        let img = NSImage(size: targetSize)
        if let cg = cgImage(size: sidePt, tintColor: tintColor) {
            let rep = NSBitmapImageRep(cgImage: cg)
            rep.size = targetSize
            img.addRepresentation(rep)
        }
        Self.nsCache[key] = img
        return img
    }

    /// Pre-baked macOS-style generic folder `@2x` `CGImage` (`~9 KB` at `24×24pt`), rendered purely
    /// via CoreGraphics with zero IconServices / `NSWorkspace` XPC latency.
    public static func genericFolderCGImage(size: CGFloat = FOSTheme.Metrics.rowFolderIconSize) -> CGImage? {
        folderCGImage(variant: .generic, size: size)
    }

    public enum FolderVariant: Int, Hashable, Sendable {
        case generic
        case home
        case desktop
        case documents
        case downloads
        case applications
        case code
        case pictures
        case music
        case movies

        public nonisolated static func classify(path: String) -> FolderVariant {
            let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
            let home = NSHomeDirectory()
            if trimmed == home { return .home }
            if trimmed == "/Applications" || trimmed == "\(home)/Applications" { return .applications }
            if trimmed == "\(home)/Desktop" { return .desktop }
            if trimmed == "\(home)/Documents" { return .documents }
            if trimmed == "\(home)/Downloads" { return .downloads }
            if trimmed == "\(home)/Pictures" { return .pictures }
            if trimmed == "\(home)/Music" { return .music }
            if trimmed == "\(home)/Movies" { return .movies }
            let last = (trimmed as NSString).lastPathComponent.lowercased()
            if last == "code" || last == "developer" || last == "projects" || last == "repos" || last == "src" {
                return .code
            }
            return .generic
        }
    }

    /// Pure CoreGraphics macOS-style blue folder icon with subtle category emblems (Home, Desktop,
    /// Documents, Downloads, Applications, Code, Media) — 0 ms, ~9 KB at `@2x`, zero IconServices.
    public static func folderCGImage(forPath path: String, size: CGFloat = FOSTheme.Metrics.rowFolderIconSize) -> CGImage? {
        folderCGImage(variant: FolderVariant.classify(path: path), size: size)
    }

    public static func folderCGImage(variant: FolderVariant, size: CGFloat = FOSTheme.Metrics.rowFolderIconSize) -> CGImage? {
        let sidePt = max(12, ceil(size))
        let pixels = max(24, Int((sidePt * 2.0).rounded()))
        let key = pixels * 32 + variant.rawValue
        if let cached = placeholderFolderCache[key] {
            return cached
        }
        guard let image = renderFolderCGImage(variant: variant, pixels: pixels) else {
            return nil
        }
        if placeholderFolderCache.count >= 24 {
            placeholderFolderCache.removeAll(keepingCapacity: false)
        }
        placeholderFolderCache[key] = image
        return image
    }

    nonisolated static func renderFolderCGImage(variant: FolderVariant, pixels: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.scaleBy(x: CGFloat(pixels) / 24.0, y: CGFloat(pixels) / 24.0)
        ctx.setShouldAntialias(true)

        // Back folder tab (y-up in CoreGraphics)
        let backPath = CGMutablePath()
        backPath.move(to: CGPoint(x: 2.0, y: 17.5))
        backPath.addLine(to: CGPoint(x: 2.0, y: 19.2))
        backPath.addQuadCurve(to: CGPoint(x: 3.8, y: 21.0), control: CGPoint(x: 2.0, y: 21.0))
        backPath.addLine(to: CGPoint(x: 8.6, y: 21.0))
        backPath.addQuadCurve(to: CGPoint(x: 10.3, y: 20.1), control: CGPoint(x: 9.6, y: 21.0))
        backPath.addLine(to: CGPoint(x: 11.4, y: 18.8))
        backPath.addLine(to: CGPoint(x: 20.2, y: 18.8))
        backPath.addQuadCurve(to: CGPoint(x: 22.0, y: 17.0), control: CGPoint(x: 22.0, y: 18.8))
        backPath.addLine(to: CGPoint(x: 22.0, y: 14.0))
        backPath.addLine(to: CGPoint(x: 2.0, y: 14.0))
        backPath.closeSubpath()
        ctx.setFillColor(CGColor(srgbRed: 0.25, green: 0.63, blue: 0.94, alpha: 1.0))
        ctx.addPath(backPath)
        ctx.fillPath()

        // Front rounded folder body with subtle vertical gradient
        let bodyRect = CGRect(x: 1.8, y: 3.0, width: 20.4, height: 14.2)
        let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: 2.6, cornerHeight: 2.6, transform: nil)
        ctx.saveGState()
        ctx.addPath(bodyPath)
        ctx.clip()
        let colors = [
            CGColor(srgbRed: 0.43, green: 0.78, blue: 0.99, alpha: 1.0),
            CGColor(srgbRed: 0.24, green: 0.65, blue: 0.96, alpha: 1.0)
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 12, y: bodyRect.maxY),
                end: CGPoint(x: 12, y: bodyRect.minY),
                options: []
            )
        }
        // Subtle top inner sheen
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.35))
        ctx.setLineWidth(0.75)
        ctx.move(to: CGPoint(x: 3.5, y: bodyRect.maxY - 0.5))
        ctx.addLine(to: CGPoint(x: 20.5, y: bodyRect.maxY - 0.5))
        ctx.strokePath()

        // Subtle embossed inner macOS folder emblem (y-up coords, body center at (12, 10.1))
        if variant != .generic {
            let emblemColor = CGColor(srgbRed: 0.08, green: 0.38, blue: 0.68, alpha: 0.48)
            ctx.setStrokeColor(emblemColor)
            ctx.setFillColor(emblemColor)
            ctx.setLineWidth(1.25)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            switch variant {
            case .generic:
                break
            case .home:
                ctx.move(to: CGPoint(x: 8.6, y: 9.8))
                ctx.addLine(to: CGPoint(x: 12.0, y: 12.9))
                ctx.addLine(to: CGPoint(x: 15.4, y: 9.8))
                ctx.strokePath()
                ctx.stroke(CGRect(x: 9.7, y: 7.2, width: 4.6, height: 3.3))
            case .desktop:
                ctx.stroke(CGRect(x: 8.4, y: 8.4, width: 7.2, height: 4.5))
                ctx.move(to: CGPoint(x: 10.4, y: 7.2))
                ctx.addLine(to: CGPoint(x: 13.6, y: 7.2))
                ctx.strokePath()
            case .documents:
                ctx.stroke(CGRect(x: 9.3, y: 7.2, width: 5.4, height: 6.0))
                ctx.move(to: CGPoint(x: 10.6, y: 11.2))
                ctx.addLine(to: CGPoint(x: 13.4, y: 11.2))
                ctx.move(to: CGPoint(x: 10.6, y: 9.3))
                ctx.addLine(to: CGPoint(x: 13.4, y: 9.3))
                ctx.strokePath()
            case .downloads:
                ctx.strokeEllipse(in: CGRect(x: 8.5, y: 6.7, width: 7.0, height: 7.0))
                ctx.move(to: CGPoint(x: 12.0, y: 12.0))
                ctx.addLine(to: CGPoint(x: 12.0, y: 8.4))
                ctx.move(to: CGPoint(x: 10.4, y: 9.8))
                ctx.addLine(to: CGPoint(x: 12.0, y: 8.2))
                ctx.addLine(to: CGPoint(x: 13.6, y: 9.8))
                ctx.strokePath()
            case .applications:
                ctx.move(to: CGPoint(x: 9.5, y: 7.5))
                ctx.addLine(to: CGPoint(x: 12.0, y: 12.7))
                ctx.addLine(to: CGPoint(x: 14.5, y: 7.5))
                ctx.move(to: CGPoint(x: 9.6, y: 9.2))
                ctx.addLine(to: CGPoint(x: 14.4, y: 9.2))
                ctx.strokePath()
            case .code:
                ctx.move(to: CGPoint(x: 10.2, y: 12.0))
                ctx.addLine(to: CGPoint(x: 8.4, y: 10.1))
                ctx.addLine(to: CGPoint(x: 10.2, y: 8.2))
                ctx.move(to: CGPoint(x: 13.8, y: 12.0))
                ctx.addLine(to: CGPoint(x: 15.6, y: 10.1))
                ctx.addLine(to: CGPoint(x: 13.8, y: 8.2))
                ctx.strokePath()
            case .pictures:
                ctx.stroke(CGRect(x: 8.6, y: 7.4, width: 6.8, height: 5.4))
                ctx.fillEllipse(in: CGRect(x: 10.1, y: 10.7, width: 1.4, height: 1.4))
            case .music:
                ctx.move(to: CGPoint(x: 11.2, y: 8.2))
                ctx.addLine(to: CGPoint(x: 11.2, y: 12.4))
                ctx.addLine(to: CGPoint(x: 14.4, y: 13.0))
                ctx.addLine(to: CGPoint(x: 14.4, y: 8.9))
                ctx.strokePath()
                ctx.fillEllipse(in: CGRect(x: 9.6, y: 7.1, width: 2.0, height: 1.8))
                ctx.fillEllipse(in: CGRect(x: 12.8, y: 7.8, width: 2.0, height: 1.8))
            case .movies:
                ctx.stroke(CGRect(x: 8.5, y: 7.5, width: 7.0, height: 5.2))
                ctx.move(to: CGPoint(x: 11.1, y: 11.4))
                ctx.addLine(to: CGPoint(x: 13.7, y: 10.1))
                ctx.addLine(to: CGPoint(x: 11.1, y: 8.8))
                ctx.closePath()
                ctx.fillPath()
            }
        }
        ctx.restoreGState()

        // Subtle outer hairline
        ctx.setStrokeColor(CGColor(srgbRed: 0.14, green: 0.48, blue: 0.78, alpha: 0.35))
        ctx.setLineWidth(0.5)
        ctx.addPath(bodyPath)
        ctx.strokePath()

        return ctx.makeImage()
    }

    /// Pre-baked rounded squircle monogram badge (`CGImage`) for instant frame-0 host app context
    /// display before `AppIconCache` resolves the real app icon asynchronously.
    public static func monogramBadgeCGImage(appName: String?, size: CGFloat = FOSTheme.Metrics.footerContextIconSize) -> CGImage? {
        let sidePt = max(12, ceil(size))
        let pixels = max(24, Int((sidePt * 2.0).rounded()))
        let initial: String
        if let first = appName?.trimmingCharacters(in: .whitespacesAndNewlines).first {
            initial = String(first).uppercased()
        } else {
            initial = "A"
        }
        let cacheKey = "\(initial)@\(pixels)"
        if let cached = placeholderMonogramCache[cacheKey] {
            return cached
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let fullRect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        let inset = CGFloat(pixels) * 0.08
        let body = fullRect.insetBy(dx: inset, dy: inset)
        let radius = body.width * 0.24
        let path = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.setFillColor(CGColor(srgbRed: 0.46, green: 0.50, blue: 0.56, alpha: 0.85))
        ctx.addPath(path)
        ctx.fillPath()

        // Crisp subtle inner glyph dot/window motif (avoids CoreText font load just for placeholder)
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.9))
        let inner = body.insetBy(dx: body.width * 0.24, dy: body.height * 0.26)
        ctx.addPath(CGPath(roundedRect: inner, cornerWidth: inner.width * 0.16, cornerHeight: inner.width * 0.16, transform: nil))
        ctx.fillPath()

        guard let image = ctx.makeImage() else { return nil }
        if placeholderMonogramCache.count >= 16 {
            placeholderMonogramCache.removeAll(keepingCapacity: false)
        }
        placeholderMonogramCache[cacheKey] = image
        return image
    }

    // MARK: Vector Path Definitions (24×24 Top-Left Canvas)

    private func draw(in ctx: CGContext, tint: CGColor) {
        switch self {
        case .magnifyingGlass:
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(2.0)
            ctx.strokeEllipse(in: CGRect(x: 3.8, y: 3.8, width: 12.6, height: 12.6))
            ctx.move(to: CGPoint(x: 14.8, y: 14.8))
            ctx.addLine(to: CGPoint(x: 20.0, y: 20.0))
            ctx.strokePath()

        case .xmarkCircleFill:
            ctx.setFillColor(tint)
            ctx.fillEllipse(in: CGRect(x: 2.5, y: 2.5, width: 19.0, height: 19.0))
            ctx.setBlendMode(.clear)
            ctx.setLineWidth(2.1)
            ctx.move(to: CGPoint(x: 8.6, y: 8.6))
            ctx.addLine(to: CGPoint(x: 15.4, y: 15.4))
            ctx.move(to: CGPoint(x: 15.4, y: 8.6))
            ctx.addLine(to: CGPoint(x: 8.6, y: 15.4))
            ctx.strokePath()
            ctx.setBlendMode(.normal)

        case .refreshArrows:
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(2.0)
            // 300-degree clockwise arc
            ctx.addArc(
                center: CGPoint(x: 12.0, y: 12.0),
                radius: 7.4,
                startAngle: -CGFloat.pi * 0.35,
                endAngle: CGFloat.pi * 1.32,
                clockwise: false
            )
            ctx.strokePath()
            // Arrowhead at top-right tip of arc
            ctx.move(to: CGPoint(x: 15.4, y: 2.4))
            ctx.addLine(to: CGPoint(x: 16.0, y: 6.2))
            ctx.addLine(to: CGPoint(x: 12.1, y: 6.5))
            ctx.strokePath()

        case .gear:
            ctx.setStrokeColor(tint)
            ctx.setFillColor(tint)
            // 8 outer teeth around center (12, 12)
            for i in 0..<8 {
                let angle = CGFloat(i) * (.pi / 4.0)
                ctx.saveGState()
                ctx.translateBy(x: 12.0, y: 12.0)
                ctx.rotate(by: angle)
                let tooth = CGPath(
                    roundedRect: CGRect(x: -1.45, y: -9.8, width: 2.9, height: 3.4),
                    cornerWidth: 0.8,
                    cornerHeight: 0.8,
                    transform: nil
                )
                ctx.addPath(tooth)
                ctx.fillPath()
                ctx.restoreGState()
            }
            ctx.setLineWidth(2.4)
            ctx.strokeEllipse(in: CGRect(x: 5.7, y: 5.7, width: 12.6, height: 12.6))
            // Clean hollow center
            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: CGRect(x: 8.8, y: 8.8, width: 6.4, height: 6.4))
            ctx.setBlendMode(.normal)

        case .starOutline, .starFilled:
            let path = Self.makeStarPath(center: CGPoint(x: 12.0, y: 12.3), outerRadius: 9.0, innerRadius: 4.1)
            if self == .starFilled {
                ctx.setFillColor(tint)
                ctx.addPath(path)
                ctx.fillPath()
            } else {
                ctx.setStrokeColor(tint)
                ctx.setLineWidth(1.8)
                ctx.addPath(path)
                ctx.strokePath()
            }

        case .lockShield:
            // Shield body
            let shield = CGMutablePath()
            shield.move(to: CGPoint(x: 12.0, y: 2.2))
            shield.addLine(to: CGPoint(x: 20.2, y: 5.2))
            shield.addLine(to: CGPoint(x: 20.2, y: 11.4))
            shield.addCurve(to: CGPoint(x: 12.0, y: 21.8), control1: CGPoint(x: 20.2, y: 16.6), control2: CGPoint(x: 16.4, y: 20.0))
            shield.addCurve(to: CGPoint(x: 3.8, y: 11.4), control1: CGPoint(x: 7.6, y: 20.0), control2: CGPoint(x: 3.8, y: 16.6))
            shield.addLine(to: CGPoint(x: 3.8, y: 5.2))
            shield.closeSubpath()
            ctx.setFillColor(tint)
            ctx.addPath(shield)
            ctx.fillPath()
            // Keyhole cutout
            ctx.setBlendMode(.clear)
            ctx.addPath(CGPath(roundedRect: CGRect(x: 9.2, y: 11.2, width: 5.6, height: 4.8), cornerWidth: 1.1, cornerHeight: 1.1, transform: nil))
            ctx.fillPath()
            ctx.setLineWidth(1.6)
            ctx.addArc(center: CGPoint(x: 12.0, y: 10.6), radius: 1.8, startAngle: .pi, endAngle: 0, clockwise: false)
            ctx.strokePath()
            ctx.setBlendMode(.normal)

        case .warningTriangle:
            let tri = CGMutablePath()
            tri.move(to: CGPoint(x: 12.0, y: 3.0))
            tri.addLine(to: CGPoint(x: 21.4, y: 19.8))
            tri.addLine(to: CGPoint(x: 2.6, y: 19.8))
            tri.closeSubpath()
            ctx.setFillColor(tint)
            ctx.addPath(tri)
            ctx.fillPath()
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(2.0)
            ctx.addPath(tri)
            ctx.strokePath()
            // Exclamation cutout
            ctx.setBlendMode(.clear)
            ctx.setLineWidth(2.1)
            ctx.move(to: CGPoint(x: 12.0, y: 8.6))
            ctx.addLine(to: CGPoint(x: 12.0, y: 14.0))
            ctx.strokePath()
            ctx.fillEllipse(in: CGRect(x: 10.85, y: 16.1, width: 2.3, height: 2.3))
            ctx.setBlendMode(.normal)

        case .arrowForwardCircle:
            ctx.setFillColor(tint)
            ctx.fillEllipse(in: CGRect(x: 2.5, y: 2.5, width: 19.0, height: 19.0))
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            ctx.setLineWidth(2.1)
            ctx.move(to: CGPoint(x: 7.5, y: 12.0))
            ctx.addLine(to: CGPoint(x: 16.0, y: 12.0))
            ctx.move(to: CGPoint(x: 12.4, y: 8.2))
            ctx.addLine(to: CGPoint(x: 16.3, y: 12.0))
            ctx.addLine(to: CGPoint(x: 12.4, y: 15.8))
            ctx.strokePath()

        case .filterCircle:
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(1.8)
            ctx.strokeEllipse(in: CGRect(x: 2.8, y: 2.8, width: 18.4, height: 18.4))
            ctx.move(to: CGPoint(x: 7.2, y: 9.0))
            ctx.addLine(to: CGPoint(x: 16.8, y: 9.0))
            ctx.move(to: CGPoint(x: 8.8, y: 12.2))
            ctx.addLine(to: CGPoint(x: 15.2, y: 12.2))
            ctx.move(to: CGPoint(x: 10.5, y: 15.4))
            ctx.addLine(to: CGPoint(x: 13.5, y: 15.4))
            ctx.strokePath()

        case .folderOutline:
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(1.7)
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 3.0, y: 6.5))
            p.addLine(to: CGPoint(x: 9.2, y: 6.5))
            p.addLine(to: CGPoint(x: 11.2, y: 8.8))
            p.addLine(to: CGPoint(x: 20.5, y: 8.8))
            p.addQuadCurve(to: CGPoint(x: 21.5, y: 10.0), control: CGPoint(x: 21.5, y: 8.8))
            p.addLine(to: CGPoint(x: 21.5, y: 18.0))
            p.addQuadCurve(to: CGPoint(x: 20.0, y: 19.5), control: CGPoint(x: 21.5, y: 19.5))
            p.addLine(to: CGPoint(x: 4.0, y: 19.5))
            p.addQuadCurve(to: CGPoint(x: 2.5, y: 18.0), control: CGPoint(x: 2.5, y: 19.5))
            p.addLine(to: CGPoint(x: 2.5, y: 7.5))
            p.addQuadCurve(to: CGPoint(x: 3.0, y: 6.5), control: CGPoint(x: 2.5, y: 6.5))
            p.closeSubpath()
            ctx.addPath(p)
            ctx.strokePath()

        case .clock:
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(2.0)
            ctx.strokeEllipse(in: CGRect(x: 3.2, y: 3.2, width: 17.6, height: 17.6))
            ctx.move(to: CGPoint(x: 12.0, y: 7.4))
            ctx.addLine(to: CGPoint(x: 12.0, y: 12.2))
            ctx.addLine(to: CGPoint(x: 15.6, y: 14.2))
            ctx.strokePath()
        }
    }

    private static func makeStarPath(center: CGPoint, outerRadius: CGFloat, innerRadius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let points = 5
        for i in 0..<(points * 2) {
            let radius = (i % 2 == 0) ? outerRadius : innerRadius
            let angle = CGFloat(i) * (.pi / CGFloat(points)) - (.pi / 2.0)
            let pt = CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - App Icon Cache

/// Compact MainActor cache for file-manager source icons and dialog host-app icons.
/// Every icon is rasterized immediately to exact `@2x` pixel dimensions (4–9 KB) so multi-rep
/// `1024×1024` `NSWorkspace` bitmaps (4 MB each) are never held in memory.
///
/// Supports zero-blocking asynchronous resolution (`resolveSourceIconAsync`, `resolveHostIconAsync`)
/// backed by pure-CoreGraphics placeholders so the floating bar paints frame 0 in <0.5 ms with zero
/// synchronous `NSWorkspace` / IconServices XPC and zero SF Symbols (`CoreSVG`/`CoreGlyphs`).
@MainActor
public final class AppIconCache {
    public static let shared = AppIconCache()

    private static let iconLoaderQueue = DispatchQueue(
        label: "net.lesir.fos.appicon.loader",
        qos: .utility
    )

    public let maxSourceEntries = 16
    public let maxHostEntries = 16

    private var sourceCache: [String: NSImage] = [:]
    private var sourceCGCache: [String: CGImage] = [:]
    private var sourcePlaceholderCache: [String: CGImage] = [:]
    private var sourceKeyOrder: [String] = []
    private var inFlightSourceCompletions: [String: [@MainActor (CGImage) -> Void]] = [:]

    private var hostCache: [String: NSImage] = [:]
    private var hostCGCache: [String: CGImage] = [:]
    private var hostKeyOrder: [String] = []
    private var inFlightHostCompletions: [String: [@MainActor (CGImage?) -> Void]] = [:]

    public var cachedCount: Int {
        sourceKeyOrder.count + hostKeyOrder.count
    }

    public init() {}

    // MARK: Synchronous API (Retained for Preferences/StatusBar/Tests)

    public func sourceIcon(for kind: FileManagerKind, side: CGFloat) -> NSImage {
        let key = Self.sourceKey(kind: kind, side: side)
        if let cached = sourceCache[key] { return cached }

        let size = NSSize(width: side, height: side)
        let targetPx = max(24, Int((side * 2.0).rounded()))
        let resolvedCG: CGImage? = autoreleasepool {
            if let appURL = Self.resolveAppURL(bundleIDs: kind.bundleIdentifiers),
               let icnsCG = Self.loadSmallICNSCGImage(appURL: appURL, targetPixelSide: targetPx) {
                return icnsCG
            }
            return Self.generatedSourceCGImage(for: kind, side: side)
        }
        let image = resolvedCG.map { Self.nsImage(from: $0, size: size) } ?? NSImage(size: size)
        storeSourceImage(image, cgImage: resolvedCG, forKey: key)
        return image
    }

    public func hostIcon(bundleID: String?, pid: pid_t, side: CGFloat) -> NSImage? {
        let key = Self.hostKey(bundleID: bundleID, pid: pid, side: side)
        if let cached = hostCache[key] { return cached }

        let size = NSSize(width: side, height: side)
        let targetPx = max(24, Int((side * 2.0).rounded()))
        let resolvedCG: CGImage? = autoreleasepool {
            let bundleIDs = bundleID.map { [$0] } ?? []
            guard let appURL = Self.resolveAppURL(bundleIDs: bundleIDs, pid: pid) else { return nil }
            return Self.loadSmallICNSCGImage(appURL: appURL, targetPixelSide: targetPx)
        }
        guard let cg = resolvedCG else { return nil }
        let image = Self.nsImage(from: cg, size: size)
        storeHostImage(image, cgImage: cg, forKey: key)
        return image
    }

    // MARK: Zero-Blocking Async CGImage API (Used by Ultra-Lean Floating Bar)

    public func cachedSourceIconCGImage(for kind: FileManagerKind, side: CGFloat) -> CGImage? {
        let key = Self.sourceKey(kind: kind, side: side)
        if let cg = sourceCGCache[key] {
            return cg
        }
        if !kind.isExternalFileManager {
            return placeholderSourceIconCGImage(for: kind, side: side)
        }
        return nil
    }

    /// Instant pure-CoreGraphics placeholder for any `FileManagerKind` (0 ms, zero IconServices / SF Symbols).
    public func placeholderSourceIconCGImage(for kind: FileManagerKind, side: CGFloat) -> CGImage? {
        let key = Self.sourceKey(kind: kind, side: side)
        if let cached = sourcePlaceholderCache[key] {
            return cached
        }
        let generated = Self.generatedSourceCGImage(for: kind, side: side)
        if let generated {
            sourcePlaceholderCache[key] = generated
        }
        return generated
    }

    /// Resolves the real installed app icon for `kind` on a background utility queue inside an
    /// `autoreleasepool` and delivers a `@2x` `CGImage` on `@MainActor`.
    public func resolveSourceIconAsync(
        for kind: FileManagerKind,
        side: CGFloat,
        completion: @escaping @MainActor (CGImage) -> Void
    ) {
        let key = Self.sourceKey(kind: kind, side: side)
        if let cached = sourceCGCache[key] {
            completion(cached)
            return
        }
        if !kind.isExternalFileManager {
            if let placeholder = placeholderSourceIconCGImage(for: kind, side: side) {
                completion(placeholder)
            }
            return
        }

        if inFlightSourceCompletions[key] != nil {
            inFlightSourceCompletions[key]?.append(completion)
            return
        }
        inFlightSourceCompletions[key] = [completion]

        let bundleIDs = kind.bundleIdentifiers
        let fallbackCG = placeholderSourceIconCGImage(for: kind, side: side)
        let targetPx = max(24, Int((side * 2.0).rounded()))

        Self.iconLoaderQueue.async { [weak self] in
            let resolvedCG: CGImage? = autoreleasepool {
                if let appURL = Self.resolveAppURL(bundleIDs: bundleIDs),
                   let icnsCG = Self.loadSmallICNSCGImage(appURL: appURL, targetPixelSide: targetPx) {
                    return icnsCG
                }
                return fallbackCG
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                let waiters = self.inFlightSourceCompletions.removeValue(forKey: key) ?? []
                guard let cg = resolvedCG ?? fallbackCG else { return }
                self.storeSourceCGImage(cg, forKey: key)
                for waiter in waiters {
                    waiter(cg)
                }
            }
        }
    }

    /// Pre-warms real Finder/Bloom/QSpace `16×16@2x` icons off the main thread (~12 KB total)
    /// so the very first dialog open displays real file-manager icons instantaneously.
    public func prewarmFileManagerIconsAsync(side: CGFloat = FOSTheme.Metrics.sourceAppIconSize) {
        for kind in FileManagerKind.fileManagerApps {
            resolveSourceIconAsync(for: kind, side: side) { _ in }
        }
    }

    public func cachedHostIconCGImage(bundleID: String?, pid: pid_t, side: CGFloat) -> CGImage? {
        hostCGCache[Self.hostKey(bundleID: bundleID, pid: pid, side: side)]
    }

    public func placeholderHostIconCGImage(appName: String?, side: CGFloat) -> CGImage? {
        FOSVectorGlyph.monogramBadgeCGImage(appName: appName, size: side)
    }

    public func resolveHostIconAsync(
        bundleID: String?,
        pid: pid_t,
        side: CGFloat,
        completion: @escaping @MainActor (CGImage?) -> Void
    ) {
        let key = Self.hostKey(bundleID: bundleID, pid: pid, side: side)
        if let cached = hostCGCache[key] {
            completion(cached)
            return
        }

        if inFlightHostCompletions[key] != nil {
            inFlightHostCompletions[key]?.append(completion)
            return
        }
        inFlightHostCompletions[key] = [completion]

        let targetPx = max(24, Int((side * 2.0).rounded()))
        let bundleIDs = bundleID.map { [$0] } ?? []
        Self.iconLoaderQueue.async { [weak self] in
            let resolvedCG: CGImage? = autoreleasepool {
                guard let appURL = Self.resolveAppURL(bundleIDs: bundleIDs, pid: pid) else { return nil }
                return Self.loadSmallICNSCGImage(appURL: appURL, targetPixelSide: targetPx)
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                let waiters = self.inFlightHostCompletions.removeValue(forKey: key) ?? []
                if let cg = resolvedCG {
                    self.storeHostCGImage(cg, forKey: key)
                }
                for waiter in waiters {
                    waiter(resolvedCG)
                }
            }
        }
    }

    public func trimToIdleLimit(maxHostEntries limit: Int = 8) {
        let safeLimit = max(0, limit)
        while hostKeyOrder.count > safeLimit, let oldest = hostKeyOrder.first {
            hostKeyOrder.removeFirst()
            hostCache.removeValue(forKey: oldest)
            hostCGCache.removeValue(forKey: oldest)
        }
    }

    public func clear() {
        sourceCache.removeAll(keepingCapacity: false)
        sourceCGCache.removeAll(keepingCapacity: false)
        sourcePlaceholderCache.removeAll(keepingCapacity: false)
        sourceKeyOrder.removeAll(keepingCapacity: false)
        inFlightSourceCompletions.removeAll(keepingCapacity: false)
        hostCache.removeAll(keepingCapacity: false)
        hostCGCache.removeAll(keepingCapacity: false)
        hostKeyOrder.removeAll(keepingCapacity: false)
        inFlightHostCompletions.removeAll(keepingCapacity: false)
    }

    // MARK: Internal Helpers

    /// Resolves an application's `.app` bundle URL without ever invoking `NSWorkspace.icon(forFile:)`
    /// (avoiding IconServices' ~3.5–5 MB dirty daemon footprint).
    private nonisolated static func resolveAppURL(bundleIDs: [String], pid: pid_t = 0) -> URL? {
        if pid > 0, let runningURL = NSRunningApplication(processIdentifier: pid)?.bundleURL {
            return runningURL
        }
        let fm = FileManager.default
        for bundleID in bundleIDs {
            switch bundleID {
            case "com.apple.finder":
                let p = "/System/Library/CoreServices/Finder.app"
                if fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
            case "com.jinghaoshe.qspace.pro":
                let p = "/Applications/QSpace Pro.app"
                if fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
            case "com.jinghaoshe.qspace":
                let p = "/Applications/QSpace.app"
                if fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
            case "com.asiafu.Bloom":
                let p = "/Applications/Bloom.app"
                if fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
            default:
                break
            }
        }
        for bundleID in bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return url
            }
        }
        return nil
    }

    /// Reads ONLY the smallest matching icon slot (`>= targetPixelSide`, typically `32×32` or `64×64`)
    /// directly from `<App>.app/Contents/Resources/<icon>.icns` via `ImageIO`, completely bypassing
    /// `NSWorkspace.shared.icon(forFile:)` (`IconServices`) and 1024×1024 decode spikes.
    private nonisolated static func loadSmallICNSCGImage(appURL: URL, targetPixelSide: Int) -> CGImage? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plistURL),
              let rawName = (dict["CFBundleIconFile"] as? String) ?? (dict["CFBundleIconName"] as? String),
              !rawName.isEmpty else {
            return nil
        }
        let fileName = rawName.lowercased().hasSuffix(".icns") ? rawName : "\(rawName).icns"
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources")
        var icnsURL = resourcesURL.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: icnsURL.path) {
            let alt = resourcesURL.appendingPathComponent("AppIcon.icns")
            guard FileManager.default.fileExists(atPath: alt.path) else { return nil }
            icnsURL = alt
        }

        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(icnsURL as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        var bestIndex = -1
        var bestWidth = Int.max
        var fallbackIndex = 0
        var fallbackWidth = 0
        for i in 0..<count {
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int else {
                continue
            }
            if w >= targetPixelSide && w < bestWidth {
                bestWidth = w
                bestIndex = i
            }
            if w > fallbackWidth {
                fallbackWidth = w
                fallbackIndex = i
            }
        }

        let chosenIndex = bestIndex >= 0 ? bestIndex : fallbackIndex
        let decodeOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ]
        guard let decoded = CGImageSourceCreateImageAtIndex(source, chosenIndex, decodeOptions as CFDictionary) else {
            return nil
        }
        if decoded.width == targetPixelSide && decoded.height == targetPixelSide {
            return decoded
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetPixelSide,
            height: targetPixelSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return decoded
        }
        ctx.interpolationQuality = .high
        ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: targetPixelSide, height: targetPixelSide))
        return ctx.makeImage() ?? decoded
    }

    private static func sourceKey(kind: FileManagerKind, side: CGFloat) -> String {
        "\(kind.rawValue)@\(Int((side * 2).rounded()))"
    }

    private static func hostKey(bundleID: String?, pid: pid_t, side: CGFloat) -> String {
        "\(bundleID ?? "pid:\(pid)")@\(Int((side * 2).rounded()))"
    }

    private static func nsImage(from cg: CGImage, size: NSSize) -> NSImage {
        let rep = NSBitmapImageRep(cgImage: cg)
        rep.size = size
        let out = NSImage(size: size)
        out.addRepresentation(rep)
        return out
    }

    private func storeSourceCGImage(_ cgImage: CGImage, forKey key: String) {
        if sourceCGCache[key] == nil && sourceCache[key] == nil {
            if sourceKeyOrder.count >= maxSourceEntries, let oldest = sourceKeyOrder.first {
                sourceKeyOrder.removeFirst()
                sourceCache.removeValue(forKey: oldest)
                sourceCGCache.removeValue(forKey: oldest)
            }
            sourceKeyOrder.append(key)
        }
        sourceCGCache[key] = cgImage
    }

    private func storeSourceImage(_ image: NSImage, cgImage: CGImage?, forKey key: String) {
        if sourceCache[key] == nil && sourceCGCache[key] == nil {
            if sourceKeyOrder.count >= maxSourceEntries, let oldest = sourceKeyOrder.first {
                sourceKeyOrder.removeFirst()
                sourceCache.removeValue(forKey: oldest)
                sourceCGCache.removeValue(forKey: oldest)
            }
            sourceKeyOrder.append(key)
        }
        sourceCache[key] = image
        if let cgImage {
            sourceCGCache[key] = cgImage
        }
    }

    private func storeHostCGImage(_ cgImage: CGImage, forKey key: String) {
        if hostCGCache[key] == nil && hostCache[key] == nil {
            if hostKeyOrder.count >= maxHostEntries, let oldest = hostKeyOrder.first {
                hostKeyOrder.removeFirst()
                hostCache.removeValue(forKey: oldest)
                hostCGCache.removeValue(forKey: oldest)
            }
            hostKeyOrder.append(key)
        }
        hostCGCache[key] = cgImage
    }

    private func storeHostImage(_ image: NSImage, cgImage: CGImage?, forKey key: String) {
        if hostCache[key] == nil && hostCGCache[key] == nil {
            if hostKeyOrder.count >= maxHostEntries, let oldest = hostKeyOrder.first {
                hostKeyOrder.removeFirst()
                hostCache.removeValue(forKey: oldest)
                hostCGCache.removeValue(forKey: oldest)
            }
            hostKeyOrder.append(key)
        }
        hostCache[key] = image
        if let cgImage {
            hostCGCache[key] = cgImage
        }
    }

    /// Pure CoreGraphics squircle / vector glyph (ZERO SF Symbols, ZERO CoreSVG) for uninstalled
    /// apps or virtual sources (`.recent`, `.favorite`).
    private static func generatedSourceCGImage(for kind: FileManagerKind, side: CGFloat) -> CGImage? {
        let sidePt = max(12, ceil(side))
        let pixels = max(24, Int((sidePt * 2.0).rounded()))

        if !kind.isExternalFileManager {
            let glyph: FOSVectorGlyph = (kind == .favorite) ? .starFilled : .clock
            let tint: NSColor = (kind == .favorite) ? FOSTheme.favoriteStarColor : .secondaryLabelColor
            return glyph.cgImage(size: sidePt, tintColor: tint)
        }

        let accent = kind.badgeColor.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.2, green: 0.55, blue: 0.95, alpha: 1.0)
        let top = accent.blended(withFraction: 0.18, of: .white) ?? accent
        let bottom = accent.blended(withFraction: 0.12, of: .black) ?? accent

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        let inset = CGFloat(pixels) * 0.09
        let body = rect.insetBy(dx: inset, dy: inset)
        let radius = body.width * 0.225
        let bodyPath = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.addPath(bodyPath)
        ctx.clip()
        let colors = [
            CGColor(srgbRed: top.redComponent, green: top.greenComponent, blue: top.blueComponent, alpha: 1.0),
            CGColor(srgbRed: bottom.redComponent, green: bottom.greenComponent, blue: bottom.blueComponent, alpha: 1.0)
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: body.midX, y: body.maxY),
                end: CGPoint(x: body.midX, y: body.minY),
                options: []
            )
        }
        ctx.restoreGState()

        // Crisp pure-CoreGraphics geometric emblem inside the squircle (zero SF Symbols).
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(max(1.4, body.width * 0.085))
        switch kind {
        case .finder:
            // Minimal Finder split smile motif
            let cx = body.midX
            let cy = body.midY
            let r = body.width * 0.24
            ctx.move(to: CGPoint(x: cx, y: cy + r * 0.85))
            ctx.addLine(to: CGPoint(x: cx - r * 0.12, y: cy - r * 0.15))
            ctx.addLine(to: CGPoint(x: cx + r * 0.15, y: cy - r * 0.15))
            ctx.strokePath()
            ctx.addArc(center: CGPoint(x: cx, y: cy + r * 0.05), radius: r * 0.9, startAngle: .pi * 1.15, endAngle: .pi * 1.85, clockwise: false)
            ctx.strokePath()
        case .bloom:
            // Crisp four-petal bloom diamond
            let cx = body.midX
            let cy = body.midY
            let d = body.width * 0.24
            for offset in [CGPoint(x: 0, y: d), CGPoint(x: 0, y: -d), CGPoint(x: -d, y: 0), CGPoint(x: d, y: 0)] {
                let pr = body.width * 0.14
                ctx.fillEllipse(in: CGRect(x: cx + offset.x - pr, y: cy + offset.y - pr, width: pr * 2, height: pr * 2))
            }
        case .qspace:
            // Dual-pane grid motif (2×2 rounded tiles)
            let tile = body.width * 0.22
            let gap = body.width * 0.08
            let startX = body.midX - tile - gap / 2
            let startY = body.midY - tile - gap / 2
            for row in 0..<2 {
                for col in 0..<2 {
                    let tr = CGRect(
                        x: startX + CGFloat(col) * (tile + gap),
                        y: startY + CGFloat(row) * (tile + gap),
                        width: tile,
                        height: tile
                    )
                    ctx.addPath(CGPath(roundedRect: tr, cornerWidth: tile * 0.25, cornerHeight: tile * 0.25, transform: nil))
                    ctx.fillPath()
                }
            }
        case .favorite, .recent:
            break
        }

        return ctx.makeImage()
    }

    private static func generatedSourceIcon(for kind: FileManagerKind, side: CGFloat) -> NSImage {
        let size = NSSize(width: side, height: side)
        if let cg = generatedSourceCGImage(for: kind, side: side) {
            return nsImage(from: cg, size: size)
        }
        return NSImage(size: size)
    }
}

// MARK: - Folder Icon Cache

/// Tightly-capped, rasterized MainActor icon cache for `NSWorkspace.shared.icon(forFile:)`.
/// Rasterizes each icon down to exact `@2x` dimensions (4–9 KB) inside `autoreleasepool` and
/// caps storage at `maxEntries = 24` (~216 KB worst-case) with FIFO eviction and idle trimming.
///
/// Provides zero-blocking `cachedIconCGImage` + `placeholderFolderCGImage` + `resolveIconAsync`
/// so the floating bar paints frame 0 in <0.5 ms and fills custom folder icons asynchronously.
@MainActor
public final class FolderIconCache {
    public static let shared = FolderIconCache()

    private static let iconLoaderQueue = DispatchQueue(
        label: "net.lesir.fos.foldericon.loader",
        qos: .utility
    )

    private struct CacheKey: Hashable {
        let path: String
        let width: Int
        let height: Int
    }

    private var cache: [CacheKey: NSImage] = [:]
    private var cgCache: [CacheKey: CGImage] = [:]
    private var keyOrder: [CacheKey] = []
    private var genericCache: [Int: NSImage] = [:]
    private var inFlightCompletions: [CacheKey: [@MainActor (CGImage) -> Void]] = [:]

    public let maxEntries = 24
    private let defaultIconSize = NSSize(width: FOSTheme.Metrics.folderIconSize, height: FOSTheme.Metrics.folderIconSize)

    public var cachedCount: Int {
        keyOrder.count
    }

    public init() {}

    /// Returns a cached rasterized `@2x` folder icon for the given POSIX directory path (default `26×26pt`).
    /// Uses pure-CoreGraphics category-aware folder bitmaps (zero `NSWorkspace.icon(forFile:)` / IconServices).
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

        let side = max(targetSize.width, targetSize.height)
        let cg = FOSVectorGlyph.folderCGImage(forPath: path, size: side)
            ?? FOSVectorGlyph.genericFolderCGImage(size: side)
        let resolved: NSImage
        if let cg {
            let rep = NSBitmapImageRep(cgImage: cg)
            rep.size = targetSize
            let img = NSImage(size: targetSize)
            img.addRepresentation(rep)
            resolved = img
        } else {
            resolved = genericFolderIcon(size: targetSize)
        }

        storeImage(resolved, cgImage: cg, forKey: key)
        return resolved
    }

    /// O(1) synchronous cache lookup for a pre-rasterized `@2x` `CGImage` (never blocks or calls IconServices).
    public func cachedIconCGImage(forPath path: String, size: NSSize? = nil) -> CGImage? {
        let targetSize = size ?? defaultIconSize
        let key = CacheKey(
            path: path,
            width: max(1, Int(targetSize.width.rounded())),
            height: max(1, Int(targetSize.height.rounded()))
        )
        return cgCache[key]
    }

    /// Pre-baked pure-CoreGraphics generic folder `CGImage` (`~9 KB` at `24×24@2x`, 0 ms, zero IconServices).
    public func placeholderFolderCGImage(size: NSSize? = nil) -> CGImage? {
        let targetSize = size ?? defaultIconSize
        return FOSVectorGlyph.genericFolderCGImage(size: max(targetSize.width, targetSize.height))
    }

    /// Asynchronously resolves and caches the folder icon for `path` on a background `.utility`
    /// queue inside an `autoreleasepool`, invoking `completion` on `@MainActor` (zero IconServices XPC).
    public func resolveIconAsync(
        forPath path: String,
        size: NSSize? = nil,
        completion: @escaping @MainActor (CGImage) -> Void
    ) {
        let targetSize = size ?? defaultIconSize
        let key = CacheKey(
            path: path,
            width: max(1, Int(targetSize.width.rounded())),
            height: max(1, Int(targetSize.height.rounded()))
        )

        if let cached = cgCache[key] {
            completion(cached)
            return
        }

        if inFlightCompletions[key] != nil {
            inFlightCompletions[key]?.append(completion)
            return
        }
        inFlightCompletions[key] = [completion]

        let fallbackCG = placeholderFolderCGImage(size: targetSize)
        let variant = FOSVectorGlyph.FolderVariant.classify(path: path)
        let side = max(targetSize.width, targetSize.height)
        // Pure-CoreGraphics category folder render (<0.05ms, zero disk I/O / IconServices).
        // Dispatch asynchronously on main without spawning an extra background thread or malloc magazine.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let waiters = self.inFlightCompletions.removeValue(forKey: key) ?? []
                let resolvedCG = (variant == .generic)
                    ? fallbackCG
                    : (FOSVectorGlyph.folderCGImage(variant: variant, size: side) ?? fallbackCG)
                guard let cg = resolvedCG ?? fallbackCG else { return }
                self.storeCGImage(cg, forKey: key)
                for waiter in waiters {
                    waiter(cg)
                }
            }
        }
    }

    /// Trims oldest FIFO entries down to `limit` (default `16`) during post-hide idle maintenance.
    public func trimToIdleLimit(_ limit: Int = 16) {
        let safeLimit = max(0, limit)
        while keyOrder.count > safeLimit, let oldest = keyOrder.first {
            keyOrder.removeFirst()
            cache.removeValue(forKey: oldest)
            cgCache.removeValue(forKey: oldest)
        }
    }

    public func clear() {
        cache.removeAll(keepingCapacity: false)
        cgCache.removeAll(keepingCapacity: false)
        keyOrder.removeAll(keepingCapacity: false)
        genericCache.removeAll(keepingCapacity: false)
        inFlightCompletions.removeAll(keepingCapacity: false)
    }

    private func storeCGImage(_ cgImage: CGImage, forKey key: CacheKey) {
        if cgCache[key] == nil && cache[key] == nil {
            if keyOrder.count >= maxEntries, let oldest = keyOrder.first {
                keyOrder.removeFirst()
                cache.removeValue(forKey: oldest)
                cgCache.removeValue(forKey: oldest)
            }
            keyOrder.append(key)
        }
        cgCache[key] = cgImage
    }

    private func storeImage(_ image: NSImage, cgImage: CGImage?, forKey key: CacheKey) {
        if cache[key] == nil && cgCache[key] == nil {
            if keyOrder.count >= maxEntries, let oldest = keyOrder.first {
                keyOrder.removeFirst()
                cache.removeValue(forKey: oldest)
                cgCache.removeValue(forKey: oldest)
            }
            keyOrder.append(key)
        }
        cache[key] = image
        if let cgImage {
            cgCache[key] = cgImage
        }
    }

    private func genericFolderIcon(size: NSSize) -> NSImage {
        let sideKey = max(1, Int(size.width.rounded())) * 1000 + max(1, Int(size.height.rounded()))
        if let existing = genericCache[sideKey] {
            return existing
        }
        let icon: NSImage = autoreleasepool {
            if let cg = FOSVectorGlyph.genericFolderCGImage(size: max(size.width, size.height)) {
                let rep = NSBitmapImageRep(cgImage: cg)
                rep.size = size
                let out = NSImage(size: size)
                out.addRepresentation(rep)
                return out
            }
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
