import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOReading
@_spi(Internals) import MachOAddressResolution
import MachOFixtureSupport

/// The slots a file without chained fixups rebases.
///
/// A file linked for macOS 11 or earlier describes the pointers into itself
/// with the `LC_DYLD_INFO(_ONLY)` rebase opcode stream: each slot the stream
/// lists holds its target's unslid address, which dyld only slides. Read
/// without that stream, `resolveRebase(fileOffset:)` answered nothing for
/// any such slot, so the accessor-thunk reader could not follow a constant
/// metadata record's descriptor pointer nor a `dispatch_once` block's invoke
/// pointer in LinearMouse, Ducky or UTM.
///
/// What a rebase answers must not depend on how the file encodes it: a
/// chained fixup answers the target's offset from the image's preferred
/// load address, and so must a slot the opcodes rebase.
@Suite("Slots rebased through the rebase opcode stream")
struct OpcodeRebaseSlotTests {
    @Test("The opcode fixture rebases through LC_DYLD_INFO, the chained one does not")
    func fixturesRebaseAsTheyAreLinked() throws {
        let opcodeFile = try OpcodeRebaseExecutable.machOFile(linking: .rebaseOpcodes)
        #expect(opcodeFile.dyldChainedFixups == nil)
        #expect(!opcodeFile.rebases.isEmpty)
        let chainedFile = try OpcodeRebaseExecutable.machOFile(linking: .chainedFixups)
        #expect(chainedFile.dyldChainedFixups != nil)
        #expect(chainedFile.rebaseOperations == nil)
    }

    /// An executable's `__TEXT` lies at 0x100000000, so a slot read as its
    /// raw address and a slot read as an offset from the preferred load
    /// address differ by 4 GiB.
    @Test("A rebased slot answers its target's offset from the preferred load address", arguments: OpcodeRebaseExecutable.Linking.allCases, OpcodeRebaseExecutable.rebasedSlots)
    func rebasedSlotAnswersTheTargetOffset(linking: OpcodeRebaseExecutable.Linking, slot: OpcodeRebaseExecutable.RebasedSlot) throws {
        let machO = try OpcodeRebaseExecutable.machOFile(linking: linking)
        let addressSpace = ImageAddressSpace(of: machO)
        let textAddress = try OpcodeRebaseExecutable.textAddress(of: machO)
        #expect(textAddress == 0x1_0000_0000)
        let slotAddress = try OpcodeRebaseExecutable.address(of: slot.slotSymbolName, in: machO) &+ slot.byteOffset
        let targetAddress = try slot.targetAddress(in: machO)
        let slotOffset = try #require(addressSpace.offset(forAddress: slotAddress))
        #expect(machO.resolveRebase(fileOffset: slotOffset) == targetAddress &- textAddress)
    }

    @Test("The slot resolver reads a rebased slot as its target's address", arguments: OpcodeRebaseExecutable.Linking.allCases, OpcodeRebaseExecutable.rebasedSlots)
    func slotResolverReadsTheTargetAddress(linking: OpcodeRebaseExecutable.Linking, slot: OpcodeRebaseExecutable.RebasedSlot) throws {
        let machO = try OpcodeRebaseExecutable.machOFile(linking: linking)
        let resolver = SlotResolver(machO: machO)
        let slotAddress = try OpcodeRebaseExecutable.address(of: slot.slotSymbolName, in: machO) &+ slot.byteOffset
        let targetAddress = try slot.targetAddress(in: machO)
        #expect(resolver.content(ofSlotAt: slotAddress) == .address(targetAddress))
        #expect(resolver.rebaseTarget(ofSlotAt: slotAddress) == targetAddress)
    }

    /// A pointer-sized word no fixup covers is data, whatever it holds — here
    /// a value that looks like an address of the image.
    @Test("A word no rebase lists answers nothing", arguments: OpcodeRebaseExecutable.Linking.allCases)
    func wordNoRebaseListsAnswersNothing(linking: OpcodeRebaseExecutable.Linking) throws {
        let machO = try OpcodeRebaseExecutable.machOFile(linking: linking)
        let resolver = SlotResolver(machO: machO)
        let wordAddress = try OpcodeRebaseExecutable.address(of: OpcodeRebaseExecutable.notAPointerSymbolName, in: machO)
        let wordOffset = try #require(resolver.addressSpace.offset(forAddress: wordAddress))
        #expect(machO.resolveRebase(fileOffset: wordOffset) == nil)
        #expect(resolver.content(ofSlotAt: wordAddress) == nil)
        // The Mach-O header: no fixup either.
        #expect(machO.resolveRebase(fileOffset: 0) == nil)
    }

    /// The rebase stream is input the binary supplies. A segment index past
    /// the load commands, an offset that wraps or a repeat count of 2^40 must
    /// neither trap nor spin: dyld refuses such an image, and the index keeps
    /// only slots inside a segment.
    @Test("A malformed rebase stream is read without trapping")
    func malformedRebaseStreamIsReadWithoutTrapping() throws {
        let original = try OpcodeRebaseExecutable.machOFile(linking: .rebaseOpcodes)
        let dataSegmentIndex = try #require(original.segments.firstIndex { $0.segmentName == "__DATA" })
        let dataSegment = original.segments[dataSegmentIndex]
        let rebasedPointerAddress = try OpcodeRebaseExecutable.address(of: "_rebasedDataPointer", in: original)
        let rebasedPointerSegmentOffset = rebasedPointerAddress - UInt64(dataSegment.virtualMemoryAddress)
        let targetAddress = try OpcodeRebaseExecutable.address(of: "_rebaseTargetValue", in: original)
        try #require(dataSegmentIndex < 16 && rebasedPointerSegmentOffset < 0x80)

        let hostileStream: [UInt8] = [
            0x11, // REBASE_OPCODE_SET_TYPE_IMM(REBASE_TYPE_POINTER)
            0x2F, 0x00, // REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB(15, 0): no such segment
            0x51, // REBASE_OPCODE_DO_REBASE_IMM_TIMES(1)
            0x20 | UInt8(dataSegmentIndex), 0x00, // REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB(__DATA, 0)
            0x30, 0xF8, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01, // REBASE_OPCODE_ADD_ADDR_ULEB(2^64 - 8): wraps below the segment
            0x51, // REBASE_OPCODE_DO_REBASE_IMM_TIMES(1)
            0x20 | UInt8(dataSegmentIndex), UInt8(rebasedPointerSegmentOffset), // REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB(__DATA, the pointer)
            0x60, 0x80, 0x80, 0x80, 0x80, 0x80, 0x20, // REBASE_OPCODE_DO_REBASE_ULEB_TIMES(2^40)
            0x00, // REBASE_OPCODE_DONE
        ]
        let copy = try CompiledFixtureCopies.patchedCopy(of: OpcodeRebaseExecutable.url(linking: .rebaseOpcodes)) { bytes, _ in
            try OpcodeRebaseExecutable.replaceRebaseStream(in: &bytes, with: hostileStream)
        }
        let machO = try HostSlice.machOFile(at: copy)
        let addressSpace = ImageAddressSpace(of: machO)
        let textAddress = try OpcodeRebaseExecutable.textAddress(of: machO)
        let slotOffset = try #require(addressSpace.offset(forAddress: rebasedPointerAddress))
        #expect(machO.resolveRebase(fileOffset: slotOffset) == targetAddress - textAddress)
        // The repeat run stops at the segment's end: the next segment's
        // first word is never claimed.
        let segmentEndOffset = Int(dataSegment.fileOffset + dataSegment.fileSize)
        #expect(machO.resolveRebase(fileOffset: segmentEndOffset) == nil)
    }
}

/// The same reading over apps installed on this Mac that were linked for an
/// older macOS: every pointer slot MachOKit's own expansion of the rebase
/// stream lists answers what the slot stores, as an offset from the
/// preferred load address.
@Suite("Rebased slots of installed apps")
struct InstalledAppOpcodeRebaseTests {
    static let linearMousePath = "/Applications/LinearMouse.app/Contents/MacOS/LinearMouse"
    static let duckyPath = "/Applications/Ducky.app/Contents/MacOS/Ducky"

    /// The host slice of the file at `path`, when the file exists and that
    /// slice rebases through opcodes — an update relinked with chained
    /// fixups is no longer the case this reads.
    static func opcodeRebasingSlice(at path: String) -> MachOFile? {
        guard FileManager.default.fileExists(atPath: path),
              let machO = try? HostSlice.machOFile(at: URL(fileURLWithPath: path)),
              machO.dyldChainedFixups == nil,
              machO.rebaseOperations != nil,
              !machO.rebases.isEmpty
        else { return nil }
        return machO
    }

    @Test(.enabled(if: opcodeRebasingSlice(at: linearMousePath) != nil, "needs LinearMouse linked with rebase opcodes"))
    func everyRebasedSlotOfLinearMouseResolves() throws {
        try expectEveryRebasedSlotResolves(in: #require(Self.opcodeRebasingSlice(at: Self.linearMousePath)))
    }

    @Test(.enabled(if: opcodeRebasingSlice(at: duckyPath) != nil, "needs Ducky linked with rebase opcodes"))
    func everyRebasedSlotOfDuckyResolves() throws {
        try expectEveryRebasedSlotResolves(in: #require(Self.opcodeRebasingSlice(at: Self.duckyPath)))
    }

    private func expectEveryRebasedSlotResolves(in machO: MachOFile) throws {
        let resolver = SlotResolver(machO: machO)
        let textAddress = try OpcodeRebaseExecutable.textAddress(of: machO)
        let segments = machO.segments
        var misreadSlots: [String] = []
        var comparedSlotCount = 0
        var comparedThroughResolverCount = 0
        for rebase in machO.rebases where rebase.type == .pointer {
            try #require(segments.indices.contains(rebase.segmentIndex), "segment \(rebase.segmentIndex) is out of range")
            let segment = segments[rebase.segmentIndex]
            let slotAddress = UInt64(segment.virtualMemoryAddress) &+ UInt64(rebase.segmentOffset)
            let slotOffset = try #require(resolver.addressSpace.offset(forAddress: slotAddress), "slot \(String(slotAddress, radix: 16)) is outside the file")
            let stored: UInt64 = try machO.readElement(offset: slotOffset)
            guard stored != 0 else { continue }
            comparedSlotCount += 1
            let resolved = machO.resolveRebase(fileOffset: slotOffset)
            if resolved != stored &- textAddress {
                misreadSlots.append("\(String(slotAddress, radix: 16)) stores \(String(stored, radix: 16)), resolved \(resolved.map { String($0, radix: 16) } ?? "nil")")
                continue
            }
            // A lazy pointer is rebased to the stub helper and bound by name:
            // the resolver reports the bind.
            guard machO.resolveBind(fileOffset: slotOffset) == nil else { continue }
            comparedThroughResolverCount += 1
            let content = resolver.content(ofSlotAt: slotAddress)
            if content != .address(stored) {
                misreadSlots.append("\(String(slotAddress, radix: 16)) stores \(String(stored, radix: 16)), read as \(String(describing: content))")
            }
        }
        #expect(comparedSlotCount > 0)
        #expect(comparedThroughResolverCount > 0)
        #expect(misreadSlots.isEmpty, "\(misreadSlots.count) of \(comparedSlotCount) rebased slots misread, first: \(misreadSlots.prefix(3))")
    }
}

/// An executable holding pointers into itself, linked once with rebase
/// opcodes (macOS 11, no chained fixups) and once with chained fixups.
enum OpcodeRebaseExecutable {
    enum Linking: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case rebaseOpcodes
        case chainedFixups

        var arguments: [String] {
            switch self {
            case .rebaseOpcodes: ["-O0", "-Wl,-no_fixup_chains", "-mmacosx-version-min=11.0"]
            case .chainedFixups: ["-O0", "-Wl,-fixup_chains", "-mmacosx-version-min=13.0"]
            }
        }

        var testDescription: String { rawValue }
    }

    /// A slot, `byteOffset` into the global `slotSymbolName`, that points at
    /// the global `targetSymbolName`, with `tag` added to the address.
    struct RebasedSlot: Sendable, CustomTestStringConvertible {
        let slotSymbolName: String
        var byteOffset: UInt64 = 0
        let targetSymbolName: String
        var tag: UInt64 = 0

        /// The unslid address the slot holds once dyld rebases it.
        func targetAddress(in machO: MachOFile) throws -> UInt64 {
            try OpcodeRebaseExecutable.address(of: targetSymbolName, in: machO) &+ tag
        }

        var testDescription: String {
            "\(slotSymbolName)+\(byteOffset) → \(targetSymbolName)" + (tag == 0 ? "" : " tagged \(String(tag, radix: 16))")
        }
    }

    static let rebasedSlots: [RebasedSlot] = [
        RebasedSlot(slotSymbolName: "_rebasedDataPointer", targetSymbolName: "_rebaseTargetValue"),
        RebasedSlot(slotSymbolName: "_rebasedFunctionPointers", targetSymbolName: "_rebaseTargetFunction"),
        RebasedSlot(slotSymbolName: "_rebasedFunctionPointers", byteOffset: 8, targetSymbolName: "_rebaseTargetFunction"),
        // The top bit set, as a Swift string object's pointer carries it: a
        // chained fixup keeps it in `high8`, an opcode-rebased slot in place.
        RebasedSlot(slotSymbolName: "_taggedDataPointer", targetSymbolName: "_rebaseTargetValue", tag: 0x8000_0000_0000_0000),
    ]

    static let notAPointerSymbolName = "_notAPointer"

    static let source = """
    int rebaseTargetValue = 42;
    __attribute__((noinline)) int rebaseTargetFunction(void) { return 7; }

    int *rebasedDataPointer = &rebaseTargetValue;
    int (*rebasedFunctionPointers[2])(void) = { rebaseTargetFunction, rebaseTargetFunction };
    char *taggedDataPointer = (char *)&rebaseTargetValue + 0x8000000000000000ULL;
    /* Looks like an address of the image, and is no pointer. */
    unsigned long long notAPointer = 0x100004000ULL;

    int main(void) {
        return *rebasedDataPointer + rebasedFunctionPointers[1]() + (int)notAPointer + (int)(unsigned long long)taggedDataPointer;
    }
    """

    static func url(linking: Linking) throws -> URL {
        try FixtureCompiler.shared.executable(
            named: "OpcodeRebase-\(linking.rawValue)",
            language: .c,
            source: source,
            arguments: linking.arguments
        )
    }

    /// A fresh `MachOFile` per call, so no test sees another's caches.
    static func machOFile(linking: Linking) throws -> MachOFile {
        try HostSlice.machOFile(at: url(linking: linking))
    }

    /// The image's preferred load address: where its `__TEXT` lies.
    static func textAddress(of machO: MachOFile) throws -> UInt64 {
        let textSegment = try #require(machO.segments.first { $0.segmentName == "__TEXT" }, "no __TEXT")
        return UInt64(textSegment.virtualMemoryAddress)
    }

    /// The unslid address of the global `symbolName`, from the symbol table.
    static func address(of symbolName: String, in machO: MachOFile) throws -> UInt64 {
        let symbol = try #require(machO.symbols.first { $0.name == symbolName }, "no \(symbolName) in the symbol table")
        return UInt64(symbol.offset)
    }

    /// Points the `LC_DYLD_INFO_ONLY` rebase stream of the thin 64-bit
    /// `bytes` at `stream`, written over the export trie, which is long
    /// enough where the linker's own rebase stream is a handful of bytes.
    static func replaceRebaseStream(in bytes: inout Data, with stream: [UInt8]) throws {
        func loadUInt32(at offset: Int) -> UInt32 {
            bytes[offset ..< offset + 4].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        }
        let dyldInfoOnlyCommand: UInt32 = 0x8000_0022
        let commandCount = Int(loadUInt32(at: 16))
        var commandOffset = 32
        for _ in 0 ..< commandCount {
            let commandSize = Int(loadUInt32(at: commandOffset + 4))
            if loadUInt32(at: commandOffset) == dyldInfoOnlyCommand {
                // rebase_off, rebase_size, …, export_off, export_size.
                let exportOffset = Int(loadUInt32(at: commandOffset + 40))
                let exportSize = Int(loadUInt32(at: commandOffset + 44))
                guard exportSize >= stream.count else {
                    throw CompiledFixtureCopies.Failure(description: "the export trie holds \(exportSize) bytes, the stream needs \(stream.count)")
                }
                bytes.replaceSubrange(exportOffset ..< exportOffset + stream.count, with: stream)
                CompiledFixtureCopies.write(UInt32(exportOffset), at: commandOffset + 8, in: &bytes)
                CompiledFixtureCopies.write(UInt32(stream.count), at: commandOffset + 12, in: &bytes)
                return
            }
            guard commandSize > 0 else { break }
            commandOffset += commandSize
        }
        throw CompiledFixtureCopies.Failure(description: "no LC_DYLD_INFO_ONLY load command")
    }
}
