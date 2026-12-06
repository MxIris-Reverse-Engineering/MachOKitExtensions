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

    @Test func aSymbolOfTheSameSectionStillIs() throws {
        let (_, images, labeled) = try Self.fixture()
        let nearestSymbol = images.nearestSymbol(toUnslid: labeled + 8, inImageAt: 0)
        #expect(nearestSymbol?.name == "_labeled")
        #expect(nearestSymbol?.offset == 8)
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
