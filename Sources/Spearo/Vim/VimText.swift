import Foundation

/// A text buffer indexed by grapheme clusters (the characters a user sees), with
/// conversions to the UTF-16 offsets that the Accessibility API uses.
struct VimText: Equatable {
    private(set) var chars: [Character]

    init(_ string: String) {
        chars = Array(string)
    }

    var string: String { String(chars) }
    var count: Int { chars.count }
    var isEmpty: Bool { chars.isEmpty }

    subscript(index: Int) -> Character { chars[index] }

    func char(at index: Int) -> Character? {
        index >= 0 && index < chars.count ? chars[index] : nil
    }

    func substring(_ range: Range<Int>) -> String {
        String(chars[clamped(range)])
    }

    mutating func replace(_ range: Range<Int>, with replacement: String) {
        chars.replaceSubrange(clamped(range), with: Array(replacement))
    }

    func clamped(_ range: Range<Int>) -> Range<Int> {
        let lower = max(0, min(range.lowerBound, count))
        let upper = max(lower, min(range.upperBound, count))
        return lower..<upper
    }

    // MARK: - Lines

    func isNewline(at index: Int) -> Bool {
        char(at: index)?.isNewline ?? false
    }

    /// Index of the first character of the line containing `index`.
    func lineStart(_ index: Int) -> Int {
        var i = max(0, min(index, count))
        while i > 0 && !chars[i - 1].isNewline { i -= 1 }
        return i
    }

    /// Index of the newline that ends the line containing `index`, or `count` for the last line.
    func lineEnd(_ index: Int) -> Int {
        var i = max(0, min(index, count))
        while i < count && !chars[i].isNewline { i += 1 }
        return i
    }

    /// End of the line including its trailing newline, if any.
    func lineEndIncludingNewline(_ index: Int) -> Int {
        let end = lineEnd(index)
        return end < count ? end + 1 : end
    }

    func nextLineStart(_ index: Int) -> Int? {
        let end = lineEnd(index)
        return end < count ? end + 1 : nil
    }

    func previousLineStart(_ index: Int) -> Int? {
        let start = lineStart(index)
        return start > 0 ? lineStart(start - 1) : nil
    }

    func isLineEmpty(_ index: Int) -> Bool {
        lineStart(index) == lineEnd(index)
    }

    /// True when `index` is the newline of an empty line.
    func isEmptyLine(at index: Int) -> Bool {
        isNewline(at: index) && (index == 0 || chars[index - 1].isNewline)
    }

    func column(_ index: Int) -> Int {
        index - lineStart(index)
    }

    /// Zero-based line number containing `index`.
    func lineNumber(_ index: Int) -> Int {
        var number = 0
        for i in 0..<max(0, min(index, count)) where chars[i].isNewline {
            number += 1
        }
        return number
    }

    var lineCount: Int { lineNumber(count) + 1 }

    /// Start index of the zero-based line `number`, clamped to the last line.
    func startOfLine(number: Int) -> Int {
        var start = 0
        var line = 0
        while line < number, let next = nextLineStart(start) {
            start = next
            line += 1
        }
        return start
    }

    func firstNonBlank(_ index: Int) -> Int {
        var i = lineStart(index)
        let end = lineEnd(index)
        while i < end && chars[i].isBlank { i += 1 }
        return i
    }

    func leadingWhitespace(_ index: Int) -> String {
        let start = lineStart(index)
        return substring(start..<firstNonBlank(index))
    }

    /// Clamps a cursor position to a valid normal-mode position: on a character, never on a
    /// line's trailing newline unless the line is empty.
    func clampNormal(_ index: Int) -> Int {
        let i = max(0, min(index, count))
        let start = lineStart(i)
        let end = lineEnd(i)
        return end > start ? min(i, end - 1) : start
    }

    // MARK: - UTF-16 conversion

    func utf16Offset(of index: Int) -> Int {
        var offset = 0
        for i in 0..<max(0, min(index, count)) {
            offset += chars[i].utf16.count
        }
        return offset
    }

    func index(ofUTF16 offset: Int) -> Int {
        var current = 0
        for (i, char) in chars.enumerated() {
            if current >= offset { return i }
            current += char.utf16.count
        }
        return count
    }

    func range(ofUTF16 range: NSRange) -> Range<Int> {
        let lower = index(ofUTF16: range.location)
        let upper = index(ofUTF16: range.location + range.length)
        return lower..<max(lower, upper)
    }

    func utf16Range(of range: Range<Int>) -> NSRange {
        let lower = utf16Offset(of: range.lowerBound)
        let upper = utf16Offset(of: range.upperBound)
        return NSRange(location: lower, length: upper - lower)
    }

    /// The smallest replacement that turns `old` into `new`: a range of `old` and the text to put there.
    static func minimalEdit(from old: VimText, to new: VimText) -> (range: Range<Int>, replacement: String) {
        let a = old.chars
        let b = new.chars
        var prefix = 0
        while prefix < a.count && prefix < b.count && a[prefix] == b[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < a.count - prefix && suffix < b.count - prefix
            && a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }
        return (prefix..<(a.count - suffix), String(b[prefix..<(b.count - suffix)]))
    }
}

extension Character {
    /// Whitespace that does not end a line.
    var isBlank: Bool { isWhitespace && !isNewline }

    var isWordCharacter: Bool { isLetter || isNumber || self == "_" }
}
