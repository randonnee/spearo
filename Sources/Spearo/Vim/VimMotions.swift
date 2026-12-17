import Foundation

/// What `/`, `?`, `*` and `#` look for. Patterns are literal text: Vim's regex syntax isn't supported.
struct VimSearchPattern: Equatable {
    var chars: [Character]
    var ignoreCase: Bool
    /// `*` and `#` on a keyword match it only where it isn't part of a longer keyword (Vim's `\<…\>`).
    var wholeWord = false
}

extension VimSearchPattern {
    /// A pattern typed after `/` or `?`. Case is ignored unless the pattern has an uppercase letter
    /// (Vim with 'ignorecase' and 'smartcase'); `\c` or `\C` anywhere in it forces either way.
    init(typed: String) {
        var chars = Array(typed)
        var forcedIgnoreCase: Bool?
        var i = 0
        while i + 1 < chars.count {
            if chars[i] == "\\" && (chars[i + 1] == "c" || chars[i + 1] == "C") {
                forcedIgnoreCase = chars[i + 1] == "c"
                chars.removeSubrange(i...(i + 1))
            } else {
                i += 1
            }
        }
        self.init(chars: chars, ignoreCase: forcedIgnoreCase ?? !chars.contains(where: \.isUppercase))
    }
}

/// Motion and text object primitives. Indices are grapheme positions in the buffer.
extension VimText {
    /// 0 = whitespace, 1 = keyword characters (or any non-blank for WORDs), 2 = punctuation.
    func wordClass(_ index: Int, big: Bool) -> Int {
        let char = chars[index]
        if char.isWhitespace { return 0 }
        if big { return 1 }
        return char.isWordCharacter ? 1 : 2
    }

    // MARK: - Word motions

    /// `w` / `W`: start of the next word. An empty line counts as a word.
    func wordForward(from index: Int, big: Bool) -> Int {
        var i = index
        guard i < count else { return count }
        if !chars[i].isWhitespace {
            let cls = wordClass(i, big: big)
            while i < count && wordClass(i, big: big) == cls { i += 1 }
        }
        while i < count && chars[i].isWhitespace {
            if chars[i].isNewline {
                i += 1
                if i < count && chars[i].isNewline { return i }
            } else {
                i += 1
            }
        }
        return i
    }

    /// `e` / `E`: end of the current or next word.
    func wordEndForward(from index: Int, big: Bool) -> Int {
        var i = index + 1
        while i < count && chars[i].isWhitespace { i += 1 }
        guard i < count else { return max(count - 1, 0) }
        let cls = wordClass(i, big: big)
        while i + 1 < count && wordClass(i + 1, big: big) == cls { i += 1 }
        return i
    }

    /// `b` / `B`: start of the current or previous word.
    func wordBackward(from index: Int, big: Bool) -> Int {
        var i = min(index, count) - 1
        guard i >= 0 else { return 0 }
        while i > 0 && chars[i].isWhitespace && !isEmptyLine(at: i) { i -= 1 }
        if chars[i].isWhitespace { return i }
        let cls = wordClass(i, big: big)
        while i > 0 && wordClass(i - 1, big: big) == cls { i -= 1 }
        return i
    }

    /// `ge` / `gE`: end of the previous word.
    func wordEndBackward(from index: Int, big: Bool) -> Int {
        var i = min(index, count)
        if i < count && !chars[i].isWhitespace {
            let cls = wordClass(i, big: big)
            while i >= 0 && wordClass(i, big: big) == cls { i -= 1 }
        } else {
            i -= 1
        }
        while i >= 0 && chars[i].isWhitespace {
            if isEmptyLine(at: i) { return i }
            i -= 1
        }
        return max(i, 0)
    }

    /// End of the word under the cursor (used by `cw`, which acts like `ce` but stays put on a word's last character).
    func endOfCurrentWord(from index: Int, big: Bool) -> Int {
        guard index < count, !chars[index].isWhitespace else { return index }
        let cls = wordClass(index, big: big)
        var i = index
        while i + 1 < count && wordClass(i + 1, big: big) == cls { i += 1 }
        return i
    }

    // MARK: - Line search

    /// `f`/`F` within the current line: position of the `count`th match of `target`.
    func find(_ target: Character, from index: Int, forward: Bool, count: Int) -> Int? {
        let start = lineStart(index)
        let end = lineEnd(index)
        var i = index
        var found = 0
        while true {
            i += forward ? 1 : -1
            if i < start || i >= end { return nil }
            if chars[i] == target {
                found += 1
                if found == count { return i }
            }
        }
    }

    // MARK: - Search

    /// `/`, `?`, `n`, `*`, …: start of the `count`th match after (or before) `index`, wrapping around
    /// the ends of the buffer like Vim's 'wrapscan'. A lone match under the cursor is found again.
    func search(_ pattern: VimSearchPattern, from index: Int, forward: Bool, count times: Int) -> Int? {
        let length = pattern.chars.count
        guard length > 0, length <= count else { return nil }
        let folded = pattern.ignoreCase ? pattern.chars.map { $0.lowercased() } : []

        func matches(at i: Int) -> Bool {
            for (offset, char) in pattern.chars.enumerated() {
                let candidate = chars[i + offset]
                if candidate == char { continue }
                if pattern.ignoreCase && candidate.lowercased() == folded[offset] { continue }
                return false
            }
            if pattern.wholeWord {
                if i > 0 && chars[i - 1].isWordCharacter { return false }
                if i + length < count && chars[i + length].isWordCharacter { return false }
            }
            return true
        }

        // Collecting every match first keeps a large count from rescanning the buffer once per step.
        let starts = (0...(count - length)).filter(matches(at:))
        guard !starts.isEmpty else { return nil }
        let steps = max(times, 1) - 1
        if forward {
            let first = starts.firstIndex { $0 > index } ?? starts.count
            return starts[(first + steps) % starts.count]
        }
        let first = starts.lastIndex { $0 < index } ?? -1
        let wrapped = (first - steps) % starts.count
        return starts[wrapped < 0 ? wrapped + starts.count : wrapped]
    }

    /// `*` / `#`: the keyword under or after `index` on its line, or failing that the run of other
    /// non-blank characters there, as Vim picks it. `keyword` says which, since only a keyword is
    /// matched as a whole word.
    func searchWord(at index: Int) -> (range: Range<Int>, keyword: Bool)? {
        let start = lineStart(index)
        let end = lineEnd(index)
        for (cls, keyword) in [(1, true), (2, false)] {
            var i = min(max(index, start), end)
            while i < end && wordClass(i, big: false) != cls { i += 1 }
            guard i < end else { continue }
            var lower = i
            var upper = i + 1
            while lower > start && wordClass(lower - 1, big: false) == cls { lower -= 1 }
            while upper < end && wordClass(upper, big: false) == cls { upper += 1 }
            return (lower..<upper, keyword)
        }
        return nil
    }

    // MARK: - Brackets

    private static let bracketPairs: [Character: (other: Character, forward: Bool)] = [
        "(": (")", true), "[": ("]", true), "{": ("}", true),
        ")": ("(", false), "]": ("[", false), "}": ("{", false),
    ]

    /// `%`: the bracket matching the first bracket at or after the cursor on the line.
    func matchingBracket(from index: Int) -> Int? {
        let end = lineEnd(index)
        var i = index
        while i < end && VimText.bracketPairs[chars[i]] == nil { i += 1 }
        guard i < end, let pair = VimText.bracketPairs[chars[i]] else { return nil }
        let bracket = chars[i]
        var depth = 0
        while i >= 0 && i < count {
            if chars[i] == bracket {
                depth += 1
            } else if chars[i] == pair.other {
                depth -= 1
                if depth == 0 { return i }
            }
            i += pair.forward ? 1 : -1
        }
        return nil
    }

    // MARK: - Paragraphs

    /// `}`: the next empty line after a run of non-empty lines, or the end of the buffer.
    func paragraphForward(from index: Int, count times: Int) -> Int {
        var line = lineStart(index)
        for _ in 0..<times {
            while isLineEmpty(line) {
                guard let next = nextLineStart(line) else { return count }
                line = next
            }
            while true {
                guard let next = nextLineStart(line) else { return count }
                line = next
                if isLineEmpty(line) { break }
            }
        }
        return line
    }

    /// `{`: the previous empty line before a run of non-empty lines, or the start of the buffer.
    func paragraphBackward(from index: Int, count times: Int) -> Int {
        var line = lineStart(index)
        for _ in 0..<times {
            while isLineEmpty(line) {
                guard let previous = previousLineStart(line) else { return 0 }
                line = previous
            }
            while true {
                guard let previous = previousLineStart(line) else { return 0 }
                line = previous
                if isLineEmpty(line) { break }
            }
        }
        return line
    }

    // MARK: - Text objects

    /// `iw` / `aw` / `iW` / `aW` on the current line.
    func wordObject(at index: Int, big: Bool, around: Bool) -> Range<Int>? {
        let start = lineStart(index)
        let end = lineEnd(index)
        guard end > start else { return nil }
        let i = min(index, end - 1)
        let cls = wordClass(i, big: big)
        var lower = i
        var upper = i + 1
        while lower > start && wordClass(lower - 1, big: big) == cls { lower -= 1 }
        while upper < end && wordClass(upper, big: big) == cls { upper += 1 }
        guard around else { return lower..<upper }

        if cls == 0 {
            // On whitespace: the whitespace plus the following word.
            if upper < end {
                let next = wordClass(upper, big: big)
                while upper < end && wordClass(upper, big: big) == next { upper += 1 }
            }
        } else if upper < end && chars[upper].isBlank {
            while upper < end && chars[upper].isBlank { upper += 1 }
        } else {
            // No trailing whitespace: take the leading whitespace instead (but not indentation).
            var leading = lower
            while leading > start && chars[leading - 1].isBlank { leading -= 1 }
            if leading > start { lower = leading }
        }
        return lower..<upper
    }

    /// `i"` / `a"` (and `'`, `` ` ``) on the current line.
    func quoteObject(at index: Int, quote: Character, around: Bool) -> Range<Int>? {
        let start = lineStart(index)
        let end = lineEnd(index)
        var quotes: [Int] = []
        var i = start
        while i < end {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == quote { quotes.append(i) }
            i += 1
        }

        var pair: (open: Int, close: Int)?
        var q = 0
        while q + 1 < quotes.count {
            let open = quotes[q]
            let close = quotes[q + 1]
            if (index >= open && index <= close) || open > index {
                pair = (open, close)
                break
            }
            q += 2
        }
        guard let pair else { return nil }
        guard around else { return (pair.open + 1)..<pair.close }

        var lower = pair.open
        var upper = pair.close + 1
        if upper < end && chars[upper].isBlank {
            while upper < end && chars[upper].isBlank { upper += 1 }
        } else {
            while lower > start && chars[lower - 1].isBlank { lower -= 1 }
        }
        return lower..<upper
    }

    /// `i(` / `a(` and friends; `count` selects an outer pair. Inner blocks that span lines are
    /// linewise, like Vim.
    func bracketObject(at index: Int, open: Character, close: Character, around: Bool, count: Int = 1) -> (range: Range<Int>, linewise: Bool)? {
        guard self.count > 0 else { return nil }
        let index = min(index, self.count - 1)

        func enclosingOpen(from start: Int) -> Int? {
            var depth = 0
            var i = start
            while i >= 0 {
                if chars[i] == close {
                    depth += 1
                } else if chars[i] == open {
                    if depth == 0 { return i }
                    depth -= 1
                }
                i -= 1
            }
            return nil
        }

        var openIndex: Int?
        if chars[index] == open {
            openIndex = index
        } else {
            openIndex = enclosingOpen(from: chars[index] == close ? index - 1 : index)
        }
        for _ in 1..<max(count, 1) {
            guard let current = openIndex else { break }
            openIndex = enclosingOpen(from: current - 1)
        }
        guard let openIndex else { return nil }

        var closeIndex: Int?
        var depth = 0
        var i = openIndex
        while i < self.count {
            if chars[i] == open {
                depth += 1
            } else if chars[i] == close {
                depth -= 1
                if depth == 0 {
                    closeIndex = i
                    break
                }
            }
            i += 1
        }
        guard let closeIndex else { return nil }

        if around { return (openIndex..<(closeIndex + 1), false) }

        var lower = openIndex + 1
        if lower < closeIndex && chars[lower].isNewline {
            let closeLine = lineStart(closeIndex)
            let onlyBlankBeforeClose = (closeLine..<closeIndex).allSatisfy { chars[$0].isBlank }
            if onlyBlankBeforeClose && closeLine > lower {
                if closeLine > lower + 1 {
                    return ((lower + 1)..<closeLine, true)
                }
                return ((lower + 1)..<(lower + 1), false)
            }
            lower += 1
        }
        return (lower..<closeIndex, false)
    }

    /// `ip` / `ap`: whole lines of the current paragraph (or run of empty lines).
    func paragraphObject(at index: Int, around: Bool) -> Range<Int> {
        let empty = isLineEmpty(index)
        var first = lineStart(index)
        var last = first
        while let previous = previousLineStart(first), isLineEmpty(previous) == empty {
            first = previous
        }
        while let next = nextLineStart(last), next < count, isLineEmpty(next) == empty {
            last = next
        }
        if around {
            while let next = nextLineStart(last), next < count, isLineEmpty(next) != empty {
                last = next
            }
        }
        return first..<lineEndIncludingNewline(last)
    }
}
