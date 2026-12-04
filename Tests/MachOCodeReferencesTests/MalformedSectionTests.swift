#if canImport(Darwin)
import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences

/// Section headers are read as the file gives them, and a malformed one must
/// not make the function table's work unbounded. Each test builds a function
/// table for a rewritten copy of a small library in a child process with a
/// watchdog, so that a hang fails the test instead of stalling the run.
@Suite
struct MalformedSectionTests {
    /// The exit code the watchdog ends a child process with.
    static let watchdogExitCode: Int32 = 3

    /// A `__stubs` section claiming a terabyte. Its stubs were counted from
    /// the size alone, 2^40 / 12 of them, each decoded and filed; a section
    /// reaching past the segment that holds it is now not decoded.
    @Test func aStubSectionPastItsSegmentIsNotDecoded() async {
        await #expect(processExitsWith: .success) {
            exit(MalformedSectionTests.functionTableOfALibraryWithAnOversizedStubSectionIsBuilt() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    /// A segment whose end lies past 2^64. Its range was summed with an
    /// addition that traps, on the way to placing the file and to listing
    /// where its data lies; such a segment is now left out.
    @Test func aSegmentEndingPastTheAddressSpaceIsLeftOut() async {
        await #expect(processExitsWith: .success) {
            exit(MalformedSectionTests.functionTableOfALibraryWithASegment(patchingFieldAt: 24, to: 0xFFFF_FFFF_FFFF_F000) ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    /// A segment whose file offset is 2^63, which no `Int` holds. It was
    /// converted with a conversion that traps, before the check that a
    /// segment lies in the file; such a segment is now left out.
    @Test func aSegmentAtAFileOffsetNoIntHoldsIsLeftOut() async {
        await #expect(processExitsWith: .success) {
            exit(MalformedSectionTests.functionTableOfALibraryWithASegment(patchingFieldAt: 40, to: 0x8000_0000_0000_0000) ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    // MARK: - Helpers

    /// The file offset of the `segment_command_64` named `segmentName` in the
    /// thin 64-bit Mach-O `bytes`.
    static func segmentCommandOffset(named segmentName: String, in bytes: Data) throws -> Int {
        func loadUInt32(at offset: Int) -> UInt32 {
            bytes[offset ..< offset + 4].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        }
        var commandOffset = 32
        for _ in 0 ..< Int(loadUInt32(at: 16)) {
            if loadUInt32(at: commandOffset) == 0x19 {
                let nameBytes = bytes[commandOffset + 8 ..< commandOffset + 24].prefix { $0 != 0 }
                if String(decoding: nameBytes, as: UTF8.self) == segmentName {
                    return commandOffset
                }
            }
            commandOffset += Int(loadUInt32(at: commandOffset + 4))
        }
        throw CompiledFixtureCopies.Failure(description: "no \(segmentName) segment")
    }

    /// The file offset of the `section_64` header named `sectionName` in the
    /// thin 64-bit Mach-O `bytes`.
    static func sectionHeaderOffset(named sectionName: String, in bytes: Data) throws -> Int {
        func loadUInt32(at offset: Int) -> UInt32 {
            bytes[offset ..< offset + 4].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        }
        let segmentCommand: UInt32 = 0x19
        let segmentCommandSize = 72
        let sectionHeaderSize = 80
        var commandOffset = 32
        for _ in 0 ..< Int(loadUInt32(at: 16)) {
            let commandSize = Int(loadUInt32(at: commandOffset + 4))
            if loadUInt32(at: commandOffset) == segmentCommand {
                let sectionCount = Int(loadUInt32(at: commandOffset + 64))
                for sectionIndex in 0 ..< sectionCount {
                    let headerOffset = commandOffset + segmentCommandSize + sectionIndex * sectionHeaderSize
                    let nameBytes = bytes[headerOffset ..< headerOffset + 16].prefix { $0 != 0 }
                    if String(decoding: nameBytes, as: UTF8.self) == sectionName {
                        return headerOffset
                    }
                }
            }
            commandOffset += commandSize
        }
        throw CompiledFixtureCopies.Failure(description: "no \(sectionName) section")
    }

    static func functionTable(ofCopyOf library: URL, patch: (inout Data, MachOFile) throws -> Void) throws -> ImageFunctionTable {
        let copy = try CompiledFixtureCopies.patchedCopy(of: library, patch: patch)
        let imageSet = CodeImageSet.files(
            [try MachOFile(url: copy)],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        return imageSet.functionTable(ofImageAt: 0)
    }

    // MARK: - Exit test bodies

    /// Builds the function table of a copy of a small library whose
    /// `__DATA_CONST` segment command has the 64-bit field at
    /// `fieldOffset` (24: `vmaddr`, 40: `fileoff`) set to `value`.
    static func functionTableOfALibraryWithASegment(patchingFieldAt fieldOffset: Int, to value: UInt64) -> Bool {
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "MalformedSegment",
                language: .c,
                source: """
                #include <stdio.h>
                int malformedSegmentCaller(int value) { puts("called"); return value + 1; }
                """,
                arguments: ["-arch", "arm64", "-O1"]
            )
            let table = try functionTable(ofCopyOf: library) { bytes, _ in
                let commandOffset = try segmentCommandOffset(named: "__DATA_CONST", in: bytes)
                CompiledFixtureCopies.write(value, at: commandOffset + fieldOffset, in: &bytes)
            }
            return !table.starts.isEmpty
        } catch {
            return false
        }
    }

    static func functionTableOfALibraryWithAnOversizedStubSectionIsBuilt() -> Bool {
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(10)) {
            exit(watchdogExitCode)
        }
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "OversizedStubSection",
                language: .c,
                source: """
                #include <stdio.h>
                int oversizedStubCaller(int value) { puts("called"); return value + 1; }
                """,
                arguments: ["-arch", "arm64", "-O1"]
            )
            let table = try functionTable(ofCopyOf: library) { bytes, _ in
                let headerOffset = try sectionHeaderOffset(named: "__stubs", in: bytes)
                CompiledFixtureCopies.write(UInt64(1) << 40, at: headerOffset + 40, in: &bytes)
            }
            return !table.starts.isEmpty
        } catch {
            return false
        }
    }
}
#endif
