import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import MachOUnwindTables

/// A function unwound through DWARF takes its language-specific data area
/// from its frame description entry, as the unwinder does: the fixture's
/// two assembly functions, whose compact encodings name their entries, and
/// the same two in the library linked without `__unwind_info`, where the
/// entries are searched for.
@Suite(.enabled(if: UnwindTablesFixture.isSupported, "the fixture is linked for arm64"))
struct FrameDescriptionEntryTests {
    /// The DWARF-mode function's data area comes from its entry, lies in
    /// `__gcc_except_tab`, and reads as the one `try` around one call it
    /// was compiled from: a catch of everything, then the rest of the
    /// function with no landing pad.
    @Test func aDwarfModeFunctionTakesItsDataAreaFromItsFrameDescriptionEntry() throws {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_dwarfDescribedCatch", in: machO)
        let reader = UnwindTableReader(images: images)
        let location = try #require(try reader.languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0))

        #expect(location.source == .frameDescriptionEntry)
        let exceptionTable = try #require(UnwindTablesFixture.sectionRange(named: "__gcc_except_tab", in: machO))
        #expect(exceptionTable.contains(location.address))
        let dataArea = try #require(try reader.languageSpecificDataArea(ofFunctionAt: start, inImageAt: 0))
        #expect(Self.relativeCallSites(of: dataArea, start: start) == Self.dwarfDescribedCatchCallSites)
    }

    /// A DWARF-mode function whose entry hangs off a common information
    /// entry with no LSDA encoding has no data area.
    @Test func aCommonInformationEntryWithoutAnLSDAEncodingGivesNoDataArea() throws {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_dwarfDescribedPlain", in: machO)

        #expect(try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0) == nil)
    }

    /// Without `__unwind_info`, the entry starting at the function is
    /// searched for, and gives the same data area; a function no entry
    /// covers has none.
    @Test func anImageWithoutUnwindInfoSearchesItsFrameDescriptionEntries() throws {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryWithoutCompactUnwindURL())
        try #require(UnwindTablesFixture.sectionRange(named: "__unwind_info", in: machO) == nil, "the linker wrote __unwind_info anyway")
        let reader = UnwindTableReader(images: images)

        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_dwarfDescribedCatch", in: machO)
        let location = try #require(try reader.languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0))
        #expect(location.source == .frameDescriptionEntry)
        let dataArea = try #require(try reader.languageSpecificDataArea(ofFunctionAt: start, inImageAt: 0))
        #expect(Self.relativeCallSites(of: dataArea, start: start) == Self.dwarfDescribedCatchCallSites)

        let plainStart = try UnwindTablesFixture.address(ofSymbolNamed: "_dwarfDescribedPlain", in: machO)
        #expect(try reader.languageSpecificDataAreaLocation(ofFunctionAt: plainStart, inImageAt: 0) == nil)
        let compiledStart = try UnwindTablesFixture.address(ofSymbolNamed: "_catchesRuntimeError", in: machO)
        #expect(try reader.languageSpecificDataAreaLocation(ofFunctionAt: compiledStart, inImageAt: 0) == nil, "a compiled function has no entry to be found")
    }

    /// An augmentation letter no unwinder knows is passed over, as the
    /// unwinder passes it over: the signal frame's `zPLRS` rewritten to
    /// `zPLRX` still gives the data area.
    @Test func anUnknownAugmentationLetterIsIgnoredAsTheUnwinderDoes() throws {
        let patched = try CompiledFixtureCopies.patchedCopy(of: UnwindTablesFixture.libraryURL()) { bytes, _ in
            let augmentation = Data("zPLRS\u{0}".utf8)
            guard let range = bytes.range(of: augmentation) else {
                throw CompiledFixtureCopies.Failure(description: "no zPLRS common information entry")
            }
            bytes[range.lowerBound + 4] = UInt8(ascii: "X")
            guard bytes.range(of: augmentation) == nil else {
                throw CompiledFixtureCopies.Failure(description: "more than one zPLRS common information entry")
            }
        }
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: patched)
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_dwarfDescribedSignalFrame", in: machO)
        let location = try #require(try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0))

        #expect(location.source == .frameDescriptionEntry)
    }

    /// An entry whose 64-bit length runs past the address space is an error
    /// of the image, not a crash: the search over `__eh_frame` meets it
    /// first.
    @Test func anEntryLengthPastTheAddressSpaceIsAnError() throws {
        let patched = try CompiledFixtureCopies.patchedCopy(of: UnwindTablesFixture.libraryWithoutCompactUnwindURL()) { bytes, file in
            guard let exceptionFrameSection = file.sections64.first(where: { $0.segmentName == "__TEXT" && $0.sectionName == "__eh_frame" }) else {
                throw CompiledFixtureCopies.Failure(description: "the library has no __eh_frame")
            }
            CompiledFixtureCopies.write(UInt32.max, at: exceptionFrameSection.offset, in: &bytes)
            CompiledFixtureCopies.write(UInt64(Int64.max), at: exceptionFrameSection.offset + 4, in: &bytes)
        }
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: patched)
        let start = try UnwindTablesFixture.address(ofSymbolNamed: "_dwarfDescribedCatch", in: machO)

        #expect(throws: UnwindTableError.self) {
            try UnwindTableReader(images: images).languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0)
        }
    }

    // MARK: - Helpers

    /// `_dwarfDescribedCatch`'s records, counted from its start: the call at
    /// +8 catches everything at the landing pad at +0x18; the rest of the
    /// function, from +0xc to its end at +0x2c, lets exceptions through.
    private static let dwarfDescribedCatchCallSites = [
        RelativeCallSite(range: 0x8 ..< 0xC, landingPad: 0x18, actions: [.catchType(nil)]),
        RelativeCallSite(range: 0xC ..< 0x2C, landingPad: nil, actions: []),
    ]

    private struct RelativeCallSite: Equatable {
        let range: Range<UInt64>
        let landingPad: UInt64?
        let actions: [CallSiteAction]
    }

    private static func relativeCallSites(of dataArea: LanguageSpecificDataArea, start: UInt64) -> [RelativeCallSite] {
        dataArea.callSites.map { callSite in
            RelativeCallSite(
                range: (callSite.addresses.lowerBound - start) ..< (callSite.addresses.upperBound - start),
                landingPad: callSite.landingPad.map { $0 - start },
                actions: callSite.actions
            )
        }
    }
}
