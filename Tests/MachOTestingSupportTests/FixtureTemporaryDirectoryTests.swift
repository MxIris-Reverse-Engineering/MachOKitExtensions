import Foundation
import Testing
@testable import MachOFixtureSupport

/// A process that crashes or is killed removes nothing: the next one does.
@Suite
struct FixtureTemporaryDirectoryTests {
    @Test("Directories of processes that are gone are removed, and no others")
    func directoriesOfProcessesThatAreGoneAreRemoved() throws {
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()

        let directory = try FixtureTemporaryDirectory.makeDirectory(named: "FixtureTemporaryDirectoryTests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ofAFinishedProcess = "MachOFixtureSupport-\(finished.processIdentifier)-\(UUID().uuidString)"
        let ofThisProcess = "MachOFixtureSupport-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        let others = ["MachOFixtureSupport-", "MachOFixtureSupport-0-A", "MachOFixtureSupport-Notes", "Else-\(finished.processIdentifier)-A"]
        for name in [ofAFinishedProcess, ofThisProcess] + others {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name).appendingPathComponent("0-Library"), withIntermediateDirectories: true)
        }

        FixtureTemporaryDirectory.removeDirectoriesLeftBehind(in: directory)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == Set([ofThisProcess] + others))
    }
}
