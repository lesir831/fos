import Foundation

/// Result of fuzzy-matching a query against a single target string.
///
/// All ranges in `matchedRanges` are guaranteed to be sorted, non-overlapping,
/// non-empty, and valid `Range<String.Index>` slices into the matched `target` string.
public struct FuzzyStringMatch: Equatable, Sendable {
    public let score: Int
    public let matchedRanges: [Range<String.Index>]

    public init(score: Int, matchedRanges: [Range<String.Index>]) {
        self.score = score
        self.matchedRanges = matchedRanges
    }
}

/// Fast, deterministic fuzzy matcher for folder names and POSIX paths.
///
/// Scoring hierarchy (guaranteed deterministic):
/// `displayName exact > displayName prefix > displayName word/component boundary > displayName CamelCase/subsequence > path-only match`.
///
/// Supports ASCII, CamelCase, path separators, multi-token space-separated queries,
/// and Unicode / CJK (Chinese, Japanese, Korean) folder names cleanly using Swift `Character` indices.
public struct FuzzyMatcher: Sendable {
    // Tier bonuses ensure strict hierarchy regardless of minor alignment bonuses.
    private enum Tier {
        static let displayNameBonus = 20_000
        static let pathIntentBonus = 6_000
        static let exactMatch = 10_000
        static let exactPrefix = 7_000
        static let boundaryContiguous = 5_000
        static let allBoundarySubsequence = 3_500
        static let midContiguous = 2_800
        static let subsequence = 1_000
    }

    private struct IndexedChar {
        let char: Character
        let lower: String
        let start: String.Index
        let end: String.Index
        let isUppercaseASCII: Bool
        let isLowercaseASCII: Bool
        let isSeparator: Bool
        let isCJK: Bool
    }

    public init() {}

    /// Filters and deterministically sorts `entries` for `query`.
    /// When `query` is empty or whitespace-only, returns all entries in default priority order.
    public func filter(_ entries: [FolderEntry], query: String) -> [ScoredFolderEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return entries
                .sorted(by: Self.defaultOrder)
                .map { ScoredFolderEntry(entry: $0, score: 0) }
        }

        var scored: [ScoredFolderEntry] = []
        scored.reserveCapacity(entries.count)
        for entry in entries {
            if let result = score(entry: entry, query: trimmed) {
                scored.append(result)
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return Self.tieBreakOrder(lhs.entry, rhs.entry)
        }
        return scored
    }

    /// Scores a single `FolderEntry` against `query`. Returns `nil` if the entry does not match.
    public func score(entry: FolderEntry, query: String) -> ScoredFolderEntry? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ScoredFolderEntry(entry: entry, score: 0)
        }

        let tokens = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)

        // Evaluate single-string full query match (handles folder names containing spaces like "Application Support").
        let fullMatch = scoreSingleToken(trimmed, entry: entry)

        if tokens.count <= 1 {
            return fullMatch
        }

        // Evaluate multi-token AND match (every whitespace-separated token must match displayName or path).
        let multiMatch = scoreMultiTokens(tokens, entry: entry)

        switch (fullMatch, multiMatch) {
        case let (.some(full), .some(multi)):
            return full.score >= multi.score ? full : multi
        case let (.some(full), .none):
            return full
        case let (.none, .some(multi)):
            return multi
        case (.none, .none):
            return nil
        }
    }

    /// Matches a single non-empty query string against `target`, returning score and merged highlight ranges.
    public func match(query: String, in target: String) -> FuzzyStringMatch? {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, !target.isEmpty else { return nil }

        let targetChars = indexCharacters(of: target)
        let queryChars = trimmedQuery.map { (char: $0, lower: $0.lowercased()) }
        guard queryChars.count <= targetChars.count else { return nil }

        // 1. Fast subsequence feasibility check (O(N), zero heap allocation on miss).
        if !canMatchSubsequence(queryChars: queryChars, targetChars: targetChars) {
            return nil
        }

        // 2. Check contiguous matches (exact, prefix, boundary-aligned contiguous, mid-word contiguous).
        let contiguousBest = bestContiguousMatch(queryChars: queryChars, targetChars: targetChars)

        // 3. Check optimal subsequence alignment (important for CamelCase acronyms like "fos" -> "FastOpenSave").
        let subsequenceBest = bestSubsequenceMatch(queryChars: queryChars, targetChars: targetChars)

        switch (contiguousBest, subsequenceBest) {
        case let (.some(c), .some(s)):
            return c.score >= s.score ? c : s
        case let (.some(c), .none):
            return c
        case let (.none, .some(s)):
            return s
        case (.none, .none):
            return nil
        }
    }

    // MARK: - Entry Scoring Helpers

    private func scoreSingleToken(_ token: String, entry: FolderEntry) -> ScoredFolderEntry? {
        let isPathIntent = token.contains("/") || token.hasPrefix("~")
        let nameMatch = isPathIntent ? nil : match(query: token, in: entry.displayName)
        let abbrevPathMatch = match(query: token, in: entry.abbreviatedPath)
        let fullPathMatch = match(query: token, in: entry.path)

        let bestPathScore = max(abbrevPathMatch?.score ?? Int.min, fullPathMatch?.score ?? Int.min)
        let hasPathMatch = (abbrevPathMatch != nil || fullPathMatch != nil)

        guard nameMatch != nil || hasPathMatch else {
            return nil
        }

        let totalScore: Int
        if let nameMatch {
            // DisplayName match always ranks above path-only match.
            // Small secondary tie-break nudge if path also matched tightly.
            let pathNudge = hasPathMatch ? min(max(bestPathScore / 100, 0), 50) : 0
            totalScore = Tier.displayNameBonus + nameMatch.score + pathNudge
        } else {
            // Path-only match. If query explicitly contains '/' or '~', boost appropriately.
            let intentBoost = isPathIntent ? Tier.pathIntentBonus : 0
            totalScore = intentBoost + bestPathScore
        }

        return ScoredFolderEntry(
            entry: entry,
            score: totalScore,
            displayNameMatchedRanges: nameMatch?.matchedRanges ?? [],
            pathMatchedRanges: fullPathMatch?.matchedRanges ?? [],
            abbreviatedPathMatchedRanges: abbrevPathMatch?.matchedRanges ?? []
        )
    }

    private func scoreMultiTokens(_ tokens: [String], entry: FolderEntry) -> ScoredFolderEntry? {
        var totalScore = 0
        var nameRanges: [Range<String.Index>] = []
        var fullPathRanges: [Range<String.Index>] = []
        var abbrevPathRanges: [Range<String.Index>] = []
        var nameMatchedTokenCount = 0

        for token in tokens {
            let isPathIntent = token.contains("/") || token.hasPrefix("~")
            let nameMatch = isPathIntent ? nil : match(query: token, in: entry.displayName)
            let abbrevMatch = match(query: token, in: entry.abbreviatedPath)
            let fullMatch = match(query: token, in: entry.path)

            guard nameMatch != nil || abbrevMatch != nil || fullMatch != nil else {
                return nil
            }

            if let nameMatch {
                nameMatchedTokenCount += 1
                totalScore += Tier.displayNameBonus + nameMatch.score
                nameRanges.append(contentsOf: nameMatch.matchedRanges)
            } else {
                let pathBest = max(abbrevMatch?.score ?? Int.min, fullMatch?.score ?? Int.min)
                let intentBoost = isPathIntent ? Tier.pathIntentBonus : 0
                totalScore += intentBoost + pathBest
            }

            if let fullMatch {
                fullPathRanges.append(contentsOf: fullMatch.matchedRanges)
            }
            if let abbrevMatch {
                abbrevPathRanges.append(contentsOf: abbrevMatch.matchedRanges)
            }
        }

        // Normalize across token count so multi-token scores stay on the same scale,
        // while rewarding entries where more tokens matched the folder displayName.
        let normalizedScore = (totalScore / tokens.count) + (nameMatchedTokenCount * 250)

        return ScoredFolderEntry(
            entry: entry,
            score: normalizedScore,
            displayNameMatchedRanges: mergeRanges(nameRanges, in: entry.displayName),
            pathMatchedRanges: mergeRanges(fullPathRanges, in: entry.path),
            abbreviatedPathMatchedRanges: mergeRanges(abbrevPathRanges, in: entry.abbreviatedPath)
        )
    }

    // MARK: - String Matching Primitives

    private func indexCharacters(of text: String) -> [IndexedChar] {
        var result: [IndexedChar] = []
        result.reserveCapacity(text.count)

        var idx = text.startIndex
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let ch = text[idx]
            let lower = ch.lowercased()
            let scalars = ch.unicodeScalars
            let firstScalar = scalars.first

            let isUpperASCII = ch.isASCII && ch.isUppercase
            let isLowerASCII = ch.isASCII && ch.isLowercase
            let isSep = ch == "/" || ch == "\\" || ch == "-" || ch == "_" || ch == "." || ch == " " || ch == "\t"
            let isCJK = firstScalar.map(Self.isCJKScalar) ?? false

            result.append(
                IndexedChar(
                    char: ch,
                    lower: lower,
                    start: idx,
                    end: next,
                    isUppercaseASCII: isUpperASCII,
                    isLowercaseASCII: isLowerASCII,
                    isSeparator: isSep,
                    isCJK: isCJK
                )
            )
            idx = next
        }
        return result
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF,   // CJK Unified Ideographs
             0x3400...0x4DBF,   // CJK Unified Ideographs Extension A
             0x3040...0x30FF,   // Hiragana & Katakana
             0xAC00...0xD7AF,   // Hangul Syllables
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0x20000...0x2A6DF: // CJK Extension B
            return true
        default:
            return false
        }
    }

    private func canMatchSubsequence(
        queryChars: [(char: Character, lower: String)],
        targetChars: [IndexedChar]
    ) -> Bool {
        var qi = 0
        for tc in targetChars {
            if tc.lower == queryChars[qi].lower {
                qi += 1
                if qi == queryChars.count {
                    return true
                }
            }
        }
        return false
    }

    private func isWordOrComponentBoundary(at index: Int, in chars: [IndexedChar]) -> Bool {
        if index == 0 { return true }
        let prev = chars[index - 1]
        let curr = chars[index]
        if prev.isSeparator { return true }
        // Transition between CJK and non-CJK (e.g., "FOS文档" or "文档Tool")
        if prev.isCJK != curr.isCJK && !curr.isSeparator { return true }
        return false
    }

    private func isCamelCaseBoundary(at index: Int, in chars: [IndexedChar]) -> Bool {
        guard index > 0 else { return false }
        let prev = chars[index - 1]
        let curr = chars[index]
        return curr.isUppercaseASCII && prev.isLowercaseASCII
    }

    private func bestContiguousMatch(
        queryChars: [(char: Character, lower: String)],
        targetChars: [IndexedChar]
    ) -> FuzzyStringMatch? {
        let qLen = queryChars.count
        let tLen = targetChars.count
        guard qLen <= tLen else { return nil }

        var bestScore = Int.min
        var bestStart = -1

        for start in 0...(tLen - qLen) {
            var matched = true
            var exactCaseCount = 0
            for offset in 0..<qLen {
                let tc = targetChars[start + offset]
                let qc = queryChars[offset]
                if tc.lower != qc.lower {
                    matched = false
                    break
                }
                if tc.char == qc.char {
                    exactCaseCount += 1
                }
            }
            guard matched else { continue }

            let score: Int
            let isExactFull = (start == 0 && qLen == tLen)
            let isExactPrefix = (start == 0)
            let isWordBoundary = isWordOrComponentBoundary(at: start, in: targetChars)
            let isCamelBoundary = isCamelCaseBoundary(at: start, in: targetChars)

            let caseBonus = exactCaseCount * 10
            let lengthPenalty = min(tLen - qLen, 200)
            let positionPenalty = min(start * 4, 240)

            if isExactFull {
                score = Tier.exactMatch + caseBonus + (exactCaseCount == qLen ? 200 : 0)
            } else if isExactPrefix {
                score = Tier.exactPrefix + caseBonus - lengthPenalty
            } else if isWordBoundary {
                // Favor matching the last path component over earlier segments.
                let trailingBoost = (start + qLen == tLen) ? 120 : 0
                score = Tier.boundaryContiguous + caseBonus + trailingBoost - positionPenalty - lengthPenalty
            } else if isCamelBoundary {
                score = Tier.allBoundarySubsequence + 400 + caseBonus - positionPenalty - lengthPenalty
            } else {
                score = Tier.midContiguous + caseBonus - positionPenalty - lengthPenalty
            }

            if score > bestScore {
                bestScore = score
                bestStart = start
            }
        }

        guard bestStart >= 0 else { return nil }
        let range = targetChars[bestStart].start ..< targetChars[bestStart + qLen - 1].end
        return FuzzyStringMatch(score: bestScore, matchedRanges: [range])
    }

    private func bestSubsequenceMatch(
        queryChars: [(char: Character, lower: String)],
        targetChars: [IndexedChar]
    ) -> FuzzyStringMatch? {
        let qLen = queryChars.count
        let tLen = targetChars.count
        guard qLen > 0, qLen <= tLen else { return nil }

        let matchedIndices: [Int]
        if qLen * tLen <= 16_384 {
            matchedIndices = optimalDPSubsequence(queryChars: queryChars, targetChars: targetChars)
        } else {
            matchedIndices = greedySubsequence(queryChars: queryChars, targetChars: targetChars)
        }

        guard matchedIndices.count == qLen else { return nil }

        var alignmentBonus = 0
        var allAtBoundary = true
        var consecutiveRun = 0

        for i in 0..<qLen {
            let ti = matchedIndices[i]
            let tc = targetChars[ti]
            let qc = queryChars[i]

            let atStart = (ti == 0)
            let atWord = isWordOrComponentBoundary(at: ti, in: targetChars)
            let atCamel = isCamelCaseBoundary(at: ti, in: targetChars)
            let isConsecutive = (i > 0 && matchedIndices[i - 1] + 1 == ti)

            if atStart {
                alignmentBonus += 200
            } else if atWord {
                alignmentBonus += 160
            } else if atCamel {
                alignmentBonus += 140
            } else if !isConsecutive {
                allAtBoundary = false
            }

            if isConsecutive {
                consecutiveRun += 1
                alignmentBonus += 110 + min(consecutiveRun, 6) * 15
            } else {
                consecutiveRun = 0
                if i > 0 {
                    let gap = ti - matchedIndices[i - 1] - 1
                    alignmentBonus -= min(gap * 12, 120)
                }
            }

            if tc.char == qc.char {
                alignmentBonus += 10
            }
        }

        let firstOffsetPenalty = min(matchedIndices[0] * 3, 180)
        let lengthPenalty = min(tLen - qLen, 200)
        let baseTier = (allAtBoundary && qLen >= 2) ? Tier.allBoundarySubsequence : Tier.subsequence
        let totalScore = baseTier + alignmentBonus - firstOffsetPenalty - lengthPenalty

        let ranges = buildMergedRanges(indices: matchedIndices, targetChars: targetChars)
        return FuzzyStringMatch(score: totalScore, matchedRanges: ranges)
    }

    private func optimalDPSubsequence(
        queryChars: [(char: Character, lower: String)],
        targetChars: [IndexedChar]
    ) -> [Int] {
        let qLen = queryChars.count
        let tLen = targetChars.count
        let negInf = Int.min / 4

        var dp = Array(repeating: Array(repeating: negInf, count: tLen), count: qLen)
        var prev = Array(repeating: Array(repeating: -1, count: tLen), count: qLen)

        // Precompute position boundary bonus for each target char.
        var posBonus = Array(repeating: 0, count: tLen)
        for ti in 0..<tLen {
            if ti == 0 {
                posBonus[ti] = 200
            } else if isWordOrComponentBoundary(at: ti, in: targetChars) {
                posBonus[ti] = 160
            } else if isCamelCaseBoundary(at: ti, in: targetChars) {
                posBonus[ti] = 140
            }
        }

        // Row 0
        for ti in 0..<tLen {
            if targetChars[ti].lower == queryChars[0].lower {
                let exactCase = targetChars[ti].char == queryChars[0].char ? 10 : 0
                dp[0][ti] = posBonus[ti] + exactCase - min(ti * 3, 180)
            }
        }

        // Rows 1..<qLen
        for qi in 1..<qLen {
            let qc = queryChars[qi]
            for ti in qi..<tLen {
                guard targetChars[ti].lower == qc.lower else { continue }
                let exactCase = targetChars[ti].char == qc.char ? 10 : 0
                let base = posBonus[ti] + exactCase

                var bestVal = negInf
                var bestPrev = -1

                for pj in (qi - 1)..<ti {
                    let prevScore = dp[qi - 1][pj]
                    if prevScore <= negInf / 2 { continue }

                    let transition: Int
                    if pj + 1 == ti {
                        transition = 120
                    } else {
                        transition = -min((ti - pj - 1) * 12, 120)
                    }

                    let candidate = prevScore + base + transition
                    if candidate > bestVal {
                        bestVal = candidate
                        bestPrev = pj
                    }
                }

                dp[qi][ti] = bestVal
                prev[qi][ti] = bestPrev
            }
        }

        // Find best ending position in last row
        var bestEnd = -1
        var bestScore = negInf
        for ti in (qLen - 1)..<tLen {
            if dp[qLen - 1][ti] > bestScore {
                bestScore = dp[qLen - 1][ti]
                bestEnd = ti
            }
        }
        guard bestEnd >= 0 else { return [] }

        var path = Array(repeating: 0, count: qLen)
        var cur = bestEnd
        for qi in stride(from: qLen - 1, through: 0, by: -1) {
            path[qi] = cur
            cur = prev[qi][cur]
        }
        return path
    }

    private func greedySubsequence(
        queryChars: [(char: Character, lower: String)],
        targetChars: [IndexedChar]
    ) -> [Int] {
        var matched: [Int] = []
        matched.reserveCapacity(queryChars.count)
        var qi = 0
        for ti in 0..<targetChars.count where qi < queryChars.count {
            if targetChars[ti].lower == queryChars[qi].lower {
                matched.append(ti)
                qi += 1
            }
        }
        return matched.count == queryChars.count ? matched : []
    }

    private func buildMergedRanges(indices: [Int], targetChars: [IndexedChar]) -> [Range<String.Index>] {
        guard !indices.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var runStart = indices[0]
        var runEnd = indices[0]

        for idx in indices.dropFirst() {
            if idx == runEnd + 1 {
                runEnd = idx
            } else {
                ranges.append(targetChars[runStart].start ..< targetChars[runEnd].end)
                runStart = idx
                runEnd = idx
            }
        }
        ranges.append(targetChars[runStart].start ..< targetChars[runEnd].end)
        return ranges
    }

    private func mergeRanges(_ ranges: [Range<String.Index>], in text: String) -> [Range<String.Index>] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound {
                return lhs.lowerBound < rhs.lowerBound
            }
            return lhs.upperBound < rhs.upperBound
        }

        var merged: [Range<String.Index>] = []
        var current = sorted[0]
        for next in sorted.dropFirst() {
            if next.lowerBound <= current.upperBound {
                if next.upperBound > current.upperBound {
                    current = current.lowerBound ..< next.upperBound
                }
            } else {
                merged.append(current)
                current = next
            }
        }
        merged.append(current)
        // Defensive clamp (guaranteed already inside text)
        return merged.filter { $0.lowerBound >= text.startIndex && $0.upperBound <= text.endIndex && !$0.isEmpty }
    }

    // MARK: - Deterministic Ordering

    /// Default ordering when the search query is empty:
    /// open file managers first (active first, then source priority, then rank), then favorites, then recents.
    private static func defaultOrder(_ lhs: FolderEntry, _ rhs: FolderEntry) -> Bool {
        if lhs.source.isExternalFileManager != rhs.source.isExternalFileManager {
            return lhs.source.isExternalFileManager
        }
        if lhs.isActive != rhs.isActive {
            return lhs.isActive
        }
        if lhs.source.sortPriority != rhs.source.sortPriority {
            return lhs.source.sortPriority < rhs.source.sortPriority
        }
        if lhs.rank != rhs.rank {
            return lhs.rank < rhs.rank
        }
        return deterministicNamePathOrder(lhs, rhs)
    }

    /// Deterministic tie-breaker when two entries receive identical fuzzy scores.
    private static func tieBreakOrder(_ lhs: FolderEntry, _ rhs: FolderEntry) -> Bool {
        if lhs.isActive != rhs.isActive {
            return lhs.isActive
        }
        if lhs.source.sortPriority != rhs.source.sortPriority {
            return lhs.source.sortPriority < rhs.source.sortPriority
        }
        if lhs.rank != rhs.rank {
            return lhs.rank < rhs.rank
        }
        return deterministicNamePathOrder(lhs, rhs)
    }

    private static func deterministicNamePathOrder(_ lhs: FolderEntry, _ rhs: FolderEntry) -> Bool {
        let nameCmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
        if nameCmp != .orderedSame {
            return nameCmp == .orderedAscending
        }
        if lhs.path != rhs.path {
            return lhs.path < rhs.path
        }
        return lhs.id < rhs.id
    }
}
