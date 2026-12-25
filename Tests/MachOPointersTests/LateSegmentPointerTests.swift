#if os(macOS)
import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
import MachOReading
import MachOResolving
import MachOPointers

/// Pointers into a segment that follows a zero-filled one, whose place in
/// the file is not its distance from the image's start.
///
/// A rebase answers that distance. Taken for the place in the file it is the
/// same number in most binaries — a linker puts nothing but `__LINKEDIT`
/// after `__DATA` unless asked to — and in a library linked at zero it is
/// the address as well, which the segments convert. In an executable whose
/// `__LATE` segment comes after 256 KB of zero-filled `__DATA`, reading it as
/// the file offset led 256 KB too far.
@Suite
struct LateSegmentPointerTests {
    enum Linking: String, CaseIterable, Sendable {
        case chainedFixups = "-Wl,-fixup_chains"
        case rebaseOpcodes = "-Wl,-no_fixup_chains"
    }

    @Test(arguments: Linking.allCases)
    func anExecutablesPointerIntoALateSegmentReachesItsTarget(linking: Linking) throws {
        let file = try MachOFile(url: FixtureCompiler.shared.executable(
            named: "LateSegmentExecutable", language: .c, source: Self.source + "int main(void) { return 0; }\n", arguments: ["-arch", "arm64", "-O1", linking.rawValue]
        ))
        try Self.expectPointersToReachTheirTargets(in: file)
    }

    @Test(arguments: Linking.allCases)
    func aLibrarysPointerIntoALateSegmentReachesItsTarget(linking: Linking) throws {
        let file = try MachOFile(url: FixtureCompiler.shared.dynamicLibrary(
            named: "LateSegmentLibrary", language: .c, source: Self.source, arguments: ["-arch", "arm64", "-O1", linking.rawValue]
        ))
        try Self.expectPointersToReachTheirTargets(in: file)
    }

    /// A host's reader that wraps the file and forwards the two resolutions
    /// it knows of answers for the third as the file does.
    @Test func aWrapperThatForwardsOnlyTheRebaseLeadsPointersToTheSameTarget() throws {
        let file = try MachOFile(url: FixtureCompiler.shared.executable(
            named: "LateSegmentExecutable", language: .c, source: Self.source + "int main(void) { return 0; }\n", arguments: ["-arch", "arm64", "-O1", Linking.chainedFixups.rawValue]
        ))
        let symbol = try #require(file.symbols.first { $0.name == "_pointerToLateValue" })
        let slotOffset = file.resolveOffset(at: UInt64(symbol.offset))
        let pointer = try #require(ForwardingReader<MachOFile, DeclaredWrapper>(file).resolveRebasedPointer(fileOffset: slotOffset))
        #expect(pointer == file.resolveRebasedPointer(fileOffset: slotOffset))
        #expect(pointer != file.resolveRebase(fileOffset: slotOffset))
    }

    /// A relative pointer from `__TEXT`, read as a record's field: the offset
    /// it leads to and the value a resolve reads are the same place.
    @Test(arguments: Linking.allCases)
    func aRelativeFieldIntoALateSegmentLeadsToItsTarget(linking: Linking) throws {
        let file = try MachOFile(url: FixtureCompiler.shared.dynamicLibrary(
            named: "LateSegmentLibrary", language: .c, source: Self.source, arguments: ["-arch", "arm64", "-O1", linking.rawValue]
        ))
        let symbol = try #require(file.symbols.first { $0.name == "_recordWithRelativeField" })
        let record: RecordWithRelativeField = try file.readWrapperElement(offset: file.resolveOffset(at: UInt64(symbol.offset)))
        let targetOffset = try #require(record.resolvedDirectOffset(from: \.target, in: file))
        #expect(try file.readElement(offset: targetOffset) == Int32(0x5566_7788))
        #expect(try record.layout.target.resolve(at: record.offset(of: \.target), in: file.context) == 0x5566_7788)
    }

    private struct RecordWithRelativeField: LocatableLayoutWrapper {
        struct Layout: LayoutProtocol {
            let target: RelativeDirectPointer<Int32>
        }

        var layout: Layout
        let offset: Int

        init(layout: Layout, offset: Int) {
            self.layout = layout
            self.offset = offset
        }
    }

    private static let source = """
    int initializedValue = 0x11223344;
    char zeroFilledValues[0x40000];
    __attribute__((section("__LATE,__late"))) int lateValue = 0x55667788;
    int *pointerToLateValue = &lateValue;
    int *pointerToInitializedValue = &initializedValue;
    __asm__(".section __TEXT,__const\\n.globl _recordWithRelativeField\\n.p2align 2\\n_recordWithRelativeField:\\n.long _lateValue - _recordWithRelativeField\\n.text\\n");

    """

    private static func expectPointersToReachTheirTargets(in file: MachOFile) throws {
        let late = try #require(file.segments64.first { $0.segmentName == "__LATE" })
        let text = try #require(file.segments64.first { $0.segmentName == "__TEXT" })
        #expect(late.virtualMemoryAddress - text.virtualMemoryAddress != late.fileOffset, "the segment is not displaced, so this shows nothing")
        for (name, value) in [("_pointerToLateValue", Int32(0x5566_7788)), ("_pointerToInitializedValue", 0x1122_3344)] {
            let symbol = try #require(file.symbols.first { $0.name == name })
            let slotOffset = file.resolveOffset(at: UInt64(symbol.offset))
            let pointer = try Pointer<Int32>.resolve(at: slotOffset, in: file.context)
            #expect(try pointer.resolve(in: file.context) == value, "\(name)")
            let symbolOrElement = try SymbolOrElementPointer<Int32>.resolve(at: slotOffset, in: file.context).resolve(in: file.context)
            #expect(symbolOrElement.resolved == value, "\(name)")
        }
    }
}

extension ForwardingReader: MachOBindRebaseResolving where Base == MachOFile {
    public func resolveBind(fileOffset: Int) -> String? {
        base.resolveBind(fileOffset: fileOffset)
    }

    public func resolveRebase(fileOffset: Int) -> UInt64? {
        base.resolveRebase(fileOffset: fileOffset)
    }
}
#endif
