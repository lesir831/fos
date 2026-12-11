import Foundation
import XCTest
@testable import FOS

final class FuzzyMatcherTests: XCTestCase {
    private let matcher = FuzzyMatcher()

    private func makeEntry(
        _ path: String,
        displayName: String? = nil,
        source: FileManagerKind = .finder,
        isActive: Bool = false,
        rank: Int = 0
    ) -> FolderEntry {
        FolderEntry(
            url: URL(fileURLWithPath: path),
            displayName: displayName,
            source: source,
            isActive: isActive,
            rank: rank
        )
    }

    // MARK: - Scoring Hierarchy

    func testScoringHierarchyExactPrefixBoundaryCamelCaseSubsequencePath() {
        let entries = [
            // Path-only match: "fos" only in parent directory
            makeEntry("/Users/dev/fos/assets", rank: 0),
            // Scattered non-boundary subsequence in displayName ("be[f][o]re_te[s]t")
            makeEntry("/Users/dev/work/before_test", rank: 1),
            // CamelCase acronym in displayName ("F" "O" "S")
            makeEntry("/Users/dev/work/FastOpenSave", rank: 2),
            // Word boundary contiguous match in displayName
            makeEntry("/Users/dev/work/my_fos_tool", rank: 3),
            // Exact prefix match in displayName
            makeEntry("/Users/dev/work/fos-app", rank: 4),
            // Exact full match in displayName
            makeEntry("/Users/dev/work/fos", rank: 5)
        ]

        let results = matcher.filter(entries, query: "fos")
        XCTAssertEqual(results.count, 6)

        let names = results.map(\.entry.displayName)
        XCTAssertEqual(names, [
            "fos",          // 1. Exact full match
            "fos-app",      // 2. Exact prefix
            "my_fos_tool",  // 3. Word/component boundary
            "FastOpenSave", // 4. CamelCase boundary acronym
            "before_test",  // 5. Scattered subsequence
            "assets"        // 6. Path-only match
        ])

        // Strictly decreasing scores across every tier
        for i in 0..<(results.count - 1) {
            XCTAssertGreaterThan(
                results[i].score,
                results[i + 1].score,
                "Expected \(names[i]) (\(results[i].score)) > \(names[i + 1]) (\(results[i + 1].score))"
            )
        }
    }

    // MARK: - Highlight Ranges & Validity

    func testHighlightRangesMatchSubstringsExactly() {
        let camelEntry = makeEntry("/Users/dev/code/FastOpenSave")
        guard let scored = matcher.score(entry: camelEntry, query: "fos") else {
            return XCTFail("Expected CamelCase match")
        }

        let highlightedNameChars = scored.displayNameMatchedRanges
            .map { String(camelEntry.displayName[$0]) }
            .joined()
        XCTAssertEqual(highlightedNameChars, "FOS")
        XCTAssertEqual(scored.displayNameMatchedRanges.count, 3)

        // Verify path ranges are valid slices on both path and abbreviatedPath
        for range in scored.pathMatchedRanges {
            XCTAssertFalse(camelEntry.path[range].isEmpty)
        }
        for range in scored.abbreviatedPathMatchedRanges {
            XCTAssertFalse(camelEntry.abbreviatedPath[range].isEmpty)
        }
    }

    func testContiguousMatchMergesIntoSingleHighlightRange() {
        let entry = makeEntry("/Users/dev/work/my_project_folder")
        guard let scored = matcher.score(entry: entry, query: "project") else {
            return XCTFail("Expected contiguous match")
        }

        XCTAssertEqual(scored.displayNameMatchedRanges.count, 1)
        XCTAssertEqual(String(entry.displayName[scored.displayNameMatchedRanges[0]]), "project")
    }

    // MARK: - Chinese & Mixed Unicode Support

    func testChineseAndMixedASCIIMatching() {
        let entries = [
            makeEntry("/Users/dev/工作资料/项目文档备份", rank: 0),
            makeEntry("/Users/dev/工作资料/文档", rank: 1),
            makeEntry("/Users/dev/工作资料/文档中心", rank: 2),
            makeEntry("/Users/dev/工作资料/FOS文档", rank: 3),
            makeEntry("/Users/dev/文档/其他目录", rank: 4)
        ]

        let results = matcher.filter(entries, query: "文档")
        XCTAssertEqual(results.count, 5)

        let names = results.map(\.entry.displayName)
        // Exact ("文档") > Prefix ("文档中心") > Script-boundary ("FOS文档") > Mid-word ("项目文档备份") > Path-only ("其他目录")
        XCTAssertEqual(names[0], "文档")
        XCTAssertEqual(names[1], "文档中心")
        XCTAssertEqual(names[2], "FOS文档")
        XCTAssertEqual(names[3], "项目文档备份")
        XCTAssertEqual(names[4], "其他目录")

        // Verify exact Chinese highlight slice
        let mixedResult = results[2]
        XCTAssertEqual(mixedResult.displayNameMatchedRanges.count, 1)
        XCTAssertEqual(String(mixedResult.entry.displayName[mixedResult.displayNameMatchedRanges[0]]), "文档")
    }

    func testChineseSubsequenceAndMixedMultiToken() {
        let entry = makeEntry("/Users/dev/2026工作/财务报表归档")
        guard let subseq = matcher.score(entry: entry, query: "财归") else {
            return XCTFail("Expected Chinese subsequence match")
        }
        let highlighted = subseq.displayNameMatchedRanges.map { String(entry.displayName[$0]) }.joined()
        XCTAssertEqual(highlighted, "财归")

        // Multi-token mixing path token ("2026") and Chinese folder name ("报表")
        guard let multi = matcher.score(entry: entry, query: "2026 报表") else {
            return XCTFail("Expected multi-token mixed ASCII + Chinese match")
        }
        XCTAssertGreaterThan(multi.score, 0)
        let nameMatchText = multi.displayNameMatchedRanges.map { String(entry.displayName[$0]) }.joined()
        XCTAssertEqual(nameMatchText, "报表")
    }

    // MARK: - Multi-Token & Path Intent Queries

    func testPathSlashQueryMatchesFullPathComponents() {
        let entries = [
            makeEntry("/Users/dev/code/fos"),
            makeEntry("/Users/dev/archive/fos"),
            makeEntry("/Users/dev/code/other")
        ]

        let results = matcher.filter(entries, query: "code/fos")
        XCTAssertEqual(results.map(\.entry.path), ["/Users/dev/code/fos"])
        XCTAssertFalse(results[0].pathMatchedRanges.isEmpty)
    }

    func testMultiTokenQueryMatchesAcrossParentAndFolderName() {
        let entries = [
            makeEntry("/Users/dev/work/client-a/invoices"),
            makeEntry("/Users/dev/work/client-b/invoices"),
            makeEntry("/Users/dev/personal/photos")
        ]

        let results = matcher.filter(entries, query: "client-b inv")
        XCTAssertEqual(results.map(\.entry.path), ["/Users/dev/work/client-b/invoices"])
    }

    func testFolderNameWithSpaceMatchesBothFullAndMultiToken() {
        let entry = makeEntry("/Users/dev/Library/Application Support")
        let full = matcher.score(entry: entry, query: "Application Support")
        let partial = matcher.score(entry: entry, query: "app sup")

        XCTAssertNotNil(full)
        XCTAssertNotNil(partial)
        XCTAssertGreaterThan(full!.score, partial!.score)
    }

    // MARK: - Empty Query & Determinism

    func testEmptyQueryOrdersExternalActiveFirstThenSourcePriorityThenFavoritesThenRecents() {
        let entries = [
            makeEntry("/tmp/recent1", source: .recent, rank: 0),
            makeEntry("/tmp/fav1", source: .favorite, rank: 0),
            makeEntry("/tmp/qspace_bg", source: .qspace, isActive: false, rank: 1),
            makeEntry("/tmp/finder_bg", source: .finder, isActive: false, rank: 1),
            makeEntry("/tmp/qspace_active", source: .qspace, isActive: true, rank: 0),
            makeEntry("/tmp/finder_active", source: .finder, isActive: true, rank: 0),
            makeEntry("/tmp/bloom_active", source: .bloom, isActive: true, rank: 0)
        ]

        let results = matcher.filter(entries, query: "   ")
        XCTAssertEqual(results.map(\.entry.displayName), [
            "finder_active",
            "bloom_active",
            "qspace_active",
            "finder_bg",
            "qspace_bg",
            "fav1",
            "recent1"
        ])
    }

    func testNonMatchingQueryReturnsEmpty() {
        let entries = [
            makeEntry("/Users/dev/Documents"),
            makeEntry("/Users/dev/Downloads")
        ]

        XCTAssertTrue(matcher.filter(entries, query: "xyz123").isEmpty)
    }

    func testDeterministicOrderingAcrossRepeatedRuns() {
        let entries = [
            makeEntry("/Users/dev/b/alpha", source: .qspace, rank: 1),
            makeEntry("/Users/dev/a/alpha", source: .finder, rank: 0),
            makeEntry("/Users/dev/c/alpha", source: .bloom, rank: 0)
        ]

        let first = matcher.filter(entries, query: "alpha").map(\.entry.id)
        for _ in 0..<20 {
            let shuffled = entries.shuffled()
            let next = matcher.filter(shuffled, query: "alpha").map(\.entry.id)
            XCTAssertEqual(next, first)
        }
    }
}
