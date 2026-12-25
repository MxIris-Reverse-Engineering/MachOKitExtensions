import Foundation

/// The one directory this process's fixtures are written to, and the tools
/// they are made with leave their own files in.
///
/// It is removed when the process exits. A process that crashes or is killed
/// leaves its own behind, so the first use in a process also removes those
/// whose process is gone.
package enum FixtureTemporaryDirectory {
    private static let namePrefix = "MachOFixtureSupport-"

    static let url: URL = {
        // Not `TMPDIR`: Foundation takes the user's temporary directory from
        // the system, whatever the environment says.
        let temporaryDirectory = FileManager.default.temporaryDirectory
        removeDirectoriesLeftBehind(in: temporaryDirectory)
        atexit {
            try? FileManager.default.removeItem(at: FixtureTemporaryDirectory.url)
        }
        return temporaryDirectory.appendingPathComponent(
            "\(namePrefix)\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
            isDirectory: true
        )
    }()

    /// A new directory in it.
    package static func makeDirectory(named name: String) throws -> URL {
        let directory = url.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// This process's environment with `TMPDIR` leading here, for the tools
    /// that make the fixtures: clang asked for several architectures at once
    /// leaves an empty directory for each file it compiles.
    static func toolEnvironment() throws -> [String: String] {
        let directory = url.appendingPathComponent("Tools", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return ProcessInfo.processInfo.environment.merging(["TMPDIR": directory.path + "/"]) { _, new in new }
    }

    /// Removes from `directory` what the fixtures of processes that are gone
    /// left there. One whose number another process has by now stays.
    static func removeDirectoriesLeftBehind(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(namePrefix) {
            guard let processIdentifier = name.dropFirst(namePrefix.count).split(separator: "-").first.flatMap({ pid_t($0) }),
                  processIdentifier > 0, kill(processIdentifier, 0) == -1, errno == ESRCH
            else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
