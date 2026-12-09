import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences

/// The memory of a standalone file rebased through the `LC_DYLD_INFO` rebase
/// opcodes reads its slots the way a file with chained fixups does: a slot
/// the rebase stream lists reads as its target moved by the file's slide,
/// and a word no fixup covers reads as nothing rather than as an address
/// made of whatever it stores.
@Suite("Memory of a file rebased through opcodes")
struct OpcodeRebaseMemoryTests {
    /// Where the analyzer places the file: away from its own addresses, so a
    /// slot read without the slide would point elsewhere.
    static let slide = 0x10_0000

    static let source = """
    int memoryRebaseTarget = 42;
    int *memoryRebasedPointer = &memoryRebaseTarget;
    /* Looks like an address of the image, and is no pointer. */
    unsigned long long memoryNotAPointer = 0x100004000ULL;

    int main(void) { return *memoryRebasedPointer + (int)memoryNotAPointer; }
    """

    static func machOFile() throws -> MachOFile {
        let url = try FixtureCompiler.shared.executable(
            named: "OpcodeRebaseMemory",
            language: .c,
            source: source,
            arguments: ["-O0", "-Wl,-no_fixup_chains", "-mmacosx-version-min=11.0"]
        )
        return try HostSlice.machOFile(at: url)
    }

    static func address(of symbolName: String, in machO: MachOFile) throws -> UInt {
        let symbol = try #require(machO.symbols.first { $0.name == symbolName }, "no \(symbolName) in the symbol table")
        return UInt(symbol.offset)
    }

    @Test("A rebased slot reads as its target, slid with the file")
    func rebasedSlotReadsAsItsSlidTarget() throws {
        let machO = try Self.machOFile()
        #expect(machO.dyldChainedFixups == nil)
        let storage = FileCrossReferenceMemory.storage(files: [(machO, Self.slide)])
        let memory = FileCrossReferenceMemory(storage: storage)
        let slotAddress = try Self.address(of: "_memoryRebasedPointer", in: machO)
        let targetAddress = try Self.address(of: "_memoryRebaseTarget", in: machO)
        #expect(memory.slotContent(at: slotAddress + UInt(Self.slide)) == .address(targetAddress + UInt(Self.slide)))
        withExtendedLifetime(storage) {}
    }

    @Test("A word no fixup covers reads as nothing")
    func wordNoFixupCoversReadsAsNothing() throws {
        let machO = try Self.machOFile()
        let storage = FileCrossReferenceMemory.storage(files: [(machO, Self.slide)])
        let memory = FileCrossReferenceMemory(storage: storage)
        let wordAddress = try Self.address(of: "_memoryNotAPointer", in: machO)
        #expect(memory.slotContent(at: wordAddress + UInt(Self.slide)) == nil)
        withExtendedLifetime(storage) {}
    }
}
