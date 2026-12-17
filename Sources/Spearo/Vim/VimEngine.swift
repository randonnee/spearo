import Foundation

/// Where yanked and deleted text goes.
protocol VimRegister: AnyObject {
    func write(_ text: String, linewise: Bool)
    func read() -> (text: String, linewise: Bool)?
}

final class VimMemoryRegister: VimRegister {
    private var value: (text: String, linewise: Bool)?

    func write(_ text: String, linewise: Bool) {
        value = (text, linewise)
    }

    func read() -> (text: String, linewise: Bool)? {
        value
    }
}

enum VimEffect: Equatable {
    case undo(Int)
    case redo(Int)
}

/// What the host should do after a key press.
struct VimUpdate: Equatable {
    /// The new buffer contents, when the command changed the text.
    var text: VimText?
    /// The selection to show, in grapheme indices of the (new) buffer.
    var selection: Range<Int>
    /// False when the key should go through to the app unchanged.
    var consumed = true
    var effect: VimEffect?
}

/// A vim state machine that works on a plain text buffer and a selection.
///
/// The host reads the focused field's text and selection, passes each key in, and writes back the
/// returned text and selection. In normal mode the selection is a one-character "block cursor";
/// in visual modes it is the visual selection.
final class VimEngine {
    private(set) var mode: VimMode = .insert
    private(set) var pendingKeys: [VimKey] = []

    /// Single-line fields treat `o`/`O` like `A`/`I`, and let Enter and Tab through.
    var isMultiline = true

    let register: VimRegister

    private var text = VimText("")
    private var cursor = 0
    private var anchor = 0
    private var desiredColumn: Int?
    private var lastFind: (kind: FindKind, char: Character)?
    private var lastSearch: (pattern: VimSearchPattern, forward: Bool)?
    /// While a search pattern is being typed, the match it would go to, shown as the selection like
    /// Vim's 'incsearch'. The field then shows this instead of the cursor.
    private var searchPreview: Range<Int>?
    private var lastChange: RecordedChange?
    private var insertRecording: InsertRecording?
    private var isReplaying = false

    private struct RecordedChange {
        var keys: [VimKey]
        var insertedText: String?
    }

    private struct InsertRecording {
        var keys: [VimKey]
        var startText: VimText
    }

    init(register: VimRegister) {
        self.register = register
    }

    var pendingDescription: String {
        VimParser.describe(pendingKeys)
    }

    // MARK: - Host entry points

    /// Leave insert mode (Escape). Like Vim, the cursor steps back onto the last typed character.
    func enterNormalMode(text input: VimText, selection: Range<Int>) -> VimUpdate {
        text = input
        finishInsertRecording()
        pendingKeys = []
        searchPreview = nil
        desiredColumn = nil
        if selection.count > 0 {
            mode = .visual
            anchor = selection.lowerBound
            cursor = selection.upperBound - 1
        } else {
            mode = .normal
            let caret = min(selection.lowerBound, text.count)
            cursor = text.clampNormal(caret > text.lineStart(caret) ? caret - 1 : caret)
        }
        return VimUpdate(text: nil, selection: currentSelection())
    }

    /// Process a key in normal or visual mode.
    func handle(_ key: VimKey, text input: VimText, selection: Range<Int>) -> VimUpdate {
        text = input
        guard mode != .insert else {
            return VimUpdate(text: nil, selection: selection, consumed: false)
        }
        sync(selection: selection)
        searchPreview = nil

        if key == .escape || key == .ctrl("[") || key == .ctrl("c") {
            if !pendingKeys.isEmpty {
                pendingKeys = []
            } else if mode == .visual || mode == .visualLine {
                mode = .normal
                cursor = text.clampNormal(cursor)
            } else {
                return passThroughUpdate()
            }
            return makeUpdate(original: input, effect: nil)
        }

        if mode == .normal, pendingKeys.isEmpty, !isMultiline, key == .enter || key == .tab {
            return passThroughUpdate()
        }

        pendingKeys.append(key)
        var effect: VimEffect?
        switch VimParser.parse(pendingKeys, visual: mode != .normal) {
        case .incomplete:
            searchPreview = searchPreviewSelection()
        case .invalid:
            pendingKeys = []
        case .complete(let count, let command):
            let keys = pendingKeys
            pendingKeys = []
            effect = execute(command, count: count, keys: keys)
        }
        return makeUpdate(original: input, effect: effect)
    }

    /// A key the engine doesn't handle (e.g. a Cmd shortcut) is about to go to the app. In normal
    /// mode the block cursor collapses to a caret so the app doesn't act on a one-character selection.
    func prepareForPassThrough(text input: VimText, selection: Range<Int>) -> VimUpdate {
        text = input
        guard mode != .insert else {
            return VimUpdate(text: nil, selection: selection, consumed: false)
        }
        sync(selection: selection)
        pendingKeys = []
        searchPreview = nil
        return passThroughUpdate()
    }

    /// Re-derive the cursor from the field after the app changed it (undo, paste, mouse clicks).
    func resync(text input: VimText, selection: Range<Int>, forceNormal: Bool) -> VimUpdate {
        text = input
        if forceNormal && mode != .insert {
            mode = .normal
            pendingKeys = []
            cursor = text.clampNormal(selection.lowerBound)
        } else {
            sync(selection: selection)
        }
        searchPreview = searchPreviewSelection()
        return VimUpdate(text: nil, selection: searchPreview ?? currentSelection())
    }

    /// Back to insert mode without touching the text, e.g. when focus moves to another field.
    func reset() {
        mode = .insert
        pendingKeys = []
        searchPreview = nil
        insertRecording = nil
        desiredColumn = nil
    }

    /// Forget the text typed since the last insert command, e.g. because focus moved elsewhere.
    func discardInsertRecording() {
        insertRecording = nil
    }

    // MARK: - Selection bookkeeping

    private func currentSelection() -> Range<Int> {
        switch mode {
        case .insert:
            return cursor..<cursor
        case .normal:
            if cursor < text.count && !text[cursor].isNewline {
                return cursor..<(cursor + 1)
            }
            return cursor..<cursor
        case .visual:
            let lower = min(anchor, cursor)
            let upper = max(anchor, cursor)
            return lower..<max(lower, min(upper + 1, text.count))
        case .visualLine:
            let lower = text.lineStart(min(anchor, cursor))
            let upper = text.lineEndIncludingNewline(max(anchor, cursor))
            return lower..<upper
        }
    }

    /// Reconcile our cursor with the field's actual selection, which the user may have changed.
    private func sync(selection: Range<Int>) {
        anchor = min(anchor, text.count)
        cursor = min(cursor, text.count)
        // The field is showing the match of a search being typed, not the cursor: nothing to reconcile.
        if searchPreview != nil { return }
        let selection = text.clamped(selection)
        switch mode {
        case .insert:
            cursor = selection.lowerBound
        case .normal:
            if selection.count > 1 {
                // Text selected with the mouse or a shortcut: act on it like a visual selection.
                mode = .visual
                anchor = selection.lowerBound
                cursor = selection.upperBound - 1
                pendingKeys = []
            } else {
                let position = text.clampNormal(selection.lowerBound)
                if position != cursor { desiredColumn = nil }
                cursor = position
            }
        case .visual, .visualLine:
            guard selection != currentSelection() else { return }
            pendingKeys = []
            if selection.isEmpty {
                mode = .normal
                cursor = text.clampNormal(selection.lowerBound)
            } else {
                mode = .visual
                anchor = selection.lowerBound
                cursor = selection.upperBound - 1
            }
        }
    }

    private func makeUpdate(original: VimText, effect: VimEffect?) -> VimUpdate {
        if mode == .normal { cursor = text.clampNormal(cursor) }
        return VimUpdate(
            text: text == original ? nil : text,
            selection: searchPreview ?? currentSelection(),
            consumed: true,
            effect: effect
        )
    }

    /// While the pending keys are a search being typed (`/fo`, `d?fo`, `v/fo`): the match it would go
    /// to, or in visual mode the selection extended to it.
    private func searchPreviewSelection() -> Range<Int>? {
        guard mode != .insert, !pendingKeys.isEmpty,
              // Pressing Enter now would complete the search, so parsing with it shows what's being typed.
              case .complete(let count, let command) = VimParser.parse(pendingKeys + [.enter], visual: mode != .normal)
        else { return nil }
        let motion: Motion
        switch command {
        case .move(let m), .operate(_, .motion(let m)): motion = m
        default: return nil
        }
        guard case .search(let typed, let forward) = motion else { return nil }
        let pattern = VimSearchPattern(typed: typed)
        guard let match = text.search(pattern, from: cursor, forward: forward, count: count ?? 1) else { return nil }
        switch mode {
        case .visual:
            return min(anchor, match)..<min(max(anchor, match) + 1, text.count)
        case .visualLine:
            return text.lineStart(min(anchor, match))..<text.lineEndIncludingNewline(max(anchor, match))
        default:
            return match..<(match + pattern.chars.count)
        }
    }

    private func passThroughUpdate() -> VimUpdate {
        let selection = mode == .normal ? cursor..<cursor : currentSelection()
        return VimUpdate(text: nil, selection: selection, consumed: false)
    }

    // MARK: - Commands

    private func execute(_ command: VimCommand, count: Int?, keys: [VimKey]) -> VimEffect? {
        switch command {
        case .move(let motion):
            moveCursor(motion, count: count)
        case .operate(let op, let target):
            if operate(op, target: target, count: count), op != .yank {
                record(keys)
            }
        case .normal(let action):
            return perform(action, count: count, keys: keys)
        case .visual(let action):
            perform(action, count: count)
        case .selectObject(let object, let around):
            selectObject(object, around: around, count: count)
        }
        return nil
    }

    private func record(_ keys: [VimKey]) {
        guard !isReplaying else { return }
        if mode == .insert {
            insertRecording = InsertRecording(keys: keys, startText: text)
            lastChange = RecordedChange(keys: keys, insertedText: "")
        } else {
            insertRecording = nil
            lastChange = RecordedChange(keys: keys, insertedText: nil)
        }
    }

    private func finishInsertRecording() {
        guard let recording = insertRecording else { return }
        insertRecording = nil
        let edit = VimText.minimalEdit(from: recording.startText, to: text)
        lastChange = RecordedChange(keys: recording.keys, insertedText: edit.replacement)
    }

    private func moveCursor(_ motion: Motion, count: Int?) {
        guard let result = evaluate(motion, count: count, from: cursor, forOperator: false) else { return }
        cursor = text.clampNormal(result.target)
        switch motion {
        case .up, .down: break
        case .lineEnd: desiredColumn = Int.max
        default: desiredColumn = nil
        }
    }

    // MARK: Motions

    private enum MotionKind {
        case exclusive, inclusive, linewise
    }

    private struct MotionResult {
        var target: Int
        var kind: MotionKind
    }

    private func evaluate(_ motion: Motion, count: Int?, from start: Int, forOperator: Bool) -> MotionResult? {
        let n = max(count ?? 1, 1)
        switch motion {
        case .left:
            let target = max(text.lineStart(start), start - n)
            if forOperator && target == start { return nil }
            return MotionResult(target: target, kind: .exclusive)

        case .right:
            let end = text.lineEnd(start)
            let limit = forOperator ? end : max(text.lineStart(start), end - 1)
            let target = min(start + n, limit)
            if forOperator && target == start { return nil }
            return MotionResult(target: max(target, start), kind: .exclusive)

        case .up, .down:
            let column = desiredColumn ?? text.column(start)
            desiredColumn = column
            var line = text.lineStart(start)
            var moved = 0
            for _ in 0..<n {
                let next = motion == .down ? text.nextLineStart(line) : text.previousLineStart(line)
                guard let next else { break }
                line = next
                moved += 1
            }
            if moved == 0 {
                return forOperator ? nil : MotionResult(target: start, kind: .linewise)
            }
            let end = text.lineEnd(line)
            let target = column == Int.max ? max(line, end - 1) : min(line + column, end)
            return MotionResult(target: target, kind: .linewise)

        case .wordForward(let big):
            var target = start
            for _ in 0..<n { target = text.wordForward(from: target, big: big) }
            return MotionResult(target: target, kind: .exclusive)

        case .wordEnd(let big):
            var target = start
            for _ in 0..<n { target = text.wordEndForward(from: target, big: big) }
            return MotionResult(target: target, kind: .inclusive)

        case .wordBackward(let big):
            var target = start
            for _ in 0..<n { target = text.wordBackward(from: target, big: big) }
            return MotionResult(target: target, kind: .exclusive)

        case .wordEndBackward(let big):
            var target = start
            for _ in 0..<n { target = text.wordEndBackward(from: target, big: big) }
            return MotionResult(target: target, kind: .inclusive)

        case .lineStart:
            return MotionResult(target: text.lineStart(start), kind: .exclusive)

        case .firstNonBlank:
            return MotionResult(target: text.firstNonBlank(start), kind: .exclusive)

        case .lineEnd:
            var line = text.lineStart(start)
            for _ in 1..<n {
                guard let next = text.nextLineStart(line) else { break }
                line = next
            }
            return MotionResult(target: text.lineEnd(line), kind: .exclusive)

        case .firstLine, .lastLine:
            let defaultLine = motion == .firstLine ? 0 : text.lineCount - 1
            let line = text.startOfLine(number: max((count ?? defaultLine + 1) - 1, 0))
            return MotionResult(target: text.firstNonBlank(line), kind: .linewise)

        case .find(let kind, let char):
            lastFind = (kind, char)
            return findTarget(kind, char, count: n, from: start, repeating: false)

        case .repeatFind(let reverse):
            guard let lastFind else { return nil }
            return findTarget(reverse ? lastFind.kind.reversed : lastFind.kind, lastFind.char, count: n, from: start, repeating: true)

        case .matchingBracket:
            guard let target = text.matchingBracket(from: start) else { return nil }
            return MotionResult(target: target, kind: .inclusive)

        case .paragraphForward:
            return MotionResult(target: text.paragraphForward(from: start, count: n), kind: .exclusive)

        case .paragraphBackward:
            return MotionResult(target: text.paragraphBackward(from: start, count: n), kind: .exclusive)

        case .currentLineFirstNonBlank, .nextLineFirstNonBlank, .previousLineFirstNonBlank:
            let steps = motion == .currentLineFirstNonBlank ? n - 1 : n
            var line = text.lineStart(start)
            var moved = 0
            for _ in 0..<steps {
                let next = motion == .previousLineFirstNonBlank ? text.previousLineStart(line) : text.nextLineStart(line)
                guard let next else { break }
                line = next
                moved += 1
            }
            if forOperator && moved == 0 && steps > 0 { return nil }
            return MotionResult(target: text.firstNonBlank(line), kind: .linewise)

        case .search(let typed, let forward):
            // An empty pattern (`/⏎`) searches for the last one again, in the new direction.
            let typedPattern = VimSearchPattern(typed: typed)
            guard let pattern = typedPattern.chars.isEmpty ? lastSearch?.pattern : typedPattern else { return nil }
            lastSearch = (pattern, forward)
            return searchTarget(pattern, forward: forward, count: n, from: start)

        case .repeatSearch(let reverse):
            guard let lastSearch else { return nil }
            return searchTarget(lastSearch.pattern, forward: lastSearch.forward != reverse, count: n, from: start)

        case .searchWord(let forward, let wholeWord):
            guard let word = text.searchWord(at: start) else { return nil }
            // Vim's `*` ignores case under 'ignorecase' even with 'smartcase'.
            let pattern = VimSearchPattern(
                chars: Array(text.chars[word.range]),
                ignoreCase: true,
                wholeWord: wholeWord && word.keyword
            )
            lastSearch = (pattern, forward)
            // Searching from the start of the word skips the word itself, like Vim.
            return searchTarget(pattern, forward: forward, count: n, from: word.range.lowerBound)
        }
    }

    private func searchTarget(_ pattern: VimSearchPattern, forward: Bool, count: Int, from start: Int) -> MotionResult? {
        guard let target = text.search(pattern, from: start, forward: forward, count: count) else { return nil }
        return MotionResult(target: target, kind: .exclusive)
    }

    private func findTarget(_ kind: FindKind, _ char: Character, count: Int, from start: Int, repeating: Bool) -> MotionResult? {
        switch kind {
        case .forward:
            guard let i = text.find(char, from: start, forward: true, count: count) else { return nil }
            return MotionResult(target: i, kind: .inclusive)
        case .backward:
            guard let i = text.find(char, from: start, forward: false, count: count) else { return nil }
            return MotionResult(target: i, kind: .exclusive)
        case .tillForward:
            guard let i = text.find(char, from: repeating ? start + 1 : start, forward: true, count: count) else { return nil }
            return MotionResult(target: i - 1, kind: .inclusive)
        case .tillBackward:
            guard let i = text.find(char, from: repeating ? start - 1 : start, forward: false, count: count) else { return nil }
            return MotionResult(target: i + 1, kind: .exclusive)
        }
    }

    // MARK: Operators

    private func operate(_ op: Operator, target: OperatorTarget, count: Int?) -> Bool {
        let start = cursor
        let range: Range<Int>
        let linewise: Bool
        switch target {
        case .line:
            var last = text.lineStart(start)
            for _ in 1..<max(count ?? 1, 1) {
                guard let next = text.nextLineStart(last) else { break }
                last = next
            }
            range = text.lineStart(start)..<text.lineEndIncludingNewline(last)
            linewise = true
        case .textObject(let object, let around):
            guard let result = textObjectRange(object, around: around, at: start, count: count) else { return false }
            (range, linewise) = result
        case .motion(let motion):
            guard let result = motionRange(op, motion, count: count, from: start) else { return false }
            (range, linewise) = result
        }
        apply(op, range: range, linewise: linewise, from: start)
        return true
    }

    private func motionRange(_ op: Operator, _ motion: Motion, count: Int?, from start: Int) -> (Range<Int>, Bool)? {
        // `cw` on a word changes to the end of the word, like `ce`.
        if op == .change, case .wordForward(let big) = motion, start < text.count, !text[start].isWhitespace {
            var end = text.endOfCurrentWord(from: start, big: big)
            for _ in 1..<max(count ?? 1, 1) { end = text.wordEndForward(from: end, big: big) }
            return (start..<min(end + 1, text.count), false)
        }

        guard var result = evaluate(motion, count: count, from: start, forOperator: true) else { return nil }

        // `dw` on the last word of a line stops at the end of that line.
        if case .wordForward = motion, result.target > start, text.lineStart(result.target) != text.lineStart(start) {
            var last = result.target - 1
            while last > start && text[last].isWhitespace { last -= 1 }
            if !text[last].isWhitespace {
                result.target = text.lineEnd(last)
            } else if text.lineEnd(start) > start {
                result.target = text.lineEnd(start)
            }
        }

        let lower = min(start, result.target)
        var upper = max(start, result.target)
        switch result.kind {
        case .linewise:
            return (text.lineStart(lower)..<text.lineEndIncludingNewline(upper), true)
        case .inclusive:
            return (lower..<min(upper + 1, text.count), false)
        case .exclusive:
            // `:help exclusive`: an exclusive motion ending in column 0 stops at the end of the previous line,
            // and becomes linewise when it also started at or before the first non-blank.
            if upper > lower && text.lineStart(upper) == upper {
                upper -= 1
                if lower <= text.firstNonBlank(lower) {
                    return (text.lineStart(lower)..<text.lineEndIncludingNewline(upper), true)
                }
            }
            return (lower..<upper, false)
        }
    }

    private func textObjectRange(_ object: TextObject, around: Bool, at index: Int, count: Int?) -> (Range<Int>, Bool)? {
        switch object {
        case .word(let big):
            return text.wordObject(at: index, big: big, around: around).map { ($0, false) }
        case .quote(let quote):
            return text.quoteObject(at: index, quote: quote, around: around).map { ($0, false) }
        case .bracket(let open, let close):
            return text.bracketObject(at: index, open: open, close: close, around: around, count: count ?? 1)
                .map { ($0.range, $0.linewise) }
        case .paragraph:
            return (text.paragraphObject(at: index, around: around), true)
        }
    }

    private func apply(_ op: Operator, range rawRange: Range<Int>, linewise: Bool, from start: Int) {
        let range = text.clamped(rawRange)
        if !range.isEmpty, [.yank, .delete, .change].contains(op) {
            register.write(registerText(range, linewise: linewise), linewise: linewise)
        }
        switch op {
        case .yank:
            if linewise {
                cursor = range.lowerBound == text.lineStart(start) ? start : range.lowerBound
            } else {
                cursor = min(start, range.lowerBound)
            }
            mode = .normal

        case .delete:
            if linewise {
                var deleted = range
                // Deleting the last line(s): take the newline before them instead of after.
                if deleted.upperBound == text.count, deleted.lowerBound > 0,
                   deleted.isEmpty || !text.isNewline(at: deleted.upperBound - 1) {
                    deleted = (deleted.lowerBound - 1)..<deleted.upperBound
                }
                text.replace(deleted, with: "")
                cursor = text.firstNonBlank(min(deleted.lowerBound, text.count))
            } else {
                text.replace(range, with: "")
                cursor = range.lowerBound
            }
            mode = .normal

        case .change:
            if linewise {
                let indent = text.leadingWhitespace(range.lowerBound)
                var end = range.upperBound
                if end > range.lowerBound && text.isNewline(at: end - 1) { end -= 1 }
                text.replace(range.lowerBound..<end, with: indent)
                cursor = range.lowerBound + indent.count
            } else {
                text.replace(range, with: "")
                cursor = range.lowerBound
            }
            mode = .insert

        case .indent, .outdent:
            shiftLines(range, outdent: op == .outdent)
            cursor = text.firstNonBlank(range.lowerBound)
            mode = .normal

        case .toggleCase, .lowercase, .uppercase:
            text.replace(range, with: transformCase(text.substring(range), op))
            cursor = linewise ? start : range.lowerBound
            mode = .normal
        }
        if mode == .normal { cursor = text.clampNormal(cursor) }
    }

    private func registerText(_ range: Range<Int>, linewise: Bool) -> String {
        let value = text.substring(range)
        return linewise && !value.hasSuffix("\n") ? value + "\n" : value
    }

    private func transformCase(_ value: String, _ op: Operator) -> String {
        switch op {
        case .lowercase: return value.lowercased()
        case .uppercase: return value.uppercased()
        default: return String(value.map { $0.isUppercase ? Character($0.lowercased()) : Character($0.uppercased()) })
        }
    }

    private var indentUnit: String {
        var lineStart = 0
        while lineStart < text.count {
            if text[lineStart] == "\t" { return "\t" }
            guard let next = text.nextLineStart(lineStart) else { break }
            lineStart = next
        }
        return "    "
    }

    private func shiftLines(_ range: Range<Int>, outdent: Bool, times: Int = 1) {
        var starts: [Int] = []
        var line = text.lineStart(range.lowerBound)
        while true {
            starts.append(line)
            guard let next = text.nextLineStart(line), next < range.upperBound else { break }
            line = next
        }
        let unit = String(repeating: indentUnit, count: times)
        for start in starts.reversed() {
            if outdent {
                for _ in 0..<times {
                    if text.char(at: start) == "\t" {
                        text.replace(start..<(start + 1), with: "")
                    } else {
                        var spaces = 0
                        while spaces < 4 && text.char(at: start + spaces) == " " { spaces += 1 }
                        text.replace(start..<(start + spaces), with: "")
                    }
                }
            } else if !text.isLineEmpty(start) {
                text.replace(start..<start, with: unit)
            }
        }
    }

    // MARK: Normal mode actions

    private func perform(_ action: NormalAction, count: Int?, keys: [VimKey]) -> VimEffect? {
        let n = max(count ?? 1, 1)
        let start = cursor
        switch action {
        case .deleteChar:
            let end = min(start + n, text.lineEnd(start))
            guard end > start else { return nil }
            apply(.delete, range: start..<end, linewise: false, from: start)
            record(keys)

        case .deleteCharBefore:
            let lower = max(text.lineStart(start), start - n)
            guard lower < start else { return nil }
            apply(.delete, range: lower..<start, linewise: false, from: start)
            record(keys)

        case .substitute:
            apply(.change, range: start..<min(start + n, text.lineEnd(start)), linewise: false, from: start)
            record(keys)

        case .substituteLine:
            _ = operate(.change, target: .line, count: count)
            record(keys)

        case .deleteToEnd:
            _ = operate(.delete, target: .motion(.lineEnd), count: count)
            record(keys)

        case .changeToEnd:
            _ = operate(.change, target: .motion(.lineEnd), count: count)
            record(keys)

        case .yankLine:
            _ = operate(.yank, target: .line, count: count)

        case .pasteAfter, .pasteBefore:
            if paste(before: action == .pasteBefore, count: n) {
                record(keys)
            }

        case .undo:
            return .undo(n)

        case .redo:
            return .redo(n)

        case .insert:
            mode = .insert
            record(keys)

        case .append:
            if !text.isLineEmpty(start) {
                cursor = min(start + 1, text.lineEnd(start))
            }
            mode = .insert
            record(keys)

        case .insertAtLineStart:
            cursor = text.firstNonBlank(start)
            mode = .insert
            record(keys)

        case .appendAtLineEnd:
            cursor = text.lineEnd(start)
            mode = .insert
            record(keys)

        case .openBelow:
            if isMultiline {
                let end = text.lineEnd(start)
                let indent = text.leadingWhitespace(start)
                text.replace(end..<end, with: "\n" + indent)
                cursor = end + 1 + indent.count
            } else {
                cursor = text.lineEnd(start)
            }
            mode = .insert
            record(keys)

        case .openAbove:
            if isMultiline {
                let lineStart = text.lineStart(start)
                let indent = text.leadingWhitespace(start)
                text.replace(lineStart..<lineStart, with: indent + "\n")
                cursor = lineStart + indent.count
            } else {
                cursor = text.firstNonBlank(start)
            }
            mode = .insert
            record(keys)

        case .replaceChar(let char):
            let end = start + n
            guard end <= text.lineEnd(start) else { return nil }
            text.replace(start..<end, with: String(repeating: String(char), count: n))
            cursor = end - 1
            record(keys)

        case .toggleCaseChar:
            let end = min(start + n, text.lineEnd(start))
            guard end > start else { return nil }
            text.replace(start..<end, with: transformCase(text.substring(start..<end), .toggleCase))
            cursor = text.clampNormal(end)
            record(keys)

        case .join(let spaces):
            if join(lines: max(n, 2), from: start, spaces: spaces) {
                record(keys)
            }

        case .visual:
            mode = .visual
            anchor = start

        case .visualLine:
            mode = .visualLine
            anchor = start

        case .repeatLast:
            repeatLastChange(count: count)
        }
        return nil
    }

    private func paste(before: Bool, count n: Int) -> Bool {
        guard let content = register.read(), !content.text.isEmpty else { return false }
        var value = content.text
        var linewise = content.linewise
        if !isMultiline {
            value = value.split(whereSeparator: \.isNewline).joined(separator: " ")
            linewise = false
        }
        let start = cursor
        if linewise {
            let line = value.hasSuffix("\n") ? value : value + "\n"
            let block = String(repeating: line, count: n)
            if before {
                let at = text.lineStart(start)
                text.replace(at..<at, with: block)
                cursor = text.firstNonBlank(at)
            } else if let next = text.nextLineStart(start) {
                text.replace(next..<next, with: block)
                cursor = text.firstNonBlank(next)
            } else {
                let end = text.count
                text.replace(end..<end, with: "\n" + block.dropLast())
                cursor = text.firstNonBlank(end + 1)
            }
        } else {
            let block = String(repeating: value, count: n)
            let at = before || text.isLineEmpty(start) ? start : min(start + 1, text.lineEnd(start))
            text.replace(at..<at, with: block)
            cursor = at + VimText(block).count - 1
        }
        cursor = text.clampNormal(cursor)
        return true
    }

    @discardableResult
    private func join(lines: Int, from start: Int, spaces: Bool) -> Bool {
        var joinPoint: Int?
        for _ in 1..<lines {
            let end = text.lineEnd(start)
            guard end < text.count else { break }
            if spaces {
                var next = end + 1
                while next < text.count && text[next].isBlank { next += 1 }
                let nextChar = text.char(at: next)
                let lineIsEmpty = end == text.lineStart(start)
                let endsWithBlank = end > 0 && text[end - 1].isBlank
                let insertSpace = !(nextChar == nil || nextChar!.isNewline || nextChar == ")" || lineIsEmpty || endsWithBlank)
                text.replace(end..<next, with: insertSpace ? " " : "")
                joinPoint = insertSpace ? end : max(end - 1, text.lineStart(start))
            } else {
                text.replace(end..<(end + 1), with: "")
                joinPoint = max(end - 1, text.lineStart(start))
            }
        }
        guard let joinPoint else { return false }
        cursor = text.clampNormal(joinPoint)
        return true
    }

    private func repeatLastChange(count: Int?) {
        guard let change = lastChange else { return }
        var keys = change.keys
        if let count {
            var stream = VimKeyStream(keys)
            _ = stream.readCount()
            keys = String(count).map { VimKey.char($0) } + keys[stream.position...]
        }
        guard case .complete(let parsedCount, let command) = VimParser.parse(keys, visual: false) else { return }
        isReplaying = true
        defer { isReplaying = false }
        _ = execute(command, count: parsedCount, keys: keys)
        if mode == .insert {
            let inserted = change.insertedText ?? ""
            text.replace(cursor..<cursor, with: inserted)
            cursor += VimText(inserted).count
            mode = .normal
            cursor = text.clampNormal(cursor > text.lineStart(cursor) ? cursor - 1 : cursor)
        }
    }

    // MARK: Visual mode

    private func perform(_ action: VisualAction, count: Int?) {
        let linewise = mode == .visualLine
        let selection = currentSelection()
        let lower = min(anchor, cursor)
        let upper = max(anchor, cursor)
        let lines = text.lineStart(lower)..<text.lineEndIncludingNewline(upper)
        let n = max(count ?? 1, 1)

        switch action {
        case .swapEnds:
            swap(&anchor, &cursor)
        case .delete:
            apply(.delete, range: selection, linewise: linewise, from: lower)
        case .deleteLines:
            apply(.delete, range: lines, linewise: true, from: lower)
        case .change:
            apply(.change, range: selection, linewise: linewise, from: lower)
        case .changeLines:
            apply(.change, range: lines, linewise: true, from: lower)
        case .yank:
            apply(.yank, range: selection, linewise: linewise, from: lower)
        case .yankLines:
            apply(.yank, range: lines, linewise: true, from: lower)
        case .paste:
            pasteOverSelection(selection, linewise: linewise)
        case .indent, .outdent:
            shiftLines(lines, outdent: action == .outdent, times: n)
            cursor = text.firstNonBlank(lines.lowerBound)
            mode = .normal
        case .toggleCase:
            apply(.toggleCase, range: selection, linewise: false, from: lower)
        case .lowercase:
            apply(.lowercase, range: selection, linewise: false, from: lower)
        case .uppercase:
            apply(.uppercase, range: selection, linewise: false, from: lower)
        case .join(let spaces):
            let lineCount = text.lineNumber(upper) - text.lineNumber(lower) + 1
            join(lines: max(lineCount, 2), from: lower, spaces: spaces)
            mode = .normal
        case .replace(let char):
            let replaced = String(text.substring(selection).map { $0.isNewline ? $0 : char })
            text.replace(selection, with: replaced)
            cursor = selection.lowerBound
            mode = .normal
        case .insert:
            cursor = linewise ? text.firstNonBlank(lower) : lower
            mode = .insert
        case .append:
            cursor = linewise ? text.lineEnd(upper) : min(upper + 1, text.count)
            mode = .insert
        case .toggleVisual:
            mode = mode == .visual ? .normal : .visual
        case .toggleVisualLine:
            mode = mode == .visualLine ? .normal : .visualLine
        }
        if mode == .normal { cursor = text.clampNormal(cursor) }
    }

    private func pasteOverSelection(_ selection: Range<Int>, linewise: Bool) {
        guard let content = register.read() else {
            mode = .normal
            return
        }
        let replaced = registerText(selection, linewise: linewise)
        var value = content.text
        if !isMultiline {
            value = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        } else if linewise {
            if !value.hasSuffix("\n") && text.isNewline(at: selection.upperBound - 1) { value += "\n" }
        } else if content.linewise {
            value = "\n" + (value.hasSuffix("\n") ? value : value + "\n")
        }
        text.replace(selection, with: value)
        register.write(replaced, linewise: linewise)
        mode = .normal
        if linewise || (content.linewise && isMultiline) {
            cursor = text.firstNonBlank(linewise ? selection.lowerBound : selection.lowerBound + 1)
        } else {
            cursor = selection.lowerBound + max(VimText(value).count - 1, 0)
        }
    }

    private func selectObject(_ object: TextObject, around: Bool, count: Int?) {
        guard let (range, linewise) = textObjectRange(object, around: around, at: cursor, count: count),
              !range.isEmpty else { return }
        anchor = range.lowerBound
        cursor = range.upperBound - 1
        if linewise {
            mode = .visualLine
        } else if mode == .visualLine {
            mode = .visual
        }
    }
}
