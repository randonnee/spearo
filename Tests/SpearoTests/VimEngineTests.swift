import XCTest
@testable import Spearo

/// Plays the part of the app hosting a text field: applies engine updates and types text in insert mode.
private final class VimHarness {
    let register = VimMemoryRegister()
    let engine: VimEngine
    var text: VimText
    var selection: Range<Int>
    var undoCount = 0
    var redoCount = 0
    var lastConsumed = true

    /// `marked` contains a `|` before the character under the cursor.
    init(_ marked: String, multiline: Bool = true) {
        let parts = marked.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        precondition(parts.count == 2, "mark the cursor with |")
        let cursor = VimText(String(parts[0])).count
        text = VimText(String(parts[0]) + String(parts[1]))
        selection = cursor..<cursor
        engine = VimEngine(register: register)
        engine.isMultiline = multiline
        _ = engine.enterNormalMode(text: text, selection: selection)
        apply(engine.resync(text: text, selection: cursor..<(cursor + 1), forceNormal: true))
    }

    var cursor: Int { selection.lowerBound }

    var marked: String {
        text.substring(0..<cursor) + "|" + text.substring(cursor..<text.count)
    }

    func type(_ notation: String) {
        for key in Self.keys(notation) {
            press(key)
        }
    }

    private func press(_ key: VimKey) {
        guard engine.mode == .insert else {
            let update = engine.handle(key, text: text, selection: selection)
            lastConsumed = update.consumed
            apply(update)
            switch update.effect {
            case .undo(let n)?: undoCount += n
            case .redo(let n)?: redoCount += n
            case nil: break
            }
            return
        }

        switch key {
        case .escape:
            apply(engine.enterNormalMode(text: text, selection: selection))
        case .char(let c):
            insert(String(c))
        case .enter:
            insert("\n")
        case .backspace:
            if selection.isEmpty, selection.lowerBound > 0 {
                text.replace((selection.lowerBound - 1)..<selection.lowerBound, with: "")
                selection = (selection.lowerBound - 1)..<(selection.lowerBound - 1)
            }
        default:
            break
        }
    }

    private func insert(_ value: String) {
        text.replace(selection, with: value)
        let caret = selection.lowerBound + VimText(value).count
        selection = caret..<caret
    }

    private func apply(_ update: VimUpdate) {
        if let newText = update.text { text = newText }
        selection = update.selection
    }

    static func keys(_ notation: String) -> [VimKey] {
        let chars = Array(notation)
        var keys: [VimKey] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "<", let close = chars[i...].firstIndex(of: ">") {
                let name = String(chars[(i + 1)..<close])
                let named: VimKey?
                switch name {
                case "Esc": named = .escape
                case "CR": named = .enter
                case "BS": named = .backspace
                case "Del": named = .delete
                case "Tab": named = .tab
                case "Left": named = .left
                case "Right": named = .right
                case "Up": named = .up
                case "Down": named = .down
                default: named = name.hasPrefix("C-") && name.count == 3 ? .ctrl(name.last!) : nil
                }
                if let named {
                    keys.append(named)
                    i = close + 1
                    continue
                }
            }
            keys.append(.char(chars[i]))
            i += 1
        }
        return keys
    }
}

final class VimEngineTests: XCTestCase {
    private func check(
        _ start: String,
        _ keys: String,
        _ expected: String,
        mode: VimMode = .normal,
        multiline: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let harness = VimHarness(start, multiline: multiline)
        harness.type(keys)
        XCTAssertEqual(harness.marked, expected, "keys: \(keys)", file: file, line: line)
        XCTAssertEqual(harness.engine.mode, mode, "keys: \(keys)", file: file, line: line)
    }

    // MARK: - Motions

    func testWordMotions() {
        check("|hello world foo", "w", "hello |world foo")
        check("|hello world foo", "2w", "hello world |foo")
        check("hello world |foo", "b", "hello |world foo")
        check("|hello world", "e", "hell|o world")
        check("|foo.bar baz", "w", "foo|.bar baz")
        check("|foo.bar baz", "W", "foo.bar |baz")
        check("foo.bar |baz", "B", "|foo.bar baz")
        check("foo ba|r", "ge", "fo|o bar")
        check("|foo\n\nbar", "w", "foo\n|\nbar")
    }

    func testLineMotions() {
        check("hello |world", "0", "|hello world")
        check("hello |world", "$", "hello worl|d")
        check("   foo |bar", "^", "   |foo bar")
        check("|foo\nbar\nbaz", "G", "foo\nbar\n|baz")
        check("foo\nbar\n|baz", "gg", "|foo\nbar\nbaz")
        check("|foo\nbar\nbaz", "2G", "foo\n|bar\nbaz")
    }

    func testVerticalMotionKeepsColumn() {
        check("ab|cdef\nxy\nabcdef", "j", "abcdef\nx|y\nabcdef")
        check("ab|cdef\nxy\nabcdef", "jj", "abcdef\nxy\nab|cdef")
        check("abcdef\nxy\nab|cdef", "2k", "ab|cdef\nxy\nabcdef")
        check("ab|c\nlonger", "$j", "abc\nlonge|r")
        check("|abc", "j", "|abc")
    }

    func testFindMotions() {
        check("|a,b,c,d", "f,", "a|,b,c,d")
        check("|a,b,c,d", "f,;", "a,b|,c,d")
        check("|a,b,c,d", "2f,", "a,b|,c,d")
        check("|a,b,c,d", "f,;,", "a|,b,c,d")
        check("|abc,d", "t,", "ab|c,d")
        check("|xx,yy,zz", "t,;", "xx,y|y,zz")
        check("a,b,|c", "F,", "a,b|,c")
        check("a,bc|d", "T,", "a,|bcd")
        check("|abc", "fz", "|abc")
    }

    func testBracketAndParagraphMotions() {
        check("|(a [b] c)", "%", "(a [b] c|)")
        check("(a [b] c|)", "%", "|(a [b] c)")
        check("|a\nb\n\nc\nd", "}", "a\nb\n|\nc\nd")
        check("a\nb\n\nc\n|d", "{", "a\nb\n|\nc\nd")
    }

    // MARK: - Search

    func testSearch() {
        check("|foo bar foo baz", "/foo<CR>", "foo bar |foo baz")
        check("|foo bar foo baz", "/foo<CR>n", "|foo bar foo baz")
        check("foo bar |foo baz", "?bar<CR>", "foo |bar foo baz")
        check("|a x a x a", "2/a<CR>", "a x a x |a")
        check("|a x a x a", "/a<CR>N", "|a x a x a")
        check("a b a b |a", "?a<CR>n", "|a b a b a")
        check("a b a b |a", "?a<CR>N", "a b a b |a")
        check("|a\nb\na", "/a<CR>", "a\nb\n|a")
        check("|😀a 😀b", "/😀b<CR>", "😀a |😀b")
        check("|foo", "/zz<CR>", "|foo")
        check("|foo bar", "/bar<CR>", "foo |bar", multiline: false)
    }

    func testSearchCase() {
        check("|x Foo foo", "/foo<CR>", "x |Foo foo")
        check("|x foo Foo", "/Foo<CR>", "x foo |Foo")
        check("|x Foo foo", "/foo\\C<CR>", "x Foo |foo")
        check("|x foo FOO", "/\\cFOO<CR>", "x |foo FOO")
    }

    func testEmptySearchReusesLastPattern() {
        check("|a b a b", "/b<CR>/<CR>", "a b a |b")
        check("|a b a b", "/b<CR>?<CR>", "a b a |b")
        check("|a b a b", "/<CR>", "|a b a b")
    }

    func testSearchWithOperators() {
        check("|foo bar baz", "d/baz<CR>", "|baz")
        check("|foo bar baz", "c/ba<CR>X<Esc>", "|Xbar baz")
        check("|a1 a2 a3", "/a<CR>dn", "a1 |a3")
        check("|ab;cd;ef", "d/;<CR>.", "|;ef")
        check("|foo\nbar\nbaz", "d/baz<CR>", "|baz")
        check("|foo bar baz", "v/baz<CR>d", "|az")
    }

    func testStarAndHash() {
        check("|foo bar foo", "*", "foo bar |foo")
        check("foo bar f|oo", "#", "|foo bar foo")
        check("|foo food foo", "*", "foo food |foo")
        check("|foo food foo", "g*", "foo |food foo")
        check("|foo Foo", "*", "foo |Foo")
        check("|  foo x foo", "*", "  foo x |foo")
        check("a |== b", "*", "a == |b")
        check("|== ==", "*", "== |==")
        check("|foo food foo foo", "*n", "foo food foo |foo")
        check("foo x foo x |foo", "#n", "|foo x foo x foo")
        check("|a a a a", "2*", "a a |a a")
        check("|foo bar foo", "d*", "|foo")
    }

    func testSearchPreviewWhileTyping() {
        let harness = VimHarness("|foo bar baz")
        harness.type("/ba")
        XCTAssertEqual(harness.selection, 4..<6, "the match is selected while typing")
        XCTAssertEqual(harness.engine.pendingDescription, "/ba")
        harness.type("z")
        XCTAssertEqual(harness.selection, 8..<11)
        harness.type("<BS><BS>ar")
        XCTAssertEqual(harness.selection, 4..<7)
        XCTAssertEqual(harness.engine.pendingDescription, "/bar")
        harness.type("<Esc>")
        XCTAssertEqual(harness.selection, 0..<1, "Escape cancels the search")
        XCTAssertEqual(harness.engine.mode, .normal)

        harness.type("/baz<CR>")
        XCTAssertEqual(harness.marked, "foo bar |baz")
        XCTAssertEqual(harness.selection, 8..<9)
        XCTAssertEqual(harness.engine.mode, .normal)

        let visual = VimHarness("|foo bar baz")
        visual.type("v/ba")
        XCTAssertEqual(visual.selection, 0..<5)
        XCTAssertEqual(visual.engine.mode, .visual)

        let pending = VimHarness("|foo bar baz")
        pending.type("d/zz")
        XCTAssertEqual(pending.selection, 0..<1, "no match: the cursor stays")
        XCTAssertEqual(pending.engine.pendingDescription, "d/zz")
    }

    func testSearchPatternEditing() {
        let harness = VimHarness("|foo")
        harness.type("/foo bar<C-w>")
        XCTAssertEqual(harness.engine.pendingDescription, "/foo ")
        harness.type("<C-u>")
        XCTAssertEqual(harness.engine.pendingDescription, "/")
        harness.type("<BS>")
        XCTAssertEqual(harness.engine.pendingDescription, "", "Backspace on an empty pattern cancels")
        check("|abc", "/<BS>x", "|bc")
    }

    // MARK: - Operators

    func testChangeInnerWord() {
        check("foo b|ar baz", "ciwqux<Esc>", "foo qu|x baz")
        check("foo b|ar baz", "ciwqux", "foo qux| baz", mode: .insert)
    }

    func testDeleteWordObjects() {
        check("foo b|ar baz", "diw", "foo | baz")
        check("foo b|ar baz", "daw", "foo |baz")
        check("foo b|ar", "daw", "fo|o")
        check("foo b|ar baz", "diW", "foo | baz")
    }

    func testDeleteWord() {
        check("|foo bar", "dw", "|bar")
        check("foo |bar\nbaz", "dw", "foo| \nbaz")
        check("|foo bar", "de", "| bar")
        check("|a b c d", "d2w", "|c d")
        check("|a b c d", "2dw", "|c d")
    }

    func testChangeWord() {
        check("|foo bar", "cwx<Esc>", "|x bar")
        check("fo|o bar", "cwx<Esc>", "fo|x bar")
        check("|foo bar baz", "c2wx<Esc>", "|x baz")
    }

    func testToEndOfLine() {
        check("foo |bar", "Cxyz<Esc>", "foo xy|z")
        check("foo |bar", "D", "foo| ")
        check("foo |bar", "d$", "foo| ")
        check("foo |bar", "d0", "|bar")
    }

    func testDeleteLines() {
        check("a\n|b\nc", "dd", "a\n|c")
        check("a\nb\n|c", "dd", "a\n|b")
        check("|abc", "dd", "|")
        check("|a\nb\nc", "2dd", "|c")
        check("a\n|b\nc", "dj", "|a")
        check("a\n|b\nc", "dG", "|a")
        check("a\n|b\nc", "dgg", "|c")
        check("|a\nb\n\nc", "d}", "|\nc")
        check("a\n|b\n\nc", "dap", "|c")
    }

    func testChangeLineKeepsIndent() {
        check("    fo|o", "ccx<Esc>", "    |x")
        check("  ab|c\nd", "Sx<Esc>", "  |x\nd")
    }

    func testQuoteObjects() {
        check("say \"he|llo\" now", "ci\"x<Esc>", "say \"|x\" now")
        check("say \"he|llo\" now", "da\"", "say |now")
        check("|say 'hi' now", "di'", "say '|' now")
    }

    func testBracketObjects() {
        check("f(a, |b) + c", "ci(x<Esc>", "f(|x) + c")
        check("f|(a, b)", "di(", "f(|)")
        check("f(a, (|b))", "di(", "f(a, (|))")
        check("f(a, (|b))", "2di(", "f(|)")
        check("( (a)(|b) )", "2di(", "(|)")
        check("x = [1, |2]", "ca[0<Esc>", "x = |0")
        check("x = {a: |1}", "diB", "x = {|}")
        check("if {\n    fo|o\n}", "ci{x<Esc>", "if {\n    |x\n}")
        check("if {\n    fo|o\n}", "di{", "if {\n|}")
    }

    func testCaseAndIndentOperators() {
        check("foo b|ar", "gUiw", "foo |BAR")
        check("|FOO bar", "guu", "|foo bar")
        check("|abc", "~~", "AB|c")
        check("|foo", ">>", "    |foo")
        check("    |foo", "<<", "|foo")
        check("|a\nb", ">j", "    |a\n    b")
        check("\t|a\n\tb", "<<", "|a\n\tb")
    }

    // MARK: - Normal mode commands

    func testDeleteChars() {
        check("|abcdef", "3x", "|def")
        check("abc|d", "2X", "a|d")
        check("a\n|\nb", "x", "a\n|\nb")
        check("ab|c", "x", "a|b")
        check("|😀 hi", "x", "| hi")
    }

    func testReplaceAndSubstitute() {
        check("|abc", "rx", "|xbc")
        check("|abcd", "3rx", "xx|xd")
        check("|abc", "5rx", "|abc")
        check("|abc", "sx<Esc>", "|xbc")
    }

    func testJoin() {
        check("|foo\n   bar", "J", "foo| bar")
        check("|a\nb\nc", "3J", "a b| c")
        check("|foo\n  bar", "gJ", "fo|o  bar")
    }

    func testInsertCommands() {
        check("ab|c", "i<Esc>", "a|bc")
        check("  fo|o", "Ix<Esc>", "  |xfoo")
        check("fo|o", "Ax<Esc>", "foo|x")
        check("f|oo", "ax<Esc>", "fo|xo")
        check("  fo|o\nbar", "obaz<Esc>", "  foo\n  ba|z\nbar")
        check("fo|o", "Obar<Esc>", "ba|r\nfoo")
        check("fo|o", "obar<Esc>", "fooba|r", multiline: false)
    }

    func testYankAndPaste() {
        check("|a\nb", "yyp", "a\n|a\nb")
        check("a\n|b", "yyP", "a\n|b\nb")
        check("a\n|b", "yyp", "a\nb\n|b")
        check("|a\nb", "ddp", "b\n|a")
        check("|abc", "xp", "b|ac")
        check("|foo bar", "dwP", "foo| bar")
        check("|foo bar", "yiwP", "fo|ofoo bar")
        check("|ab", "yl3p", "aaa|ab")
    }

    func testLinewisePasteInSingleLineField() {
        let harness = VimHarness("|foo", multiline: false)
        harness.register.write("bar\n", linewise: true)
        harness.type("p")
        XCTAssertEqual(harness.marked, "fba|roo")
    }

    func testUndoRedoAreDelegatedToTheApp() {
        let harness = VimHarness("|abc")
        harness.type("u3u<C-r>")
        XCTAssertEqual(harness.undoCount, 4)
        XCTAssertEqual(harness.redoCount, 1)
        XCTAssertEqual(harness.marked, "|abc")
    }

    func testDotRepeat() {
        check("|a b c d", "dw..", "|d")
        check("|a b c d e", "dw2.", "|d e")
        check("|foo foo foo", "ciwbar<Esc>w.", "bar ba|r foo")
        check("|a\nb", "A;<Esc>j.", "a;\nb|;")
        check("|abc", "x.", "|c")
        check("|a\nb\nc", "yyjdd.", "|a")
    }

    // MARK: - Visual mode

    func testVisualCharacterwise() {
        check("|foo bar", "vwd", "|ar")
        check("foo |bar", "vey$p", "foo barba|r")
        check("|foo bar", "veU", "|FOO bar")
        check("|foo bar", "vec<Esc>", "| bar")
        check("|abc", "vlrx", "|xxc")

        let harness = VimHarness("foo b|ar baz")
        harness.type("viw")
        XCTAssertEqual(harness.engine.mode, .visual)
        XCTAssertEqual(harness.selection, 4..<7)
        harness.type("o")
        XCTAssertEqual(harness.selection, 4..<7)
        harness.type("<Esc>")
        XCTAssertEqual(harness.engine.mode, .normal)
        XCTAssertEqual(harness.marked, "foo |bar baz")
    }

    func testVisualLine() {
        check("a\n|b\nc", "Vd", "a\n|c")
        check("|a\nb\nc", "Vjd", "|c")
        check("|a\nb", "Vj>", "    |a\n    b")
        check("|a\nb\nc", "VjJ", "a| b\nc")

        let harness = VimHarness("a\n|bc\nd")
        harness.type("V")
        XCTAssertEqual(harness.selection, 2..<5)
    }

    func testVisualPasteSwapsRegister() {
        check("|foo bar", "yiwwviwp", "foo fo|o")
        let harness = VimHarness("|foo bar")
        harness.type("yiwwviwp")
        XCTAssertEqual(harness.register.read()?.text, "bar")
    }

    func testMouseSelectionInNormalModeActsAsVisual() {
        let harness = VimHarness("|foo bar")
        harness.selection = 0..<4
        harness.type("d")
        XCTAssertEqual(harness.marked, "|bar")
        XCTAssertEqual(harness.engine.mode, .normal)
    }

    // MARK: - Host interaction

    func testEscapeInNormalModePassesThrough() {
        let harness = VimHarness("fo|o")
        harness.type("<Esc>")
        XCTAssertFalse(harness.lastConsumed)
        XCTAssertEqual(harness.engine.mode, .normal)
        XCTAssertEqual(harness.selection, 2..<2, "block cursor collapses before the key reaches the app")

        harness.type("d<Esc>")
        XCTAssertTrue(harness.lastConsumed, "Escape cancels a pending operator")
    }

    func testEnterAndTabPassThroughInSingleLineFields() {
        let single = VimHarness("fo|o", multiline: false)
        single.type("<CR>")
        XCTAssertFalse(single.lastConsumed)
        single.type("<Tab>")
        XCTAssertFalse(single.lastConsumed)

        let multi = VimHarness("fo|o\nbar")
        multi.type("<CR>")
        XCTAssertTrue(multi.lastConsumed)
        XCTAssertEqual(multi.marked, "foo\n|bar")
    }

    func testPendingKeysAreReported() {
        let harness = VimHarness("|foo")
        harness.type("2d")
        XCTAssertEqual(harness.engine.pendingDescription, "2d")
        harness.type("z")
        XCTAssertEqual(harness.engine.pendingDescription, "")
        XCTAssertEqual(harness.marked, "|foo")
    }

    func testUnknownKeysAreSwallowed() {
        check("|foo", "Q", "|foo")
        check("|foo", "zz", "|foo")
    }

    func testEmptyBuffer() {
        check("|", "dd", "|")
        check("|", "x", "|")
        check("|", "ox<Esc>", "\n|x")
        check("|", "ix<Esc>", "|x")
    }

    // MARK: - Text buffer

    func testUTF16Conversion() {
        let text = VimText("😀a\u{65}\u{301}b")
        XCTAssertEqual(text.count, 4)
        XCTAssertEqual(text.utf16Offset(of: 1), 2)
        XCTAssertEqual(text.index(ofUTF16: 3), 2)
        XCTAssertEqual(text.utf16Range(of: 2..<3), NSRange(location: 3, length: 2))
        XCTAssertEqual(text.range(ofUTF16: NSRange(location: 2, length: 1)), 1..<2)
    }

    func testMinimalEdit() {
        let edit = VimText.minimalEdit(from: VimText("foo bar baz"), to: VimText("foo qux baz"))
        XCTAssertEqual(edit.range, 4..<7)
        XCTAssertEqual(edit.replacement, "qux")
    }
}
