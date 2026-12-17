import Foundation

enum VimMode: Equatable {
    case insert
    case normal
    case visual
    case visualLine

    var label: String {
        switch self {
        case .insert: return "INSERT"
        case .normal: return "NORMAL"
        case .visual: return "VISUAL"
        case .visualLine: return "V-LINE"
        }
    }
}

/// A key press as the vim engine sees it.
enum VimKey: Equatable {
    case char(Character)
    case ctrl(Character)
    case escape
    case enter
    case backspace
    case delete
    case tab
    case left
    case right
    case up
    case down

    var display: String {
        switch self {
        case .char(let c): return String(c)
        case .ctrl(let c): return "^" + String(c).uppercased()
        case .escape: return "⎋"
        case .enter: return "⏎"
        case .backspace: return "⌫"
        case .delete: return "⌦"
        case .tab: return "⇥"
        case .left: return "←"
        case .right: return "→"
        case .up: return "↑"
        case .down: return "↓"
        }
    }
}

enum FindKind: Equatable {
    case forward       // f
    case backward      // F
    case tillForward   // t
    case tillBackward  // T

    var reversed: FindKind {
        switch self {
        case .forward: return .backward
        case .backward: return .forward
        case .tillForward: return .tillBackward
        case .tillBackward: return .tillForward
        }
    }
}

enum Motion: Equatable {
    case left, right, up, down
    case wordForward(big: Bool)
    case wordEnd(big: Bool)
    case wordBackward(big: Bool)
    case wordEndBackward(big: Bool)
    case lineStart
    case firstNonBlank
    case lineEnd
    case firstLine          // gg (count = line number)
    case lastLine           // G (count = line number)
    case find(FindKind, Character)
    case repeatFind(reverse: Bool)
    case matchingBracket
    case paragraphForward
    case paragraphBackward
    case currentLineFirstNonBlank   // _
    case nextLineFirstNonBlank      // + and Enter
    case previousLineFirstNonBlank  // -
    case search(String, forward: Bool)              // /pattern⏎ and ?pattern⏎ (an empty pattern reuses the last one)
    case repeatSearch(reverse: Bool)                // n and N
    case searchWord(forward: Bool, wholeWord: Bool) // * and # (whole word), g* and g#
}

enum TextObject: Equatable {
    case word(big: Bool)
    case quote(Character)
    case bracket(Character, Character)
    case paragraph
}

enum Operator: Equatable {
    case delete, change, yank, indent, outdent, toggleCase, lowercase, uppercase
}

enum OperatorTarget: Equatable {
    case motion(Motion)
    case textObject(TextObject, around: Bool)
    case line
}

enum NormalAction: Equatable {
    case deleteChar, deleteCharBefore
    case substitute, substituteLine
    case deleteToEnd, changeToEnd, yankLine
    case pasteAfter, pasteBefore
    case undo, redo
    case insert, append, insertAtLineStart, appendAtLineEnd, openBelow, openAbove
    case replaceChar(Character)
    case toggleCaseChar
    case join(spaces: Bool)
    case visual, visualLine
    case repeatLast
}

enum VisualAction: Equatable {
    case swapEnds
    case delete, deleteLines
    case change, changeLines
    case yank, yankLines
    case paste
    case indent, outdent
    case toggleCase, lowercase, uppercase
    case join(spaces: Bool)
    case replace(Character)
    case insert, append
    case toggleVisual, toggleVisualLine
}

enum VimCommand: Equatable {
    case move(Motion)
    case operate(Operator, OperatorTarget)
    case normal(NormalAction)
    case visual(VisualAction)
    case selectObject(TextObject, around: Bool)
}

enum VimParseResult: Equatable {
    case incomplete
    case invalid
    case complete(count: Int?, command: VimCommand)
}

struct VimKeyStream {
    let keys: [VimKey]
    var position = 0

    init(_ keys: [VimKey]) {
        self.keys = keys
    }

    func peek(_ offset: Int = 0) -> VimKey? {
        position + offset < keys.count ? keys[position + offset] : nil
    }

    mutating func next() -> VimKey? {
        guard position < keys.count else { return nil }
        defer { position += 1 }
        return keys[position]
    }

    mutating func advance(_ n: Int = 1) {
        position += n
    }

    /// Reads a count prefix. A leading `0` is the line-start motion, not a count.
    mutating func readCount() -> Int? {
        var value: Int?
        while case .char(let c)? = peek(), c.isASCII, let digit = c.wholeNumberValue, digit != 0 || value != nil {
            value = min((value ?? 0) * 10 + digit, 99_999)
            position += 1
        }
        return value
    }
}

/// Turns a sequence of keys into a vim command, or reports that more keys are needed.
enum VimParser {
    static func parse(_ keys: [VimKey], visual: Bool) -> VimParseResult {
        visual ? parseVisual(keys) : parseNormal(keys)
    }

    /// Pending keys as the mode badge shows them: as typed, except that a search shows its pattern as
    /// edited so far (`d/fo`, not `d/foo⌫`).
    static func describe(_ keys: [VimKey]) -> String {
        // Nothing before a search can be a literal `/` or `?`: as the target of `f`, `t` or `r` it
        // would have completed the command.
        guard let start = keys.firstIndex(where: { $0 == .char("/") || $0 == .char("?") }) else {
            return keys.map(\.display).joined()
        }
        let prefix = keys[...start].map(\.display).joined()
        var stream = VimKeyStream(Array(keys[(start + 1)...]))
        guard case .typing(let pattern) = readPattern(&stream) else { return prefix }
        return prefix + String(pattern)
    }

    private static func parseNormal(_ keys: [VimKey]) -> VimParseResult {
        var stream = VimKeyStream(keys)
        let count = stream.readCount()
        guard let key = stream.peek() else { return .incomplete }

        // Operators (d, c, y, >, <, g~, gu, gU)
        var op: Operator?
        var opLength = 1
        var doubled: VimKey = key
        switch key {
        case .char("d"): op = .delete
        case .char("c"): op = .change
        case .char("y"): op = .yank
        case .char(">"): op = .indent
        case .char("<"): op = .outdent
        case .char("g"):
            guard let second = stream.peek(1) else { return .incomplete }
            opLength = 2
            doubled = second
            switch second {
            case .char("~"): op = .toggleCase
            case .char("u"): op = .lowercase
            case .char("U"): op = .uppercase
            case .char("J"): return .complete(count: count, command: .normal(.join(spaces: false)))
            default: break
            }
        default:
            break
        }

        if let op {
            stream.advance(opLength)
            let total = multiply(count, stream.readCount())
            guard let next = stream.peek() else { return .incomplete }

            // A doubled operator (dd, cc, yy, >>, g~~, gugu, ...) works on whole lines.
            if next == doubled {
                return .complete(count: total, command: .operate(op, .line))
            }
            if opLength == 2, next == .char("g") {
                guard let after = stream.peek(1) else { return .incomplete }
                if after == doubled {
                    return .complete(count: total, command: .operate(op, .line))
                }
            }
            if next == .char("i") || next == .char("a") {
                stream.advance()
                guard let objectKey = stream.next() else { return .incomplete }
                guard let object = textObject(for: objectKey) else { return .invalid }
                return .complete(count: total, command: .operate(op, .textObject(object, around: next == .char("a"))))
            }
            switch parseMotion(&stream) {
            case .incomplete: return .incomplete
            case .invalid: return .invalid
            case .motion(let motion): return .complete(count: total, command: .operate(op, .motion(motion)))
            }
        }

        let actionStart = stream.position
        stream.advance()
        let action: NormalAction?
        switch key {
        case .char("x"), .delete: action = .deleteChar
        case .char("X"): action = .deleteCharBefore
        case .char("s"): action = .substitute
        case .char("S"): action = .substituteLine
        case .char("D"): action = .deleteToEnd
        case .char("C"): action = .changeToEnd
        case .char("Y"): action = .yankLine
        case .char("p"): action = .pasteAfter
        case .char("P"): action = .pasteBefore
        case .char("u"): action = .undo
        case .ctrl("r"): action = .redo
        case .char("i"): action = .insert
        case .char("a"): action = .append
        case .char("I"): action = .insertAtLineStart
        case .char("A"): action = .appendAtLineEnd
        case .char("o"): action = .openBelow
        case .char("O"): action = .openAbove
        case .char("~"): action = .toggleCaseChar
        case .char("J"): action = .join(spaces: true)
        case .char("v"): action = .visual
        case .char("V"): action = .visualLine
        case .char("."): action = .repeatLast
        case .char("r"):
            guard let replacement = stream.next() else { return .incomplete }
            guard case .char(let c) = replacement else { return .invalid }
            action = .replaceChar(c)
        default:
            action = nil
        }
        if let action {
            return .complete(count: count, command: .normal(action))
        }

        stream.position = actionStart
        switch parseMotion(&stream) {
        case .incomplete: return .incomplete
        case .invalid: return .invalid
        case .motion(let motion): return .complete(count: count, command: .move(motion))
        }
    }

    private static func parseVisual(_ keys: [VimKey]) -> VimParseResult {
        var stream = VimKeyStream(keys)
        let count = stream.readCount()
        guard let key = stream.peek() else { return .incomplete }

        switch key {
        case .char("i"), .char("a"):
            stream.advance()
            guard let objectKey = stream.next() else { return .incomplete }
            guard let object = textObject(for: objectKey) else { return .invalid }
            return .complete(count: count, command: .selectObject(object, around: key == .char("a")))
        case .char("r"):
            guard let replacement = stream.peek(1) else { return .incomplete }
            guard case .char(let c) = replacement else { return .invalid }
            return .complete(count: count, command: .visual(.replace(c)))
        case .char("g"):
            guard let second = stream.peek(1) else { return .incomplete }
            let action: VisualAction?
            switch second {
            case .char("J"): action = .join(spaces: false)
            case .char("~"): action = .toggleCase
            case .char("u"): action = .lowercase
            case .char("U"): action = .uppercase
            default: action = nil
            }
            if let action {
                return .complete(count: count, command: .visual(action))
            }
        default:
            break
        }

        let action: VisualAction?
        switch key {
        case .char("o"), .char("O"): action = .swapEnds
        case .char("d"), .char("x"), .delete: action = .delete
        case .char("X"), .char("D"): action = .deleteLines
        case .char("c"), .char("s"): action = .change
        case .char("C"), .char("S"), .char("R"): action = .changeLines
        case .char("y"): action = .yank
        case .char("Y"): action = .yankLines
        case .char("p"), .char("P"): action = .paste
        case .char(">"): action = .indent
        case .char("<"): action = .outdent
        case .char("~"): action = .toggleCase
        case .char("u"): action = .lowercase
        case .char("U"): action = .uppercase
        case .char("J"): action = .join(spaces: true)
        case .char("I"): action = .insert
        case .char("A"): action = .append
        case .char("v"): action = .toggleVisual
        case .char("V"): action = .toggleVisualLine
        default: action = nil
        }
        if let action {
            return .complete(count: count, command: .visual(action))
        }

        switch parseMotion(&stream) {
        case .incomplete: return .incomplete
        case .invalid: return .invalid
        case .motion(let motion): return .complete(count: count, command: .move(motion))
        }
    }

    private enum MotionParse {
        case motion(Motion)
        case incomplete
        case invalid
    }

    private static func parseMotion(_ stream: inout VimKeyStream) -> MotionParse {
        guard let key = stream.next() else { return .incomplete }
        switch key {
        case .char("h"), .left, .backspace, .ctrl("h"): return .motion(.left)
        case .char("l"), .right, .char(" "): return .motion(.right)
        case .char("j"), .down, .ctrl("n"), .ctrl("j"): return .motion(.down)
        case .char("k"), .up, .ctrl("p"): return .motion(.up)
        case .char("w"): return .motion(.wordForward(big: false))
        case .char("W"): return .motion(.wordForward(big: true))
        case .char("e"): return .motion(.wordEnd(big: false))
        case .char("E"): return .motion(.wordEnd(big: true))
        case .char("b"): return .motion(.wordBackward(big: false))
        case .char("B"): return .motion(.wordBackward(big: true))
        case .char("0"): return .motion(.lineStart)
        case .char("^"): return .motion(.firstNonBlank)
        case .char("$"): return .motion(.lineEnd)
        case .char("G"): return .motion(.lastLine)
        case .char(";"): return .motion(.repeatFind(reverse: false))
        case .char(","): return .motion(.repeatFind(reverse: true))
        case .char("%"): return .motion(.matchingBracket)
        case .char("}"): return .motion(.paragraphForward)
        case .char("{"): return .motion(.paragraphBackward)
        case .char("_"): return .motion(.currentLineFirstNonBlank)
        case .char("+"), .enter: return .motion(.nextLineFirstNonBlank)
        case .char("-"): return .motion(.previousLineFirstNonBlank)
        case .char("n"): return .motion(.repeatSearch(reverse: false))
        case .char("N"): return .motion(.repeatSearch(reverse: true))
        case .char("*"): return .motion(.searchWord(forward: true, wholeWord: true))
        case .char("#"), .char("£"): return .motion(.searchWord(forward: false, wholeWord: true))
        case .char("/"), .char("?"):
            switch readPattern(&stream) {
            case .typing: return .incomplete
            case .cancelled: return .invalid
            case .entered(let pattern): return .motion(.search(String(pattern), forward: key == .char("/")))
            }
        case .char("f"), .char("F"), .char("t"), .char("T"):
            guard let target = stream.next() else { return .incomplete }
            guard case .char(let c) = target else { return .invalid }
            let kind: FindKind
            switch key {
            case .char("f"): kind = .forward
            case .char("F"): kind = .backward
            case .char("t"): kind = .tillForward
            default: kind = .tillBackward
            }
            return .motion(.find(kind, c))
        case .char("g"):
            guard let second = stream.next() else { return .incomplete }
            switch second {
            case .char("g"): return .motion(.firstLine)
            case .char("e"): return .motion(.wordEndBackward(big: false))
            case .char("E"): return .motion(.wordEndBackward(big: true))
            case .char("j"), .down: return .motion(.down)
            case .char("k"), .up: return .motion(.up)
            case .char("0"): return .motion(.lineStart)
            case .char("^"): return .motion(.firstNonBlank)
            case .char("$"): return .motion(.lineEnd)
            case .char("*"): return .motion(.searchWord(forward: true, wholeWord: false))
            case .char("#"), .char("£"): return .motion(.searchWord(forward: false, wholeWord: false))
            default: return .invalid
            }
        default:
            return .invalid
        }
    }

    private enum PatternParse {
        case typing([Character])
        case entered([Character])
        case cancelled
    }

    /// Reads the pattern typed after `/` or `?` up to Enter, applying Vim's command-line edits:
    /// Backspace (which cancels the search when the pattern is already empty), Ctrl-W, Ctrl-U.
    private static func readPattern(_ stream: inout VimKeyStream) -> PatternParse {
        var pattern: [Character] = []
        while let key = stream.next() {
            switch key {
            case .enter, .ctrl("j"):
                return .entered(pattern)
            case .backspace, .ctrl("h"):
                guard !pattern.isEmpty else { return .cancelled }
                pattern.removeLast()
            case .ctrl("w"):
                while pattern.last?.isWhitespace == true { pattern.removeLast() }
                if let last = pattern.last {
                    let keyword = last.isWordCharacter
                    while let c = pattern.last, !c.isWhitespace, c.isWordCharacter == keyword { pattern.removeLast() }
                }
            case .ctrl("u"):
                pattern.removeAll()
            case .char(let c):
                pattern.append(c)
            default:
                // Arrows, Tab and other control keys: no history or in-pattern cursor movement.
                break
            }
        }
        return .typing(pattern)
    }

    private static func textObject(for key: VimKey) -> TextObject? {
        guard case .char(let c) = key else { return nil }
        switch c {
        case "w": return .word(big: false)
        case "W": return .word(big: true)
        case "\"", "'", "`": return .quote(c)
        case "(", ")", "b": return .bracket("(", ")")
        case "[", "]": return .bracket("[", "]")
        case "{", "}", "B": return .bracket("{", "}")
        case "<", ">": return .bracket("<", ">")
        case "p": return .paragraph
        default: return nil
        }
    }

    private static func multiply(_ a: Int?, _ b: Int?) -> Int? {
        switch (a, b) {
        case (nil, nil): return nil
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (let a?, let b?): return min(a * b, 99_999)
        }
    }
}
