#if canImport(Darwin)
import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport

/// The rebase and bind opcode streams of a file without chained fixups, as a
/// hostile binary may write them. The first fixup lookup in a file reads the
/// whole stream into an index, so a stream that never ends, or that lists
/// slots the file has no room for, must not hang the reader or fill its
/// memory. In child processes, with a watchdog.
@Suite
struct HostileDyldInfoStreamTests {
    /// A skip that cancels the pointer's own size out: the run stays at one
    /// slot, which lies inside its segment, for all 2^60 repeats.
    @Test func aRebaseRunThatNeverAdvancesEnds() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                HostileDyldInfoStreamTests.readsFixups { bytes in
                    let dataSegment = try CompiledFixtureCopies.segmentIndex(named: "__DATA", in: bytes)
                    // SET_TYPE_IMM pointer; SET_SEGMENT_AND_OFFSET_ULEB;
                    // DO_REBASE_ULEB_TIMES_SKIPPING_ULEB; DONE.
                    let opcodes = [0x11, 0x20 | dataSegment, 0x00, 0x80]
                        + CompiledFixtureCopies.unsignedLEB128(1 << 60)
                        + CompiledFixtureCopies.unsignedLEB128(UInt64.max - 7)
                        + [0x00]
                    try CompiledFixtureCopies.replaceDyldInfoStream(.rebase, with: opcodes, in: &bytes)
                }
            }
        }
    }

    @Test func aBindRunThatNeverAdvancesEnds() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                HostileDyldInfoStreamTests.readsFixups { bytes in
                    let dataSegment = try CompiledFixtureCopies.segmentIndex(named: "__DATA", in: bytes)
                    // SET_DYLIB_ORDINAL_IMM 1; SET_SYMBOL_TRAILING_FLAGS_IMM
                    // "_x"; SET_TYPE_IMM pointer; SET_SEGMENT_AND_OFFSET_ULEB;
                    // DO_BIND_ULEB_TIMES_SKIPPING_ULEB; DONE.
                    let opcodes = [0x11, 0x40, 0x5F, 0x78, 0x00, 0x51, 0x70 | dataSegment, 0x00, 0xC0]
                        + CompiledFixtureCopies.unsignedLEB128(1 << 60)
                        + CompiledFixtureCopies.unsignedLEB128(UInt64.max - 7)
                        + [0x00]
                    try CompiledFixtureCopies.replaceDyldInfoStream(.bind, with: opcodes, in: &bytes)
                }
            }
        }
    }

    /// A segment that claims 2^62 bytes of a file of some fifty thousand:
    /// the run was measured against the claim alone.
    @Test func aRebaseRunEndsWithTheFileWhateverItsSegmentClaims() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                HostileDyldInfoStreamTests.readsFixups { bytes in
                    let dataSegment = try CompiledFixtureCopies.segmentIndex(named: "__DATA", in: bytes)
                    let commandOffset = try CompiledFixtureCopies.segmentCommandOffset(named: "__DATA", in: bytes)
                    CompiledFixtureCopies.write(UInt64(1) << 62, at: commandOffset + 48, in: &bytes)
                    // DO_REBASE_ULEB_TIMES 2^59.
                    let opcodes = [0x11, 0x20 | dataSegment, 0x00, 0x60] + CompiledFixtureCopies.unsignedLEB128(1 << 59) + [0x00]
                    try CompiledFixtureCopies.replaceDyldInfoStream(.rebase, with: opcodes, in: &bytes)
                }
            }
        }
    }

    /// The bind index also kept an entry for every such slot, so this one
    /// filled the memory instead. The watchdog is short for that reason.
    @Test func aBindRunEndsWithTheFileWhateverItsSegmentClaims() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit(within: 4) {
                HostileDyldInfoStreamTests.readsFixups { bytes in
                    let dataSegment = try CompiledFixtureCopies.segmentIndex(named: "__DATA", in: bytes)
                    let commandOffset = try CompiledFixtureCopies.segmentCommandOffset(named: "__DATA", in: bytes)
                    CompiledFixtureCopies.write(UInt64(1) << 62, at: commandOffset + 48, in: &bytes)
                    let opcodes = [0x11, 0x40, 0x5F, 0x78, 0x00, 0x51, 0x70 | dataSegment, 0x00, 0xC0]
                        + CompiledFixtureCopies.unsignedLEB128(1 << 59)
                        + [0x00, 0x00]
                    try CompiledFixtureCopies.replaceDyldInfoStream(.bind, with: opcodes, in: &bytes)
                }
            }
        }
    }

    /// Many runs over one segment: each ends on its own, but together they
    /// walk the segment a hundred thousand times.
    @Test func runsRepeatedOverOneSegmentStayWithinTheSlotsTheFileHas() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                HostileDyldInfoStreamTests.readsFixups { bytes in
                    let dataSegment = try CompiledFixtureCopies.segmentIndex(named: "__DATA", in: bytes)
                    var opcodes: [UInt8] = [0x11]
                    // One byte apart: a skip of 2^64 − 7 leaves a stride of 1.
                    let run = [0x20 | dataSegment, 0x00, 0x80] + CompiledFixtureCopies.unsignedLEB128(1 << 60) + CompiledFixtureCopies.unsignedLEB128(UInt64.max - 6)
                    for _ in 0 ..< 100_000 {
                        opcodes += run
                    }
                    opcodes.append(0x00)
                    try CompiledFixtureCopies.replaceDyldInfoStream(.rebase, with: opcodes, in: &bytes)
                }
            }
        }
    }

    /// `__DATA` claims a file offset of 2^63, which no `Int` holds, and
    /// MachOKit's `Int` accessor for it traps. The bind index still read it
    /// that way when the rebase index no longer did.
    @Test func aBindLookupInAFileWithASegmentAtAnOffsetNoIntHoldsAnswers() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                HostileDyldInfoStreamTests.readsFixups { bytes in
                    let commandOffset = try CompiledFixtureCopies.segmentCommandOffset(named: "__DATA", in: bytes)
                    CompiledFixtureCopies.write(UInt64(1) << 63, at: commandOffset + 40, in: &bytes)
                }
            }
        }
    }

    /// A stream the load command places past the end of the file, and one
    /// that starts inside and ends past it.
    @Test(arguments: [UInt32(0x7000_0000), 0x20])
    func aStreamOutsideTheFileIsNotRead(offset: UInt32) async {
        await #expect(processExitsWith: .success) { [offset] in
            ExitTestWatchdog.exit {
                HostileDyldInfoStreamTests.readsFixups { bytes in
                    try CompiledFixtureCopies.placeDyldInfoStream(.rebase, at: offset, size: 0x7000_0000, in: &bytes)
                    try CompiledFixtureCopies.placeDyldInfoStream(.bind, at: offset, size: 0x7000_0000, in: &bytes)
                }
            }
        }
    }

    /// The limits leave an ordinary file alone: every slot of a table longer
    /// than any other in these tests is found.
    @Test func everySlotOfAnOrdinaryFileIsStillFound() throws {
        let file = try MachOFile(url: Self.library())
        #expect(file.dyldChainedFixups == nil)
        let segments = Array(file.segments64)
        let rebasedOffsets = file.rebases.map { segments[$0.segmentIndex].fileOffset + Int($0.segmentOffset) }
        #expect(rebasedOffsets.count >= 512)
        #expect(rebasedOffsets.allSatisfy { file.resolveRebase(fileOffset: $0) != nil })
        let boundOffsets = file.bindingSymbols.map { segments[Int($0.segmentIndex)].fileOffset + Int($0.segmentOffset) }
        #expect(boundOffsets.count >= 512)
        #expect(boundOffsets.allSatisfy { file.resolveBind(fileOffset: $0) == "_environ" })
    }

    // MARK: - Helpers

    private static func library() throws -> URL {
        try FixtureCompiler.shared.dynamicLibrary(
            named: "HostileDyldInfo",
            language: .c,
            source: """
            extern char **environ;
            int dyldInfoTarget = 1;
            #define REPEAT_8(value) value, value, value, value, value, value, value, value
            #define REPEAT_64(value) REPEAT_8(value), REPEAT_8(value), REPEAT_8(value), REPEAT_8(value), REPEAT_8(value), REPEAT_8(value), REPEAT_8(value), REPEAT_8(value)
            #define REPEAT_512(value) REPEAT_64(value), REPEAT_64(value), REPEAT_64(value), REPEAT_64(value), REPEAT_64(value), REPEAT_64(value), REPEAT_64(value), REPEAT_64(value)
            int *dyldInfoRebasedPointers[] = { REPEAT_512(&dyldInfoTarget) };
            char ***dyldInfoBoundPointers[] = { REPEAT_512(&environ) };
            """,
            arguments: ["-arch", "arm64", "-O1", "-Wl,-no_fixup_chains"]
        )
    }

    /// Whether every fixup lookup answers in a copy of the library that
    /// `patch` rewrote.
    private static func readsFixups(patch: (inout Data) throws -> Void) -> Bool {
        do {
            let file = try MachOFile(url: CompiledFixtureCopies.patchedCopy(of: library()) { bytes, _ in try patch(&bytes) })
            _ = file.resolveRebase(fileOffset: 0)
            _ = file.resolveBind(fileOffset: 0)
            _ = file.isBind(fileOffset: 0)
            _ = file.resolveSelfBind(fileOffset: 0)
            return true
        } catch {
            return false
        }
    }
}
#endif
