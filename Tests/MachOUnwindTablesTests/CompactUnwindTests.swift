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

    /// An image linked without `__unwind_info` names no data area, though
    /// its `__eh_frame` still describes the function.
    @Test func anImageWithoutUnwindInfoHasNoDataArea() throws {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryWithoutCompactUnwindURL())
        try #require(UnwindTablesFixture.sectionRange(named: "__unwind_info", in: machO) == nil, "the linker wrote __unwind_info anyway")
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_catchesRuntimeError", in: machO)

        #expect(try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0) == nil)
    }

    /// An index past the image set is an error, not a missing data area.
    @Test func anImageIndexPastTheSetIsAnError() throws {
        let (_, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())

        #expect(throws: UnwindTableError.noImage(at: 1)) {
            try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: 0, inImageAt: 1)
        }
    }
}
