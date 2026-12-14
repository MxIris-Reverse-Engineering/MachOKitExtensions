import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import MachOUnwindTables

/// `UnwindTableReader` finds a function's language-specific data area
/// through `__unwind_info`'s LSDA index, keyed by the function's exact start.
@Suite(.enabled(if: UnwindTablesFixture.isSupported, "the fixture is linked for arm64"))
struct CompactUnwindTests {
    /// A function with a landing pad is listed in the LSDA index, and its
    /// data area lies in `__gcc_except_tab`.
    @Test func aFunctionWithHandlersFindsItsDataAreaThroughCompactUnwind() throws {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_catchesRuntimeError", in: machO)
        let location = try #require(try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0))

        #expect(location.source == .compactUnwind)
        let exceptionTable = try #require(UnwindTablesFixture.sectionRange(named: "__gcc_except_tab", in: machO))
        #expect(exceptionTable.contains(location.address))
    }

    /// A function that catches nothing and cleans up nothing has no data
    /// area.
    @Test func aFunctionWithoutHandlersHasNoDataArea() throws {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_plainFunction", in: machO)

        #expect(try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0) == nil)
    }

    /// The LSDA index is keyed by a function's start: an address inside a
    /// function that has a data area names none.
    @Test func anAddressThatStartsNoFunctionHasNoDataArea() throws {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_catchesRuntimeError", in: machO)
        let reader = UnwindTableReader(images: images)
        try #require(try reader.languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0) != nil)

        #expect(try reader.languageSpecificDataAreaLocation(ofFunctionAt: start + 4, inImageAt: 0) == nil)
    }

    /// The unwinder looks a function up in the LSDA index only when its
    /// compact encoding carries `UNWIND_HAS_LSDA`: with the bit cleared, the
    /// listing in the index is not read.
    @Test func anEncodingWithoutTheLSDABitNamesNoDataArea() throws {
        let library = try UnwindTablesFixture.libraryURL()
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: library)
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_catchesRuntimeError", in: machO)
        try #require(try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0) != nil)

        // The function's encoding, as llvm-objdump reads it.
        let listing = try DeveloperTool.output(of: ["llvm-objdump", "--unwind-info", library.path])
        let entry = try Regex("function offset=0x0*\(String(start, radix: 16)), encoding(\\[[0-9]+\\])?=0x([0-9a-f]+)")
        let match = try #require(listing.firstMatch(of: entry), "llvm-objdump lists no encoding for 0x\(String(start, radix: 16))")
        let encoding = try #require(UInt32(match.output[2].substring ?? "", radix: 16))
        let hasLanguageSpecificDataArea: UInt32 = 0x4000_0000
        try #require(encoding & hasLanguageSpecificDataArea != 0)

        let patched = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, file in
            guard let unwindInfo = file.sections64.first(where: { $0.segmentName == "__TEXT" && $0.sectionName == "__unwind_info" }) else {
                throw CompiledFixtureCopies.Failure(description: "the library has no __unwind_info")
            }
            var replacements = 0
            for position in stride(from: unwindInfo.offset, to: unwindInfo.offset + unwindInfo.size - 3, by: 4) {
                let word = bytes[position ..< position + 4].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                guard word == encoding else { continue }
                CompiledFixtureCopies.write(encoding & ~hasLanguageSpecificDataArea, at: position, in: &bytes)
                replacements += 1
            }
            guard replacements > 0 else {
                throw CompiledFixtureCopies.Failure(description: "the encoding 0x\(String(encoding, radix: 16)) is not in __unwind_info")
            }
        }
        let (patchedMachO, patchedImages) = try UnwindTablesFixture.images(ofFileAt: patched)
        let patchedStart = try UnwindTablesFixture.address(ofSymbolNamed: "_catchesRuntimeError", in: patchedMachO)

        #expect(try UnwindTableReader(images: patchedImages).languageSpecificDataAreaLocation(ofFunctionAt: patchedStart, inImageAt: 0) == nil)
    }

    /// An index past the image set is an error, not a missing data area.
    @Test func anImageIndexPastTheSetIsAnError() throws {
        let (_, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())

        #expect(throws: UnwindTableError.noImage(at: 1)) {
            try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: 0, inImageAt: 1)
        }
    }
}
