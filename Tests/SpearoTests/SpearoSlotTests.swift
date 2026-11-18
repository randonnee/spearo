import Foundation
import XCTest
@testable import Spearo

final class SpearoSlotTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func app(_ name: String, identifier: String = "test.projector") throws -> URL {
        let url = directory.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL"],
            format: .xml, options: 0
        )
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }

    func testSavedPathWinsOverAnotherCopyAndSurvivesRebuild() throws {
        let release = try app("Release")
        let oldCopy = try app("OldCopy")
        let slot = SpearoSlot(bundleIdentifier: "test.projector", name: "Projector", applicationPath: release.path)
        XCTAssertEqual(slot.resolveApplicationURL(candidates: [oldCopy]), release)
        try FileManager.default.removeItem(at: release)
        _ = try app("Release")
        XCTAssertEqual(slot.resolveApplicationURL(candidates: [oldCopy]), release)
    }

    func testMissingOrReplacedAppFallsBackToMatchingBundle() throws {
        let wrongApp = try app("WrongApp", identifier: "test.other")
        let release = try app("Release")
        for savedPath in [directory.appendingPathComponent("Missing.app").path, wrongApp.path] {
            let slot = SpearoSlot(bundleIdentifier: "test.projector", name: "Projector", applicationPath: savedPath)
            XCTAssertEqual(slot.resolveApplicationURL(candidates: [wrongApp, release]), release)
            XCTAssertNil(slot.resolveApplicationURL(candidates: [wrongApp]))
        }
    }

    func testExistingSlotsDecodeAndRememberResolvedPath() throws {
        let data = Data(#"{"bundleIdentifier":"test.projector","name":"Projector"}"#.utf8)
        var slot = try JSONDecoder().decode(SpearoSlot.self, from: data)
        XCTAssertNil(slot.applicationPath)
        let release = try app("Release")
        slot.applicationPath = slot.resolveApplicationURL(candidates: [release])?.path
        let restored = try JSONDecoder().decode(SpearoSlot.self, from: JSONEncoder().encode(slot))
        XCTAssertEqual(restored.applicationPath, release.path)
    }
}
