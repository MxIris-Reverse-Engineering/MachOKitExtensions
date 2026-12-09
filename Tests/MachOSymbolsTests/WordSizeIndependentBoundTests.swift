import Foundation
import Testing

/// The package ships for watchOS, where `arm64_32` and `armv7k` have a 32-bit
/// `Int`. There, converting an unsigned constant wider than `Int32.max` to
/// `Int` — `Int(UInt32.max)`, or a 40-bit mask — overflows while the
/// compiler folds constants, and it silently reduces the enclosing function
/// to an unconditional trap while the build stays green; a 64-bit test run
/// never sees it. A bound is compared heterogeneously instead
/// (`count <= UInt32.max`), or clamped (`Int(clamping:)`), as the stdlib and
/// swift-syntax do. The same rule, and its background, is in swift-demangling
/// (`AGENTS.md`, evolution proposal 0004).
///
/// A scan of the library sources, since no test run on this Mac can execute
/// the 32-bit trap: it pins the spellings that trapped. It cannot see a wide
/// constant reached through another name.
@Suite
struct WordSizeIndependentBoundTests {
    /// The spellings that trap on a 32-bit `Int`. `Int(byteOffsetMask)` is
    /// `PackedNameReference`'s 40-bit byte-offset mask.
    private static let forbiddenConversions = [
        "Int(UInt32.max)",
        "Int(UInt64.max)",
        "Int(UInt.max)",
        "Int(byteOffsetMask)",
        "Int(Self.byteOffsetMask)",
    ]

    @Test func librarySourcesConvertNoWideUnsignedConstantToInt() throws {
        let librarySourcesDirectory = URL(fileURLWithPath: #filePath) // …/Tests/MachOSymbolsTests/WordSizeIndependentBoundTests.swift
            .deletingLastPathComponent() // …/Tests/MachOSymbolsTests
            .deletingLastPathComponent() // …/Tests
            .deletingLastPathComponent() // package root
            .appendingPathComponent("Sources")
        let fileEnumerator = try #require(FileManager.default.enumerator(at: librarySourcesDirectory, includingPropertiesForKeys: nil))

        var scannedFileCount = 0
        var violations: [String] = []
        for case let fileLocation as URL in fileEnumerator where fileLocation.pathExtension == "swift" {
            scannedFileCount += 1
            let fileContents = try String(contentsOf: fileLocation, encoding: .utf8)
            for (lineOffset, line) in fileContents.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                // Comment lines may name a forbidden spelling to explain it.
                guard !trimmedLine.hasPrefix("//") else { continue }
                for forbiddenConversion in Self.forbiddenConversions where trimmedLine.contains(forbiddenConversion) {
                    violations.append("\(fileLocation.lastPathComponent):\(lineOffset + 1): \(trimmedLine)")
                }
            }
        }

        #expect(scannedFileCount > 0)
        #expect(violations.isEmpty, "conversions that trap where Int is 32 bits — compare against the unsigned bound directly, or clamp:\n\(violations.sorted().joined(separator: "\n"))")
    }
}
