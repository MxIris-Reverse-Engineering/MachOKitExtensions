#if canImport(Darwin)
import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
import MachOSymbols

/// A symbol's value is filed under the file offset its segment maps it to,
/// with the segment's fields as the binary gives them. Each test indexes a
/// rewritten copy of a small library in a child process: a trap ends the
/// process, not the test run.
@Suite
struct MalformedSegmentSymbolTests {
    /// `__DATA_CONST` claims a file offset of `Int.max`, which an `Int`
    /// still holds, and a symbol lies in it: the symbol's file offset, summed
    /// with an addition that traps, overflowed. The symbol is now filed under
    /// its value, as one outside every segment is.
    @Test func aSymbolInASegmentAtTheTopOfTheFileOffsetsIsIndexed() async {
        await #expect(processExitsWith: .success) {
            exit(MalformedSegmentSymbolTests.symbolOfASegment(atFileOffset: 0x7FFF_FFFF_FFFF_FFFF) ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    /// `__DATA_CONST` claims a file offset of 2^63, which no `Int` holds, and
    /// MachOKit's `Int` accessor for it traps. The segment is now read through
    /// its load command's field.
    @Test func aSymbolInASegmentAtAFileOffsetNoIntHoldsIsIndexed() async {
        await #expect(processExitsWith: .success) {
            exit(MalformedSegmentSymbolTests.symbolOfASegment(atFileOffset: 0x8000_0000_0000_0000) ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    // MARK: - Exit test bodies

    static func symbolOfASegment(atFileOffset fileOffset: UInt64) -> Bool {
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "MalformedSegmentSymbol",
                language: .c,
                source: """
                int segmentSymbolTarget = 1;
                int *const segmentSymbolFirstPointer = &segmentSymbolTarget;
                int *const segmentSymbolSecondPointer = &segmentSymbolTarget;
                """,
                arguments: ["-arch", "arm64", "-O1"]
            )
            let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, _ in
                func loadUInt32(at offset: Int) -> UInt32 {
                    bytes[offset ..< offset + 4].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
                }
                var commandOffset = 32
                for _ in 0 ..< Int(loadUInt32(at: 16)) {
                    let nameBytes = bytes[commandOffset + 8 ..< commandOffset + 24].prefix { $0 != 0 }
                    if loadUInt32(at: commandOffset) == 0x19, String(decoding: nameBytes, as: UTF8.self) == "__DATA_CONST" {
                        CompiledFixtureCopies.write(fileOffset, at: commandOffset + 40, in: &bytes)
                        return
                    }
                    commandOffset += Int(loadUInt32(at: commandOffset + 4))
                }
                throw CompiledFixtureCopies.Failure(description: "no __DATA_CONST segment")
            }
            let file = try MachOFile(url: copy)
            // Two, so that one lies past the segment's first byte.
            return SymbolIndexStore.shared.offset(ofSymbolNamed: "_segmentSymbolFirstPointer", in: file) != nil
                && SymbolIndexStore.shared.offset(ofSymbolNamed: "_segmentSymbolSecondPointer", in: file) != nil
        } catch {
            return false
        }
    }
}
#endif
