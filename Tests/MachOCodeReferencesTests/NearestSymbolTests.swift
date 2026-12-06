import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences

/// The nearest symbol below an address names it only from the address's own
/// section, and a pointer value names the symbol starting exactly where it
/// points (evolution proposal `function-catalog-and-annotated-disassembly`,
/// step 6A).
///
/// The library is assembly, so that one section holds no symbol at all:
/// `__DATA,__unlabeled` follows `__DATA,__data`, whose `_labeled` is the
/// nearest symbol below everything after it.
@Suite(.enabled(if: ScanShapesFixture.isSupported, "the fixture is arm64 assembly"))
struct NearestSymbolTests {
    private static let assembly = """
        .section __TEXT,__text,regular,pure_instructions

        .globl _function
        .p2align 2
    _function:
        ret

        .section __DATA,__data
        .p2align 3
        .globl _labeled
    _labeled:
        .quad 1
        .quad 2

        .section __DATA,__unlabeled
        .p2align 3
        .quad 3
        .quad 4

        .subsections_via_symbols

    """

    private static func fixture() throws -> (machO: MachOFile, images: CodeImageSet, labeled: UInt64) {
        let library = try FixtureCompiler.shared.dynamicLibrary(
            named: "NearestSymbolShapes",
            language: .c,
            sourceFiles: [FixtureSourceFile(name: "NearestSymbolShapes.s", contents: assembly)]
        )
        let machO = try HostSlice.machOFile(at: library)
        let images = CodeImageSet.files(
            [machO],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        let labeled = try #require(machO.symbols.first { $0.name == "_labeled" })
        return (machO, images, UInt64(labeled.offset))
    }

    private static func section(_ sectionName: String, of machO: MachOFile) throws -> Range<UInt64> {
        let section = try #require(machO.sections64.first { $0.segmentName == "__DATA" && $0.sectionName == sectionName }, "no __DATA,\(sectionName)")
        return UInt64(section.address) ..< UInt64(section.address) + UInt64(section.size)
    }

    @Test func aSymbolOfAnEarlierSectionIsNotTheNearest() throws {
        let (machO, images, labeled) = try Self.fixture()
        let unlabeled = try Self.section("__unlabeled", of: machO)
        try #require(labeled < unlabeled.lowerBound, "the linker put __unlabeled before __data")
        let address = unlabeled.lowerBound + 8
        #expect(images.nearestSymbol(toUnslid: address, inImageAt: 0) == nil)
        let place = images.place(ofUnslid: address)
        #expect(place.sectionName == "__unlabeled")
        guard case .data(let nearestSymbol) = place.content else {
            Issue.record("\(place.content)")
            return
        }
        #expect(nearestSymbol == nil, "\(String(describing: nearestSymbol))")
    }

    /// The end of `__DATA` past its last section: mapped, in no section.
    @Test func anAddressInNoSectionHasNoNearestSymbol() throws {
        let (machO, images, labeled) = try Self.fixture()
        let segment = try #require(machO.segments64.first { $0.segmentName == "__DATA" })
        let segmentEnd = UInt64(segment.layout.vmaddr) + UInt64(segment.layout.vmsize)
        let lastSectionEnd = machO.sections64.filter { $0.segmentName == "__DATA" }.map { UInt64($0.address) + UInt64($0.size) }.max() ?? 0
        try #require(lastSectionEnd < segmentEnd - 8, "__DATA has no room past its sections")
        let address = segmentEnd - 8
        try #require(labeled < address)
        #expect(images.nearestSymbol(toUnslid: address, inImageAt: 0) == nil)
        let place = images.place(ofUnslid: address)
        #expect(place.segmentName == "__DATA")
        #expect(place.sectionName == nil)
        guard case .data(let nearestSymbol) = place.content else {
            Issue.record("\(place.content)")
            return
        }
        #expect(nearestSymbol == nil, "\(String(describing: nearestSymbol))")
    }

    /// A zero-length label closing `__DATA,__data` and exported: the linker
    /// puts it at the very address `__DATA,__unlabeled` starts at, where the
    /// symbol table files it under `__data` and the export trie under no
    /// section at all.
    private static let closingLabelAssembly = """
        .section __TEXT,__text,regular,pure_instructions

        .globl _function
        .p2align 2
    _function:
        ret

        .section __DATA,__data
        .p2align 3
        .globl _labeled
    _labeled:
        .quad 1
        .quad 2
        .globl _dataEnd
    _dataEnd:

        .section __DATA,__unlabeled
        .p2align 3
        .quad 3
        .quad 4

        .subsections_via_symbols

    """

    /// A label of the section before, lying where this one starts, is not
    /// this section's symbol. It was taken for one: the bound was the
    /// section's start address alone, which the label meets.
    @Test func aLabelClosingTheSectionBeforeIsNotTheNearest() throws {
        let library = try FixtureCompiler.shared.dynamicLibrary(
            named: "NearestSymbolClosingLabel",
            language: .c,
            sourceFiles: [FixtureSourceFile(name: "NearestSymbolClosingLabel.s", contents: Self.closingLabelAssembly)]
        )
        let machO = try HostSlice.machOFile(at: library)
        let images = CodeImageSet.files(
            [machO],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        let unlabeled = try Self.section("__unlabeled", of: machO)
        let dataEnd = try #require(machO.symbols.first { $0.name == "_dataEnd" })
        try #require(UInt64(dataEnd.offset) == unlabeled.lowerBound, "the linker did not put _dataEnd where __unlabeled starts")
        try #require(machO.exportedSymbols.contains { $0.name == "_dataEnd" }, "_dataEnd is not exported")

        #expect(images.nearestSymbol(toUnslid: unlabeled.lowerBound, inImageAt: 0) == nil)
        #expect(images.nearestSymbol(toUnslid: unlabeled.lowerBound + 8, inImageAt: 0) == nil)
        // `__data` itself still reads its own symbol.
        let labeled = try #require(machO.symbols.first { $0.name == "_labeled" })
        let nearestInData = images.nearestSymbol(toUnslid: UInt64(labeled.offset) + 8, inImageAt: 0)
        #expect(nearestInData?.name == "_labeled")
        #expect(nearestInData?.offset == 8)
    }

    @Test func aSymbolOfTheSameSectionStillIs() throws {
        let (_, images, labeled) = try Self.fixture()
        let nearestSymbol = images.nearestSymbol(toUnslid: labeled + 8, inImageAt: 0)
        #expect(nearestSymbol?.name == "_labeled")
        #expect(nearestSymbol?.offset == 8)
    }

    /// An executable's `__mh_execute_header` lies at its Mach header, in
    /// `__TEXT` before every section: the address `___dso_handle` stands for,
    /// which `#dsohandle`, `os_log` and `__cxa_atexit` take with `adrp; add`.
    /// A symbol starting exactly at an address in no section still names it;
    /// the section bound exists against a far symbol plus an offset, not
    /// against an exact hit.
    @Test func aSymbolStartingAtAnAddressInNoSectionNamesIt() throws {
        let executable = try FixtureCompiler.shared.executable(named: "NearestSymbolHeader", language: .c, source: "int main(void) { return 0; }")
        let machO = try HostSlice.machOFile(at: executable)
        let images = CodeImageSet.files(
            [machO],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        let header = try #require(machO.symbols.first { $0.name == "__mh_execute_header" })
        let headerAddress = UInt64(header.offset)
        try #require(!machO.sections64.contains { headerAddress >= UInt64($0.address) && headerAddress - UInt64($0.address) < UInt64($0.size) }, "a section holds the Mach header")

        let nearestSymbol = images.nearestSymbol(toUnslid: headerAddress, inImageAt: 0)
        #expect(nearestSymbol?.name == "__mh_execute_header")
        #expect(nearestSymbol?.offset == 0)
        let place = images.place(ofUnslid: headerAddress)
        #expect(place.segmentName == "__TEXT")
        #expect(place.sectionName == nil)
        guard case .data(let placeSymbol) = place.content else {
            Issue.record("\(place.content)")
            return
        }
        #expect(placeSymbol?.name == "__mh_execute_header")
        #expect(placeSymbol?.offset == 0)
        let pointed = images.symbol(atRuntimeAddress: images.images[0].runtimeAddress(ofUnslid: headerAddress))
        #expect(pointed?.imageIndex == 0)
        #expect(pointed?.name == "__mh_execute_header")
        // Past the header, still in no section: no symbol plus an offset.
        #expect(images.nearestSymbol(toUnslid: headerAddress + 8, inImageAt: 0) == nil)
    }

    /// A pointer to `_labeled` names it; a pointer into it names nothing.
    @Test func aPointerValueNamesTheSymbolStartingThere() throws {
        let (_, images, labeled) = try Self.fixture()
        let symbol = images.symbol(atRuntimeAddress: images.images[0].runtimeAddress(ofUnslid: labeled))
        #expect(symbol?.imageIndex == 0)
        #expect(symbol?.name == "_labeled")
        #expect(images.symbol(atRuntimeAddress: images.images[0].runtimeAddress(ofUnslid: labeled + 8)) == nil)
    }
}
