import AppKit
import Foundation

struct SpearoSlot: Codable, Identifiable, Equatable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    let name: String
    var applicationPath: String? = nil

    var applicationURL: URL? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        let candidates = running.compactMap(\.bundleURL)
            + NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleIdentifier)
        return resolveApplicationURL(candidates: candidates)
    }

    func resolveApplicationURL(candidates: [URL]) -> URL? {
        let savedURL = applicationPath.map { URL(fileURLWithPath: $0) }
        return ([savedURL].compactMap { $0 } + candidates).first { url in
            FileManager.default.fileExists(atPath: url.path)
                && Bundle(url: url)?.bundleIdentifier == bundleIdentifier
        }?.standardizedFileURL
    }

    static func == (lhs: SpearoSlot, rhs: SpearoSlot) -> Bool {
        lhs.bundleIdentifier == rhs.bundleIdentifier
    }
}
