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

/// `32pt` quiet source filter strip (v3): plain text segments (`全部`, `Finder`, `Bloom`, `QSpace`,
/// `收藏`) with faint tabular counts; only the selected segment gets a subtle neutral filled capsule.
/// Sources with no folders dim to tertiary ink. The dialog context lives in the footer.
@MainActor
public final class FloatingBarFilterStripView: NSView {
    public var onSelectFilter: ((SourceFilter) -> Void)?
    public private(set) var activeFilter: SourceFilter = .all

    private let segmentsStack = NSStackView()
    private var filterButtons: [SourceFilter: FOSHoverPillButton] = [:]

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
        for filter in SourceFilter.allCases {
            guard let button = filterButtons[filter] else { continue }
            if filter == .all {
                button.setPillTitle(filter.title, badgeCount: nil)
                button.isDimmed = false
            } else {
                let count = allEntries.reduce(into: 0) { acc, item in
                    if filter.matches(item.entry, favoritePaths: favoritePaths) {
                        acc += 1
                    }
                }
                button.setPillTitle(filter.title, badgeCount: count > 0 ? count : nil)
                button.isDimmed = (count == 0)
            }
        }
    }

    func button(for filter: SourceFilter) -> FOSHoverPillButton? {
        filterButtons[filter]
    }

    // MARK: Setup

    private func setupView() {
        translatesAutoresizingMaskIntoConstraints = false

        segmentsStack.orientation = .horizontal
        segmentsStack.alignment = .centerY
        segmentsStack.spacing = 2
        segmentsStack.setAccessibilityElement(true)
        segmentsStack.setAccessibilityRole(.radioGroup)
        segmentsStack.setAccessibilityLabel("来源筛选")
        segmentsStack.setHuggingPriority(.required, for: .horizontal)
        segmentsStack.setHuggingPriority(.defaultHigh, for: .vertical)
        segmentsStack.setContentHuggingPriority(.required, for: .horizontal)
        segmentsStack.setContentHuggingPriority(.defaultHigh, for: .vertical)
        segmentsStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        segmentsStack.translatesAutoresizingMaskIntoConstraints = false

        for (index, filter) in SourceFilter.allCases.enumerated() {
            let button = FOSHoverPillButton(style: .quietSegment, tracksOutsideKeyWindow: true)
            button.tag = index
            button.pillCornerRadius = 11
            button.setPillTitle(filter.title, badgeCount: nil)
            button.isSelectedPill = (filter == activeFilter)
            button.target = self
            button.action = #selector(handleSegmentClicked(_:))
            button.heightAnchor.constraint(equalToConstant: 22).isActive = true
            filterButtons[filter] = button
            segmentsStack.addArrangedSubview(button)
        }

        addSubview(segmentsStack)

        let trailingLimit = segmentsStack.trailingAnchor.constraint(
            lessThanOrEqualTo: trailingAnchor,
            constant: -FOSTheme.Metrics.floatingContentInset
        )
        trailingLimit.priority = .defaultHigh

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: FOSTheme.filterStripHeight),
            // First segment ("全部") capsule leading edge at X = 16pt (flush with left edge of 24pt folder icons).
            segmentsStack.leadingAnchor.constraint(
                equalTo: leadingAnchor,
                constant: FOSTheme.Metrics.floatingContentInset
            ),
            segmentsStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailingLimit
        ])
    }

    @objc private func handleSegmentClicked(_ sender: FOSHoverPillButton) {
        let allFilters = SourceFilter.allCases
        guard sender.tag >= 0, sender.tag < allFilters.count else { return }
        onSelectFilter?(allFilters[sender.tag])
    }
}
