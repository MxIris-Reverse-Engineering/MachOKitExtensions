import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import MachOUnwindTables

/// A function's language-specific data area, parsed: its call-site records,
/// their landing pads and action chains.
@Suite(.enabled(if: UnwindTablesFixture.isSupported, "the fixture is linked for arm64"))
struct LanguageSpecificDataAreaTests {
    private static func dataArea(ofFunctionNamed name: String) throws -> (start: UInt64, dataArea: LanguageSpecificDataArea) {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())
        let start = try UnwindTablesFixture.address(ofSymbolNamed: name, in: machO)
        let dataArea = try #require(try UnwindTableReader(images: images).languageSpecificDataArea(ofFunctionAt: start, inImageAt: 0))
        return (start, dataArea)
    }

    private static func callSitesWithLandingPads(ofFunctionNamed name: String) throws -> [CallSite] {
        try dataArea(ofFunctionNamed: name).dataArea.callSites.filter { $0.landingPad != nil }
    }

    // MARK: - Compiled shapes

    /// `catch (const std::runtime_error &)` names a type-table entry; the
    /// type lives in libc++abi, so the entry is a slot.
    @Test func aCatchClauseNamesItsTypeTableEntry() throws {
        let callSites = try Self.callSitesWithLandingPads(ofFunctionNamed: "_catchesRuntimeError")
        let catching = callSites.filter { callSite in
            if callSite.actions.count == 1, case .catchType(let entry?) = callSite.actions[0] {
                if case .indirect = entry { true } else { false }
            } else {
                false
            }
        }
        #expect(!catching.isEmpty, "call sites: \(callSites)")
    }

    /// `catch (...)` is a null type-table entry.
    @Test func aCatchAllClauseHasANullTypeTableEntry() throws {
        let callSites = try Self.callSitesWithLandingPads(ofFunctionNamed: "_catchesEverything")
        #expect(callSites.contains { $0.actions == [.catchType(nil)] }, "call sites: \(callSites)")
    }

    /// A destructor run while unwinding is a landing pad with no action.
    @Test func aCleanupHasNoAction() throws {
        let callSites = try Self.callSitesWithLandingPads(ofFunctionNamed: "_cleansUp")
        #expect(callSites.contains { $0.actions.isEmpty }, "call sites: \(callSites)")
    }

    /// Calls outside any `try` are listed too, with no landing pad.
    @Test func aCallSiteWithoutALandingPadIsKept() throws {
        let (_, dataArea) = try Self.dataArea(ofFunctionNamed: "_catchesRuntimeError")
        #expect(dataArea.callSites.contains { $0.landingPad == nil }, "call sites: \(dataArea.callSites)")
    }

    /// Two calls of one `try`, with a call inside a scope that has a
    /// destructor between them, land at one pad in two records.
    @Test func callSitesSharingALandingPadAreEachRecorded() throws {
        let callSites = try Self.callSitesWithLandingPads(ofFunctionNamed: "_sharesALandingPad")
        let landingPadCounts = Dictionary(grouping: callSites, by: { $0.landingPad }).mapValues(\.count)
        #expect(landingPadCounts.values.contains { $0 >= 2 }, "call sites: \(callSites)")
        #expect(Set(callSites.map(\.landingPad)).count >= 2, "the destructor's scope lands elsewhere: \(callSites)")
    }

    /// Two `catch` clauses make a chain of two, in source order.
    @Test func anActionChainKeepsItsOrder() throws {
        let callSites = try Self.callSitesWithLandingPads(ofFunctionNamed: "_catchesInOrder")
        let chains = callSites.map(\.actions).filter { $0.count == 2 }
        let chain = try #require(chains.first, "call sites: \(callSites)")
        guard case .catchType(let first?) = chain[0], case .catchType(let second?) = chain[1] else {
            Issue.record("not two catches of a type: \(chain)")
            return
        }
        #expect(first != second)
    }

    /// Every landing pad lies in the function, past the instructions it
    /// covers.
    @Test func everyLandingPadLiesInItsFunction() throws {
        let (machO, images) = try UnwindTablesFixture.images(ofFileAt: UnwindTablesFixture.libraryURL())
        let table = images.transientFunctionTable(ofImageAt: 0)
        let reader = UnwindTableReader(images: images)
        for name in ["_catchesRuntimeError", "_catchesEverything", "_cleansUp", "_catchesInOrder", "_sharesALandingPad"] {
            let start = try UnwindTablesFixture.address(ofSymbolNamed: name, in: machO)
            let end = table.end(ofFunctionAt: try #require(table.functionIndex(containing: start)))
            let dataArea = try #require(try reader.languageSpecificDataArea(ofFunctionAt: start, inImageAt: 0))
            for callSite in dataArea.callSites {
                #expect(callSite.addresses.lowerBound >= start && callSite.addresses.upperBound <= end, "\(name): \(callSite)")
                if let landingPad = callSite.landingPad {
                    #expect((start ..< end).contains(landingPad), "\(name): \(callSite)")
                }
            }
        }
    }

    // MARK: - Hand-made tables

    /// The bytes of a data area at `baseAddress`, parsed for a function at
    /// `functionStart`.
    private static func parse(_ bytes: [UInt8], baseAddress: UInt64 = 0x1000, functionStart: UInt64 = 0x2000) throws(UnwindTableError) -> LanguageSpecificDataArea {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 8)
        defer { buffer.deallocate() }
        buffer.copyBytes(from: bytes)
        return try LanguageSpecificDataArea(parsing: UnsafeRawBufferPointer(buffer), at: baseAddress, functionStart: functionStart)
    }

    /// A PC-relative, indirect type-table entry (`0x9b`) is its own address
    /// plus its value, and names a slot.
    @Test func indirectAndProgramCounterRelativeEncodingsAreRead() throws {
        let dataArea = try Self.parse([
            0xFF,  // LPStart omitted: landing pads count from the function
            0x9B, 0x0C,  // TType: indirect | pcrel | sdata4, table ends 12 bytes on
            0x01, 0x04,  // call sites in ULEB128, 4 bytes of them
            0x00, 0x04, 0x08, 0x01,  // [+0, +4) -> +8, first action record
            0x01, 0x00,  // type filter 1, end of chain
            0x00, 0x01, 0x00, 0x00,  // entry 1: 0x100 from its own address, 0x100b
        ])

        #expect(dataArea.address == 0x1000)
        #expect(dataArea.callSites == [
            CallSite(addresses: 0x2000 ..< 0x2004, landingPad: 0x2008, actions: [.catchType(.indirect(slotAddress: 0x110B))]),
        ])
    }

    /// A chain of two records follows each record's offset to the next.
    @Test func aChainOfRecordsFollowsTheirOffsets() throws {
        let dataArea = try Self.parse([
            0xFF,
            0x03, 0x12,  // TType: udata4, table ends 18 bytes on
            0x01, 0x04,
            0x00, 0x04, 0x08, 0x01,
            0x01, 0x01,  // type filter 1, next record 1 byte past this field
            0x02, 0x00,  // type filter 2, end of chain
            0x00, 0x30, 0x00, 0x00,  // entry 2: 0x3000
            0x00, 0x40, 0x00, 0x00,  // entry 1: 0x4000
        ])

        #expect(dataArea.callSites.map(\.actions) == [[.catchType(.direct(address: 0x4000)), .catchType(.direct(address: 0x3000))]])
    }

    /// A record with no action is a cleanup, and one with no landing pad
    /// lets exceptions through.
    @Test func recordsWithoutActionOrLandingPadAreKept() throws {
        let dataArea = try Self.parse([
            0xFF,
            0xFF,  // no type table
            0x01, 0x08,
            0x00, 0x04, 0x00, 0x00,  // [+0, +4): no landing pad, no action
            0x04, 0x04, 0x10, 0x00,  // [+4, +8) -> +0x10, no action
        ])

        #expect(dataArea.callSites == [
            CallSite(addresses: 0x2000 ..< 0x2004, landingPad: nil, actions: []),
            CallSite(addresses: 0x2004 ..< 0x2008, landingPad: 0x2010, actions: []),
        ])
    }

    /// A call-site table longer than the section is an error.
    @Test func aTruncatedTableIsAnError() {
        #expect(throws: UnwindTableError.self) {
            try Self.parse([0xFF, 0xFF, 0x01, 0x10, 0x00, 0x04])
        }
    }

    /// A range whose length wraps past the end of the address space is an
    /// error, not a range ending before it starts.
    @Test func aRangeWhoseEndWrapsIsAnError() {
        #expect(throws: UnwindTableError.self) {
            try Self.parse([
                0xFF, 0xFF,
                0x0B, 0x0D,  // call sites in sdata4, 13 bytes of them
                0x00, 0x00, 0x00, 0x00,  // start +0
                0xFF, 0xFF, 0xFF, 0xFF,  // length -1
                0x00, 0x00, 0x00, 0x00,  // no landing pad
                0x00,
            ])
        }
    }

    /// The largest ULEB128 a table can spell, `Int.max`, as each of the
    /// offsets positions are computed from: the type table's end, the
    /// call-site table's length, a record's action.
    @Test func anOffsetPastTheAddressSpaceIsAnError() {
        let intMaximum: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]
        #expect(throws: UnwindTableError.self, "type-table offset") {
            try Self.parse([0xFF, 0x03] + intMaximum + [0x01, 0x00])
        }
        #expect(throws: UnwindTableError.self, "call-site table length") {
            try Self.parse([0xFF, 0xFF, 0x01] + intMaximum)
        }
        #expect(throws: UnwindTableError.self, "action") {
            try Self.parse([0xFF, 0xFF, 0x01, 0x0C, 0x00, 0x04, 0x08] + intMaximum)
        }
    }

    /// A type filter whose entry lies past the address space (2^61 entries of
    /// four bytes) is an error.
    @Test func aTypeFilterPastTheAddressSpaceIsAnError() {
        #expect(throws: UnwindTableError.self) {
            try Self.parse([
                0xFF,
                0x03, 0x0E,
                0x01, 0x04,
                0x00, 0x04, 0x08, 0x01,
                0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x20,  // type filter 2^61
                0x00,
            ])
        }
    }

    /// An action record whose next record lies past the address space —
    /// ten bytes of SLEB128 spell `Int64.max` — is an error.
    @Test func aNextRecordPastTheAddressSpaceIsAnError() {
        #expect(throws: UnwindTableError.self) {
            try Self.parse([
                0xFF, 0xFF,
                0x01, 0x04,
                0x00, 0x04, 0x08, 0x01,
                0x00,  // a cleanup
                0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00,  // next record Int64.max on
            ])
        }
    }

    /// A nine-byte SLEB128 whose last byte carries the sign is extended
    /// through bit 63: -2^62, a filter as negative as any can be.
    @Test func aNineByteSignedValueIsSignExtended() throws {
        let dataArea = try Self.parse([
            0xFF, 0xFF,
            0x01, 0x04,
            0x00, 0x04, 0x08, 0x01,
            0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x40,  // type filter -2^62
            0x00,
        ])

        #expect(dataArea.callSites.map(\.actions) == [[.exceptionSpecification(filter: -(1 << 62))]])
    }

    /// A call-site encoding of an unknown format is an error naming it.
    @Test func anUnknownPointerEncodingIsAnError() {
        #expect(throws: UnwindTableError.unsupportedPointerEncoding(0x0D)) {
            try Self.parse([0xFF, 0xFF, 0x0D, 0x04, 0x00, 0x04, 0x08, 0x00])
        }
    }
}

/// The data areas of AppKit in the archived macOS 27.2 cache, the build the
/// proposal compared with Hopper: a fixed input, unlike the running system's
/// cache.
@Suite(.enabled(if: ArchivedAppKit.cacheExists, "this Mac has no archived macOS 27.2 cache"))
struct ArchivedAppKitDataAreaTests {
    /// `+[NSColor disabledControlTextColor]`: seven call-site records, four
    /// with a landing pad — a catch of everything, two cleanups and a catch
    /// of everything again — as Hopper lists its try blocks.
    @Test func theLockedGetterHasItsSevenCallSites() throws {
        let (images, imageIndex) = try ArchivedAppKit.images()
        let start: UInt64 = 0x18A4_81178
        let dataArea = try #require(try UnwindTableReader(images: images).languageSpecificDataArea(ofFunctionAt: start, inImageAt: imageIndex))

        #expect(dataArea.callSites == [
            CallSite(addresses: 0x18A4_81178 ..< 0x18A4_811D8, landingPad: nil, actions: []),
            CallSite(addresses: 0x18A4_811D8 ..< 0x18A4_811E0, landingPad: 0x18A4_81220, actions: [.catchType(nil)]),
            CallSite(addresses: 0x18A4_811F0 ..< 0x18A4_81200, landingPad: 0x18A4_81234, actions: []),
            CallSite(addresses: 0x18A4_81218 ..< 0x18A4_8121C, landingPad: 0x18A4_8122C, actions: []),
            CallSite(addresses: 0x18A4_8121C ..< 0x18A4_8123C, landingPad: nil, actions: []),
            CallSite(addresses: 0x18A4_8123C ..< 0x18A4_81240, landingPad: 0x18A4_81248, actions: [.catchType(nil)]),
            CallSite(addresses: 0x18A4_81240 ..< 0x18A4_8124C, landingPad: nil, actions: []),
        ])
    }

    /// Every data area AppKit's functions have parses.
    @Test func everyDataAreaOfAppKitParses() throws {
        let (images, imageIndex) = try ArchivedAppKit.images()
        let reader = UnwindTableReader(images: images)
        var parsedCount = 0
        var failures: [String] = []
        for start in images.transientFunctionTable(ofImageAt: imageIndex).starts {
            do {
                if try reader.languageSpecificDataArea(ofFunctionAt: start, inImageAt: imageIndex) != nil { parsedCount += 1 }
            } catch {
                failures.append("0x\(String(start, radix: 16)): \(error)")
            }
        }
        #expect(parsedCount > 1000, "only \(parsedCount) data areas")
        #expect(failures.isEmpty, "\(failures.count) failures:\n\(failures.prefix(10).joined(separator: "\n"))")
    }
}

/// AppKit in the archived macOS 27.2 dyld shared cache.
enum ArchivedAppKit {
    static let cachePath = DyldSharedCachePath.macOS("27.2")
    static let imagePath = "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"

    static var cacheExists: Bool {
        FileManager.default.fileExists(atPath: cachePath.path)
    }

    static func images() throws -> (images: CodeImageSet, imageIndex: Int) {
        let cache = try FullDyldCache(url: cachePath.url)
        let images = CodeImageSet.dyldCache(
            cache,
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        guard let imageIndex = images.imageIndex(forPath: imagePath) else {
            throw FixtureLookupError(description: "no AppKit in \(cachePath)")
        }
        return (images, imageIndex)
    }
}
