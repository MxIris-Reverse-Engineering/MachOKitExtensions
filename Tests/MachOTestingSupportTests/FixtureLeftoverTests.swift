import Foundation
import Testing
import MachOKit
import MachOFixtureSupport

/// What the fixtures write is gone once nothing needs it: a copy whose
/// rewriting throws at once, everything else when the process exits.
@Suite
struct FixtureLeftoverTests {
    private struct Refusal: Error {}

    private static func library(named name: String, arguments: [String] = []) throws -> URL {
        try FixtureCompiler.shared.dynamicLibrary(named: name, language: .c, source: "int leftoverFixture(void) { return 1; }", arguments: arguments)
    }

    @Test("A copy whose rewriting throws is removed, with its directory")
    func aCopyWhoseRewritingThrowsIsRemoved() throws {
        let library = try Self.library(named: "LeftoverRefused")
        var copy: URL?
        #expect(throws: Refusal.self) {
            try CompiledFixtureCopies.patchedCopy(of: library) { _, file in
                copy = file.url
                throw Refusal()
            }
        }
        let directory = try #require(copy).deletingLastPathComponent()
        #expect(directory != library.deletingLastPathComponent())
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(FileManager.default.fileExists(atPath: library.path))
    }

    /// Run in a process of its own, which says what it made.
    @Test("Nothing is left of the products, the copies and the tools' own files once the process has exited")
    func nothingIsLeftOnceTheProcessHasExited() async throws {
        let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) {
            // A name nothing else has: clang names what it leaves by it.
            let name = "Leftover" + UUID().uuidString.prefix(8)
            // Several architectures at once: that is when clang leaves some.
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: name,
                language: .c,
                source: "int leftoverFixture(void) { return 1; }",
                arguments: ["-arch", "arm64", "-arch", "x86_64"]
            )
            let thinLibrary = try FixtureCompiler.shared.dynamicLibrary(named: name, language: .c, source: "int leftoverFixture(void) { return 1; }")
            let patchedCopy = try CompiledFixtureCopies.patchedCopy(of: thinLibrary) { _, _ in }
            let strippedCopy = try CompiledFixtureCopies.strippedCopy(of: thinLibrary)
            for url in [library, thinLibrary, patchedCopy, strippedCopy] {
                guard FileManager.default.fileExists(atPath: url.path) else { exit(EXIT_FAILURE) }
                print("made \(url.deletingLastPathComponent().path)")
            }
            print("named \(name)")
        }
        let lines = String(decoding: result.standardOutputContent, as: UTF8.self).split(separator: "\n")
        let directories = lines.filter { $0.hasPrefix("made ") }.map { String($0.dropFirst("made ".count)) }
        let name = try #require(lines.first { $0.hasPrefix("named ") }).dropFirst("named ".count)
        #expect(directories.count == 4)
        for directory in directories {
            #expect(!FileManager.default.fileExists(atPath: directory), "\(directory)")
        }
        let leftBehind = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix(name) }
        #expect(leftBehind.isEmpty)
    }

    /// The first process is killed with its products in place; the second
    /// needs only to ask for its own directory.
    @Test("What a killed process left is removed by the next one")
    func whatAKilledProcessLeftIsRemovedByTheNextOne() async throws {
        let result = try await #require(processExitsWith: .signal(SIGKILL), observing: [\.standardOutputContent]) {
            let library = try FixtureCompiler.shared.dynamicLibrary(named: "LeftoverKilled", language: .c, source: "int leftoverFixture(void) { return 1; }")
            guard FileManager.default.fileExists(atPath: library.path) else { exit(EXIT_FAILURE) }
            print("made \(FixtureCompiler.shared.productsDirectory.path)")
            fflush(stdout)
            raise(SIGKILL)
            // On a thread of the pool `raise` signals the whole process, and
            // may return before the signal arrives: a body that ran out by
            // then would exit with success.
            while true { pause() }
        }
        let line = try #require(String(decoding: result.standardOutputContent, as: UTF8.self).split(separator: "\n").first { $0.hasPrefix("made ") })
        await #expect(processExitsWith: .success) {
            _ = FixtureCompiler.shared.productsDirectory
        }
        #expect(!FileManager.default.fileExists(atPath: String(line.dropFirst("made ".count))))
    }
}
