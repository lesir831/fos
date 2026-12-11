import AppKit
import Foundation

// MARK: - Source Filter

/// Interactive source filter pill choices in the floating quick-jump bar filter strip.
public enum SourceFilter: String, CaseIterable, Equatable, Hashable, Sendable {
    case all
    case finder
    case bloom
    case qspace
    case favorite

    public var title: String {
        switch self {
        case .all: return "全部"
        case .finder: return "Finder"
        case .bloom: return "Bloom"
        case .qspace: return "QSpace"
        case .favorite: return "收藏"
        }
    }

    public var fileManagerKind: FileManagerKind? {
        switch self {
        case .all: return nil
        case .finder: return .finder
        case .bloom: return .bloom
        case .qspace: return .qspace
        case .favorite: return .favorite
        }
    }

    public func matches(_ entry: FolderEntry, favoritePaths: Set<String> = []) -> Bool {
        switch self {
        case .all:
            return true
        case .finder:
            return entry.allSources.contains(.finder)
        case .bloom:
            return entry.allSources.contains(.bloom)
        case .qspace:
            return entry.allSources.contains(.qspace)
        case .favorite:
            return entry.allSources.contains(.favorite) || favoritePaths.contains(entry.path)
        }
    }
}

// MARK: - Floating Bar Filter Strip View

/// `32pt` quiet source filter strip (manual frame layout, zero Auto Layout constraints, zero `NSStackView`):
/// plain text segments (`全部`, `Finder`, `Bloom`, `QSpace`, `收藏`) with faint tabular counts; only the
/// selected segment gets a subtle neutral filled capsule.
@MainActor
public final class FloatingBarFilterStripView: NSView {
    public var onSelectFilter: ((SourceFilter) -> Void)?
    public private(set) var activeFilter: SourceFilter = .all

    private var orderedButtons: [FOSLayerButton] = []
    private var filterButtons: [SourceFilter: FOSLayerButton] = [:]
    private var stripTrackingArea: NSTrackingArea?
    private weak var hoveredButton: FOSLayerButton?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: FOSTheme.filterStripHeight)
    }

    // MARK: Public API

    public func setActiveFilter(_ filter: SourceFilter) {
        activeFilter = filter
        for (segmentFilter, button) in filterButtons {
            button.isSelectedPill = (segmentFilter == filter)
        }
    }

    public func updateCounts(from allEntries: [ScoredFolderEntry], favoritePaths: Set<String>) {
        var didChange = false
        for filter in SourceFilter.allCases {
            guard let button = filterButtons[filter] else { continue }
            if filter == .all {
                if button.titleText != filter.title || button.isDimmed {
                    button.setPillTitle(filter.title, badgeCount: nil)
                    button.isDimmed = false
                    didChange = true
                }
            } else {
                let count = allEntries.reduce(into: 0) { acc, item in
                    if filter.matches(item.entry, favoritePaths: favoritePaths) {
                        acc += 1
                    }
                }
                let expectedBadge: Int? = count > 0 ? count : nil
                let expectedDimmed = (count == 0)
                let oldWidth = button.intrinsicContentSize.width
                button.setPillTitle(filter.title, badgeCount: expectedBadge)
                if button.isDimmed != expectedDimmed {
                    button.isDimmed = expectedDimmed
                }
                if abs(button.intrinsicContentSize.width - oldWidth) > 0.5 {
                    didChange = true
                }
            }
        }
        if didChange {
            needsLayout = true
            if bounds.width > 0 {
                layout()
            }
        }
    }

    public func refreshAppearance() {
        for button in orderedButtons {
            button.viewDidChangeEffectiveAppearance()
        }
    }

    func button(for filter: SourceFilter) -> FOSLayerButton? {
        filterButtons[filter]
    }

    // MARK: Shared Hover Tracking (Single NSTrackingArea for All 5 Segments)

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = stripTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        stripTrackingArea = area
    }

    public override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseEntered(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        hoveredButton?.setExternalHovered(false)
        hoveredButton = nil
    }

    private func updateHover(at point: NSPoint) {
        let target = orderedButtons.first { !$0.isHidden && $0.frame.contains(point) }
        guard target !== hoveredButton else { return }
        hoveredButton?.setExternalHovered(false)
        hoveredButton = target
        target?.setExternalHovered(true)
    }

    // MARK: Manual Frame Layout

    public override func layout() {
        super.layout()
        let h = bounds.height
        let maxX = max(FOSTheme.Metrics.floatingContentInset, bounds.width - FOSTheme.Metrics.floatingContentInset)
        let buttonHeight: CGFloat = 22
        let originY = ((h - buttonHeight) / 2.0).rounded()

        var cursorX = FOSTheme.Metrics.floatingContentInset
        let spacing: CGFloat = 2
        for button in orderedButtons {
            let desiredWidth = ceil(button.intrinsicContentSize.width)
            let available = max(0, maxX - cursorX)
            let clampedWidth = min(desiredWidth, available)
            button.frame = NSRect(x: cursorX, y: originY, width: clampedWidth, height: buttonHeight)
            button.layout()
            cursorX += clampedWidth + spacing
        }
    }

    // MARK: Setup

    private func setupView() {
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("来源筛选")

        for (index, filter) in SourceFilter.allCases.enumerated() {
            let button = FOSLayerButton(style: .quietSegment, tracksHover: false)
            button.tagValue = index
            button.pillCornerRadius = 11
            button.setPillTitle(filter.title, badgeCount: nil)
            button.isSelectedPill = (filter == activeFilter)
            button.onAction = { [weak self] in
                self?.onSelectFilter?(filter)
            }
            filterButtons[filter] = button
            orderedButtons.append(button)
            addSubview(button)
        }
    }
}
