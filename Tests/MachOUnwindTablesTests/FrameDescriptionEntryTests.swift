import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import MachOUnwindTables

/// A function described only in `__eh_frame` takes its language-specific
/// data area from its frame description entry. The fixture library linked
/// with `-no_compact_unwind` has no `__unwind_info`, so every function is.
@Suite(.enabled(if: UnwindTablesFixture.isSupported, "the fixture is linked for arm64"))
struct FrameDescriptionEntryTests {
    private static func dwarfOnlyLibrary() throws -> (machO: MachOFile, images: CodeImageSet) {
        let library = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryWithoutCompactUnwindURL())
        try #require(UnwindTablesFixture.sectionRange(named: "__unwind_info", in: library.machO) == nil, "the linker wrote __unwind_info anyway")
        try #require(UnwindTablesFixture.sectionRange(named: "__eh_frame", in: library.machO) != nil, "the linker wrote no __eh_frame")
        return library
    }

    /// A function with a landing pad takes its data area from its entry's
    /// augmentation data, and the area lies in `__gcc_except_tab`.
    @Test func aDwarfDescribedFunctionTakesItsDataAreaFromItsFrameDescriptionEntry() throws {
        let (machO, images) = try Self.dwarfOnlyLibrary()
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_catchesRuntimeError", in: machO)
        let location = try #require(try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0))

        #expect(location.source == .frameDescriptionEntry)
        let exceptionTable = try #require(UnwindTablesFixture.sectionRange(named: "__gcc_except_tab", in: machO))
        #expect(exceptionTable.contains(location.address))
    }

    /// A function whose entry hangs off a common information entry with no
    /// LSDA encoding has no data area.
    @Test func aCommonInformationEntryWithoutAnLSDAEncodingGivesNoDataArea() throws {
        let (machO, images) = try Self.dwarfOnlyLibrary()
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_plainFunction", in: machO)

        #expect(try UnwindTableReader(images: images).languageSpecificDataArea(ofFunctionAt: start, inImageAt: 0) == nil)
    }

    /// The same code reaches the same data area by either table: each
    /// function's call-site records, counted from its start, agree.
    @Test func eitherTableGivesTheSameDataArea() throws {
        let compact = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())
        let dwarfOnly = try Self.dwarfOnlyLibrary()
        for name in ["_catchesRuntimeError", "_catchesEverything", "_cleansUp", "_catchesInOrder", "_sharesALandingPad"] {
            let compactRecords = try Self.relativeCallSites(ofFunctionNamed: name, in: compact)
            let dwarfOnlyRecords = try Self.relativeCallSites(ofFunctionNamed: name, in: dwarfOnly)
            #expect(compactRecords.map(\.range) == dwarfOnlyRecords.map(\.range), "\(name)")
            #expect(compactRecords.map(\.landingPad) == dwarfOnlyRecords.map(\.landingPad), "\(name)")
            #expect(compactRecords.map(\.actionCount) == dwarfOnlyRecords.map(\.actionCount), "\(name)")
        }
    }

    /// A function's call-site records with every address counted from the
    /// function's start, and how many actions each names: the type-table
    /// entries themselves lie elsewhere in the two libraries.
    private static func relativeCallSites(ofFunctionNamed name: String, in library: (machO: MachOFile, images: CodeImageSet)) throws -> [(range: Range<UInt64>, landingPad: UInt64?, actionCount: Int)] {
        let start = try UnwindTablesFixture.address(ofSymbolNamed: name, in: library.machO)
        let dataArea = try #require(try UnwindTableReader(images: library.images).languageSpecificDataArea(ofFunctionAt: start, inImageAt: 0), "\(name) has no data area")
        return dataArea.callSites.map { callSite in
            ((callSite.addresses.lowerBound - start) ..< (callSite.addresses.upperBound - start), callSite.landingPad.map { $0 - start }, callSite.actions.count)
        }
    }
}
