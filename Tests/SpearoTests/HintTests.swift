import ApplicationServices
import CoreGraphics
import XCTest
@testable import Spearo

final class HintLabelTests: XCTestCase {
    func testFewTargetsGetSingleCharactersInAlphabetOrder() {
        XCTAssertEqual(HintLabels.generate(count: 3), ["f", "j", "d"])
        XCTAssertEqual(HintLabels.generate(count: 0), [])
    }

    func testLabelsAreUniquePrefixFreeAndShort() {
        let alphabetSize = HintLabels.defaultAlphabet.count
        for count in [1, alphabetSize, alphabetSize + 1, 100, alphabetSize * alphabetSize, alphabetSize * alphabetSize + 5, 2000] {
            let labels = HintLabels.generate(count: count)
            XCTAssertEqual(labels.count, count)
            XCTAssertEqual(Set(labels).count, count, "duplicates for \(count)")
            for label in labels {
                XCTAssertFalse(labels.contains { $0 != label && $0.hasPrefix(label) }, "\(label) is a prefix (count \(count))")
            }
            let longest = labels.map(\.count).max() ?? 0
            let needed = count <= alphabetSize ? 1 : (count <= alphabetSize * alphabetSize ? 2 : 3)
            XCTAssertEqual(longest, needed, "count \(count)")
        }
    }

    func testShortLabelsComeFirstAndLongOnesUseTheLeastConvenientPrefix() {
        let labels = HintLabels.generate(count: 30)
        XCTAssertEqual(labels.first, "f")
        let lengths = labels.map(\.count)
        XCTAssertEqual(lengths, lengths.sorted())
        XCTAssertTrue(labels.filter { $0.count == 2 }.allSatisfy { $0.hasPrefix("z") })
    }

    func testMatcherNarrowsSelectsAndRejects() {
        var matcher = HintMatcher(labels: ["f", "za", "zb"])
        XCTAssertEqual(matcher.type("q"), .rejected)
        XCTAssertEqual(matcher.typed, "")
        XCTAssertEqual(matcher.type("Z"), .narrowed)
        XCTAssertEqual(matcher.typed, "z")
        XCTAssertFalse(matcher.matches(0))
        XCTAssertTrue(matcher.matches(1))
        XCTAssertEqual(matcher.type("f"), .rejected)
        XCTAssertEqual(matcher.type("b"), .selected(2))
    }

    func testMatcherBackspace() {
        var matcher = HintMatcher(labels: ["f", "za", "zb"])
        _ = matcher.type("z")
        matcher.deleteBackward()
        XCTAssertEqual(matcher.typed, "")
        matcher.deleteBackward()
        XCTAssertEqual(matcher.type("f"), .selected(0))
    }
}

final class HintWebViewTests: XCTestCase {
    func testTeamsRetriesWhenFirstCollectionsOnlyFindNativeUI() {
        let frame = CGRect(x: 10, y: 10, width: 20, height: 20)
        let nativeButton = HintTarget(element: AXUIElementCreateApplication(getpid()), frame: frame, clip: frame)
        var collections = [
            ClickableElementCollector.Stats(visited: 17),
            ClickableElementCollector.Stats(visited: 17),
            ClickableElementCollector.Stats(visited: 120, webAreas: 1, webTargets: 20),
        ]
        var requests = 0
        var waits = 0
        let result = HintModeController.collectWebView2Hints(
            collect: { ([nativeButton], collections.removeFirst()) },
            requestWebAccessibility: {
                XCTAssertEqual(collections.count, 2)
                requests += 1
            },
            wait: { _ in
                XCTAssertEqual(requests, 1)
                waits += 1
            }
        )
        XCTAssertEqual(result.stats.webTargets, 20)
        XCTAssertEqual(waits, 2)
    }

    func testTeamsFallsBackToNativeHintsWhenWebViewStaysEmpty() {
        let frame = CGRect(x: 10, y: 10, width: 20, height: 20)
        let nativeButton = HintTarget(element: AXUIElementCreateApplication(getpid()), frame: frame, clip: frame)
        var waits = 0
        let result = HintModeController.collectWebView2Hints(
            collect: { ([nativeButton], .init(visited: 17)) },
            requestWebAccessibility: {},
            wait: { _ in waits += 1 }
        )
        XCTAssertEqual(result.targets.map(\.frame), [frame])
        XCTAssertEqual(waits, 2)
    }

    func testTeamsDoesNotRequestAccessibilityWhenWebTargetsAlreadyExist() {
        let result = HintModeController.collectWebView2Hints(
            collect: { ([], .init(webAreas: 1, webTargets: 20)) },
            requestWebAccessibility: { XCTFail("Web content is already available") },
            wait: { _ in XCTFail("No retry needed") }
        )
        XCTAssertEqual(result.stats.webTargets, 20)
    }

    func testTeamsStopsRetryingIfCollectionTimesOut() {
        var collections = [
            ClickableElementCollector.Stats(),
            ClickableElementCollector.Stats(timedOut: true),
        ]
        let result = HintModeController.collectWebView2Hints(
            collect: { ([], collections.removeFirst()) },
            requestWebAccessibility: {},
            wait: { _ in }
        )
        XCTAssertTrue(result.stats.timedOut)
        XCTAssertTrue(collections.isEmpty)
    }
}

final class HintTargetFilterTests: XCTestCase {
    func testRoleKinds() {
        XCTAssertEqual(HintRoles.kind(role: "AXButton", inWebArea: false, inNativeRow: false), .control)
        XCTAssertEqual(HintRoles.kind(role: "AXLink", inWebArea: true, inNativeRow: false), .control)
        XCTAssertEqual(HintRoles.kind(role: "AXRow", inWebArea: false, inNativeRow: false), .row)
        XCTAssertEqual(HintRoles.kind(role: "AXGroup", inWebArea: true, inNativeRow: false), .pressable)
        XCTAssertEqual(HintRoles.kind(role: "AXScrollArea", inWebArea: false, inNativeRow: false), .other)
        // Inside a native row, text cells are covered by the row; real buttons get their own label.
        XCTAssertEqual(HintRoles.kind(role: "AXTextField", inWebArea: false, inNativeRow: true), .other)
        XCTAssertEqual(HintRoles.kind(role: "AXStaticText", inWebArea: false, inNativeRow: true), .other)
        XCTAssertEqual(HintRoles.kind(role: "AXDisclosureTriangle", inWebArea: false, inNativeRow: true), .control)
    }

    func testOutlineRowsAreHintTargetsWithoutPressButOrdinaryWebRowsAreNot() {
        XCTAssertEqual(
            HintRoles.kind(role: "AXRow", subrole: "AXOutlineRow", inWebArea: true, inNativeRow: false), .outlineRow
        )
        XCTAssertEqual(HintRoles.kind(role: "AXRow", inWebArea: true, inNativeRow: false), .pressable)
    }

    func testControlsAtTheSameSpotGetOneLabel() {
        var filter = HintTargetFilter()
        XCTAssertTrue(filter.acceptControl(CGRect(x: 10, y: 10, width: 80, height: 20)))
        XCTAssertFalse(filter.acceptControl(CGRect(x: 11, y: 9, width: 79, height: 22)))
        // A smaller control inside another one is distinct (a close button on a tab).
        XCTAssertTrue(filter.acceptControl(CGRect(x: 70, y: 12, width: 16, height: 16)))
    }

    func testControlAndWrapperWithDifferentBoundsShareOneHint() {
        var filter = HintTargetFilter()
        let button = CGRect(x: 30, y: 20, width: 40, height: 24)
        let wrapper = CGRect(x: 10, y: 12, width: 80, height: 40)
        XCTAssertTrue(filter.acceptControl(button))
        XCTAssertFalse(filter.acceptControl(wrapper))
        XCTAssertFalse(filter.shouldConsiderPressable(wrapper))
    }

    func testNearlyOverlaidControlsShareOneHintButAdjacentControlsDoNot() {
        var filter = HintTargetFilter()
        XCTAssertTrue(filter.acceptControl(CGRect(x: 10, y: 10, width: 120, height: 30)))
        XCTAssertFalse(filter.acceptControl(CGRect(x: 18, y: 10, width: 120, height: 30)))
        XCTAssertTrue(filter.acceptControl(CGRect(x: 115, y: 10, width: 24, height: 30)))
    }

    func testTinyElementsAreSkipped() {
        var filter = HintTargetFilter()
        XCTAssertFalse(filter.acceptControl(CGRect(x: 0, y: 0, width: 2, height: 20)))
        XCTAssertFalse(filter.acceptControl(.null))
    }

    func testPressableInsideALabelledElementInheritsItsClickHandler() {
        var filter = HintTargetFilter()
        let link = CGRect(x: 0, y: 0, width: 200, height: 40)
        XCTAssertTrue(filter.acceptControl(link))
        let textInLink = CGRect(x: 10, y: 10, width: 100, height: 20)
        XCTAssertFalse(filter.shouldConsiderPressable(textInLink))
        XCTAssertFalse(filter.acceptPressable(textInLink, containerArea: 1_000_000))
    }

    func testClickableCardKeepsItsLinksButNotItsText() {
        var filter = HintTargetFilter()
        let card = CGRect(x: 0, y: 0, width: 300, height: 200)
        XCTAssertTrue(filter.acceptPressable(card, containerArea: 1_000_000))
        XCTAssertFalse(filter.acceptPressable(CGRect(x: 10, y: 10, width: 100, height: 20), containerArea: 1_000_000))
        XCTAssertTrue(filter.acceptControl(CGRect(x: 10, y: 150, width: 60, height: 20)))
    }

    func testPageLevelClickHandlerGetsNoLabelAndHidesInheritedOnes() {
        var filter = HintTargetFilter()
        let containerArea: CGFloat = 1000 * 800
        let reactRoot = CGRect(x: 0, y: 0, width: 1000, height: 800)
        XCTAssertFalse(filter.acceptPressable(reactRoot, containerArea: containerArea))
        XCTAssertFalse(filter.shouldConsiderPressable(CGRect(x: 100, y: 100, width: 50, height: 20)))
        // Real controls inside it are unaffected.
        XCTAssertTrue(filter.acceptControl(CGRect(x: 100, y: 100, width: 50, height: 20)))
        XCTAssertEqual(filter.accepted.count, 1)
    }
}
