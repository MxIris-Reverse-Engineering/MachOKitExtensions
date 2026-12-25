#if canImport(Darwin)
import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
@testable import CPlusPlusSymbols

/// The pointer slots of a standalone file are read with its sections, its
/// segments and its fixups as the binary gives them. Each test reads a
/// rewritten copy of a small library in a child process: a trap ends the
/// process, not the test run.
@Suite
struct MalformedPointerSlotsTests {
    /// `__DATA,__data` at an address one below `Int.max`, in no segment: its
    /// end, summed with an addition that traps, overflowed. Such a section is
    /// now left out.
    @Test func aSectionEndingPastTheLargestOffsetIsLeftOut() async {
        await #expect(processExitsWith: .success) {
            exit(MalformedPointerSlotsTests.slotsOfALibraryWhoseDataSectionEndsPastTheLargestOffsetAreRead() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    /// A file without chained fixups whose rebase opcodes move to an offset
    /// of 2^63 in a segment. The offset was converted with a conversion that
    /// traps; such a rebase is now left out.
    @Test func aRebaseAtAnOffsetNoIntHoldsIsLeftOut() async {
        await #expect(processExitsWith: .success) {
            exit(MalformedPointerSlotsTests.slotsOfALibraryWithARebasePastEveryOffsetAreRead() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    /// A file without chained fixups whose rebase opcodes repeat 2^40 times,
    /// in a few bytes. Expanded into a list, as MachOKit's `rebases` is, they
    /// filled the memory; read through the index the fixup lookups use, the
    /// run ends with its segment. The watchdog is short for that reason.
    @Test func aRebaseRunLongerThanItsSegmentEndsThere() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit(within: 4) {
                MalformedPointerSlotsTests.slotsAreRead(replacing: .rebase, with: { dataSegment in
                    [0x11, 0x20 | dataSegment, 0x00, 0x60] + CompiledFixtureCopies.unsignedLEB128(1 << 40) + [0x00]
                })
            }
        }
    }

    @Test func aBindRunLongerThanItsSegmentEndsThere() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit(within: 4) {
                MalformedPointerSlotsTests.slotsAreRead(replacing: .bind, with: { dataSegment in
                    [0x11, 0x40, 0x5F, 0x78, 0x00, 0x51, 0x70 | dataSegment, 0x00, 0xC0] + CompiledFixtureCopies.unsignedLEB128(1 << 40) + [0x00, 0x00]
                })
            }
        }
    }

    // MARK: - Helpers

    /// Whether the slots of a small library are read once `opcodes`, handed
    /// the index of its `__DATA` segment, stand in for its `stream`.
    private static func slotsAreRead(replacing stream: CompiledFixtureCopies.DyldInfoStream, with opcodes: (UInt8) -> [UInt8]) -> Bool {
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "HostilePointerSlots",
                language: .c,
                source: """
                int hostileSlotTarget = 1;
                int *hostileSlotPointer = &hostileSlotTarget;
                """,
                arguments: ["-arch", "arm64", "-O1", "-Wl,-no_fixup_chains"]
            )
            let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, _ in
                let dataSegment = try CompiledFixtureCopies.segmentIndex(named: "__DATA", in: bytes)
                try CompiledFixtureCopies.replaceDyldInfoStream(stream, with: opcodes(dataSegment), in: &bytes)
            }
            _ = ImagePointerSlots(image: .file(try MachOFile(url: copy)))
            return true
        } catch {
            return false
        }
    }

    private static func loadUInt32(at offset: Int, in bytes: Data) -> UInt32 {
        bytes[offset ..< offset + 4].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    }

    /// The file offsets of the load commands of the thin 64-bit Mach-O
    /// `bytes`, with their command numbers.
    private static func loadCommandOffsets(in bytes: Data) -> [(command: UInt32, offset: Int)] {
        var commands: [(command: UInt32, offset: Int)] = []
        var commandOffset = 32
        for _ in 0 ..< Int(loadUInt32(at: 16, in: bytes)) {
            commands.append((loadUInt32(at: commandOffset, in: bytes), commandOffset))
            commandOffset += Int(loadUInt32(at: commandOffset + 4, in: bytes))
        }
        return commands
    }

    // MARK: - Exit test bodies

    static func slotsOfALibraryWhoseDataSectionEndsPastTheLargestOffsetAreRead() -> Bool {
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "MalformedDataSection",
                language: .c,
                source: "int malformedDataSectionValue = 1;\n",
                arguments: ["-arch", "arm64", "-O1"]
            )
            let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, _ in
                for (command, commandOffset) in loadCommandOffsets(in: bytes) where command == 0x19 {
                    for sectionIndex in 0 ..< Int(loadUInt32(at: commandOffset + 64, in: bytes)) {
                        let headerOffset = commandOffset + 72 + sectionIndex * 80
                        let nameBytes = bytes[headerOffset ..< headerOffset + 16].prefix { $0 != 0 }
                        if String(decoding: nameBytes, as: UTF8.self) == "__data" {
                            CompiledFixtureCopies.write(UInt64(Int.max - 1), at: headerOffset + 32, in: &bytes)
                            return
                        }
                    }
                }
                throw CompiledFixtureCopies.Failure(description: "no __data section")
            }
            _ = ImagePointerSlots(image: .file(try MachOFile(url: copy)))
            return true
        } catch {
            return false
        }
    }

    static func slotsOfALibraryWithARebasePastEveryOffsetAreRead() -> Bool {
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "MalformedRebase",
                language: .c,
                source: """
                int malformedRebaseTarget = 1;
                int *malformedRebasePointer = &malformedRebaseTarget;
                """,
                arguments: ["-arch", "arm64", "-O1", "-Wl,-no_fixup_chains"]
            )
            let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, _ in
                let dyldInformationOnly: UInt32 = 0x8000_0022
                guard let commandOffset = loadCommandOffsets(in: bytes).first(where: { $0.command == dyldInformationOnly })?.offset else {
                    throw CompiledFixtureCopies.Failure(description: "no LC_DYLD_INFO_ONLY")
                }
                // REBASE_OPCODE_SET_TYPE_IMM pointer; SET_SEGMENT_AND_OFFSET_ULEB
                // segment 1, offset 2^63; DO_REBASE_IMM_TIMES 1; DONE.
                var opcodes: [UInt8] = [0x11, 0x21]
                opcodes += [UInt8](repeating: 0x80, count: 9) + [0x01]
                opcodes += [0x51, 0x00, 0x00, 0x00]
                CompiledFixtureCopies.write(UInt32(bytes.count), at: commandOffset + 8, in: &bytes)
                CompiledFixtureCopies.write(UInt32(opcodes.count), at: commandOffset + 12, in: &bytes)
                bytes.append(contentsOf: opcodes)
            }
            _ = ImagePointerSlots(image: .file(try MachOFile(url: copy)))
            return true
        } catch {
            return false
        }
    }
}
#endif
