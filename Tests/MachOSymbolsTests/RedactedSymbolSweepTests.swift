#if canImport(Darwin)
import Foundation
import Testing
import MachOFixtureSupport
import MachOKit
import MachOKitExtensions
import MachOResolving
@_spi(Internals) @testable import MachOSymbols

/// An image of a device's dyld shared cache lists its local symbols as
/// `<redacted>`; the cache keeps their names apart
/// (`MachOFile.unmappedLocalSymbols`).
@Suite(.enabled(if: DyldSharedCachePath.iOS("26.0").isAvailable, "The archived dyld shared caches are not mounted"))
struct RedactedSymbolSweepTests {
    private static let quartzCorePath = "/System/Library/Frameworks/QuartzCore.framework/QuartzCore"

    /// `CA::Render::Updater::prepare_sublayer0`, which QuartzCore does not
    /// export, and where iOS 26.0 has it.
    private static let localFunctionName = "__ZN2CA6Render7Updater17prepare_sublayer0ERNS1_11GlobalStateERNS1_11LocalState0EPKNS0_5LayerE"
    private static let localFunctionAddress: UInt64 = 0x1_83A4_5D18

    private static func image(at path: String = quartzCorePath, inCacheAt url: URL = DyldSharedCachePath.iOS("26.0").url) throws -> (machOFile: MachOFile, sharedRegionStart: UInt64) {
        let cache = try FullDyldCache(url: url)
        return (try #require(cache.machOFile(by: .path(path))), cache.header.sharedRegionStart)
    }

    @Test("a local function of a device cache's image is indexed under its real name")
    func localFunctionIsIndexed() throws {
        let store = SymbolIndexStore(languageRegistry: StandInRecognition.swiftAndObjectiveCRuntimeRegistry)
        let (quartzCore, sharedRegionStart) = try Self.image()
        let offset = Int(Self.localFunctionAddress - sharedRegionStart)

        #expect(store.offset(ofSymbolNamed: Self.localFunctionName, in: quartzCore) == offset)
        #expect(store.symbols(for: offset, in: quartzCore)?.map(\.name) == [Self.localFunctionName])
        #expect(store.closestSymbols(at: offset + 4, in: quartzCore)?.map(\.name) == [Self.localFunctionName])
        #expect(store.isExported(name: Self.localFunctionName, in: quartzCore) == false)
    }

    @Test("no symbol is indexed as <redacted>", arguments: [true, false])
    func redactedIsNoName(hasSymbolsFile: Bool) throws {
        let store = SymbolIndexStore(languageRegistry: StandInRecognition.swiftAndObjectiveCRuntimeRegistry)
        try LinkedDyldSharedCache.withMainFile(of: .iOS("26.0"), symbolFile: hasSymbolsFile ? .original : .none) { mainFileURL in
            let (quartzCore, _) = try Self.image(inCacheAt: mainFileURL)
            #expect(!store.containsSymbol(named: "<redacted>", in: quartzCore))
            #expect(store.containsSymbol(named: Self.localFunctionName, in: quartzCore) == hasSymbolsFile)
        }
    }

    @Test("without the .symbols file, an address in a redacted function has no closest symbol")
    func redactedFunctionIsABoundary() throws {
        let store = SymbolIndexStore(languageRegistry: StandInRecognition.swiftAndObjectiveCRuntimeRegistry)
        try LinkedDyldSharedCache.withMainFile(of: .iOS("26.0"), symbolFile: .none) { mainFileURL in
            let (quartzCore, sharedRegionStart) = try Self.image(inCacheAt: mainFileURL)
            #expect(store.closestSymbols(at: Int(Self.localFunctionAddress - sharedRegionStart) + 4, in: quartzCore) == nil)
        }
    }

    @Test("a table of Swift names knows an iOS image kept its local symbols")
    func swiftTableHasLocalSymbols() throws {
        let (swiftUI, _) = try Self.image(at: "/System/Library/Frameworks/SwiftUI.framework/SwiftUI")
        let sweep = SymbolSweep(sweeping: swiftUI, routing: SwiftNameRouting(), classifier: StandInRecognition.swiftRegistry.classifier())
        #expect(sweep[.swift].hasLocalSymbols)
        #expect(sweep[.swift].symbolTable.rowCount > 100_000)
    }

    /// Files the Swift stand-in's names alone, as MachOSwiftSection's store
    /// does, and keeps nothing of the unnamed symbols.
    private struct SwiftNameRouting: SymbolTableRouting {
        enum Table: Hashable, Sendable {
            case swift
        }

        func table(forSymbolNamed name: UnsafePointer<CChar>, language: SymbolLanguage) -> Table? {
            language == .swiftStandIn ? .swift : nil
        }

        func offsetIndexing(in table: Table) -> SymbolOffsetIndexing {
            .byOffset
        }

        var mayReferenceStringTablesOfLoadedImages: Bool {
            true
        }
    }
}
#endif
