#if canImport(Darwin)
import Foundation
import Testing
import MachOFixtureSupport
import MachOKit
@_spi(Internals) @testable import MachOKitExtensions

private let quartzCorePath = "/System/Library/Frameworks/QuartzCore.framework/QuartzCore"

private let watchOSCache = DyldSharedCachePath(path: "\(DyldSharedCachePath.archiveRootPath)/watchOS/26.6/dyld_shared_cache_arm64_32", versionLabel: "watchOS 26.6")

@Suite(.enabled(if: DyldSharedCachePath.iOS("26.0").isAvailable, "The archived dyld shared caches are not mounted"))
struct UnmappedLocalSymbolTests {
    @Test("an iOS cache's image gets its local symbols from the .symbols file", arguments: HostDyldCacheLoading.allCases)
    func namesComeFromTheSymbolsFile(loading: HostDyldCacheLoading) throws {
        let quartzCore = try #require(try loading.image(atPath: quartzCorePath, inCacheAt: DyldSharedCachePath.iOS("26.0").url))
        let symbols = quartzCore.unmappedLocalSymbols

        #expect(symbols.count == 17498)
        let symbol = try #require(symbols.first { $0.address == 0x1_83A4_5D18 })
        #expect(symbol.name == "__ZN2CA6Render7Updater17prepare_sublayer0ERNS1_11GlobalStateERNS1_11LocalState0EPKNS0_5LayerE")
        #expect(symbol.sectionNumber == 1)
    }

    @Test(
        "every symbol an image lists as redacted has its name among the unmapped ones",
        arguments: [.iOS("13.0"), .iOS("14.0"), .iOS("15.0"), .iOS("26.0"), watchOSCache]
    )
    func everyRedactedSymbolHasAName(cachePath: DyldSharedCachePath) throws {
        try #require(cachePath.isAvailable)
        let machOFile = try #require(try FullDyldCache(url: cachePath.url).machOFile(by: .path("/usr/lib/libobjc.A.dylib")))
        let namedAddresses = Set(machOFile.unmappedLocalSymbols.filter { !$0.name.isEmpty }.map(\.address))
        let redactedAddresses = machOFile.symbols.filter { $0.name == "<redacted>" }.map { UInt64(UInt(bitPattern: $0.offset)) }

        #expect(redactedAddresses.count > 100)
        #expect(redactedAddresses.allSatisfy(namedAddresses.contains))
    }

    @Test("a cache without its .symbols file has none")
    func missingSymbolsFile() throws {
        #expect(try quartzCoreSymbols(besideSymbolFile: .none).isEmpty)
    }

    @Test("a cache beside another cache's .symbols file has none")
    func symbolsFileOfAnotherCache() throws {
        #expect(try quartzCoreSymbols(besideSymbolFile: .linked(to: URL(fileURLWithPath: DyldSharedCachePath.iOS("16.0").path + ".symbols"))).isEmpty)
    }

    @Test("a copy without the .symbols file does not hide the symbols of one that has it")
    func copiesOfOneCacheAnswerForThemselves() throws {
        #expect(try quartzCoreSymbols(besideSymbolFile: .none).isEmpty)
        #expect(try quartzCoreSymbols(besideSymbolFile: .original).count == 17498)
    }

    @Test("a standalone file and an image of the host's cache have none")
    func filesWithoutUnmappedSymbols() throws {
        let hostCache = try #require(FullDyldCache.cachedHost)
        let foundation = try #require(hostCache.machOFile(by: .name("Foundation")))
        #expect(foundation.unmappedLocalSymbols.isEmpty)

        guard case .fat(let fatFile) = try MachOKit.loadFromFile(url: URL(fileURLWithPath: "/usr/bin/curl")) else { return }
        for machOFile in try fatFile.machOFiles() {
            #expect(machOFile.unmappedLocalSymbols.isEmpty)
        }
    }

    @Test("the images of one cache share one opened .symbols file")
    func symbolsFileIsOpenedOnce() throws {
        let cache = try FullDyldCache(url: DyldSharedCachePath.iOS("26.0").url)
        let quartzCore = try #require(cache.machOFile(by: .path(quartzCorePath)))
        let runtimeLibrary = try #require(cache.machOFile(by: .path("/usr/lib/libobjc.A.dylib")))
        let symbolFile = try #require(quartzCore.unmappedLocalSymbols.cacheFile)
        #expect(runtimeLibrary.unmappedLocalSymbols.cacheFile === symbolFile)
        #expect(quartzCore.unmappedLocalSymbols.cacheFile === symbolFile)
    }

    @Test("a cache says whether the names it keeps apart can be read")
    func cacheKnowsWhetherItHasThem() throws {
        #expect(try DyldCache(url: DyldSharedCachePath.iOS("26.0").url).hasUnmappedLocalSymbols)
        #expect(try DyldCache(url: DyldSharedCachePath.iOS("14.0").url).hasUnmappedLocalSymbols)
        #expect(try !LinkedDyldSharedCache.withMainFile(of: .iOS("26.0"), symbolFile: .none) { try DyldCache(url: $0).hasUnmappedLocalSymbols })
        #expect(try !DyldCache(url: try #require(FullDyldCache.cachedHost).url).hasUnmappedLocalSymbols)
    }

    // MARK: - Malformed files

    @Test("a name outside the file reads as an empty one")
    func nameOutsideTheFile() throws {
        let symbols = try quartzCoreSymbols { _ in }
        #expect(symbols.map(\.name) == ["_first", ""])
        #expect(symbols.map(\.address) == [0x1000, 0x2000])
        #expect(symbols.name(ofSymbolAt: 1) == nil)
    }

    @Test("a file whose tables do not lie inside it gives no symbols", arguments: MalformedField.allCases)
    func tablesOutsideTheFile(field: MalformedField) throws {
        #expect(try quartzCoreSymbols { field.spoil(&$0) }.isEmpty)
    }

    /// What a download or a copy cut short leaves. The header ends at 0x228
    /// and the entries well before 128 KB; the names come 200 MB later.
    @Test("a .symbols file cut short gives no symbols, and the cache says it has none", arguments: [0, 0x100, 0x400, 0x20000])
    func symbolsFileCutShort(byteCount: Int) throws {
        let originalFile = try FileHandle(forReadingFrom: URL(fileURLWithPath: DyldSharedCachePath.iOS("26.0").path + ".symbols"))
        defer { try? originalFile.close() }
        let contents = try originalFile.read(upToCount: byteCount) ?? Data()
        try LinkedDyldSharedCache.withMainFile(of: .iOS("26.0"), symbolFile: .contents(contents)) { mainFileURL in
            let cache = try FullDyldCache(url: mainFileURL)
            #expect(try #require(cache.machOFile(by: .path(quartzCorePath))).unmappedLocalSymbols.isEmpty)
            #expect(try !DyldCache(url: mainFileURL).hasUnmappedLocalSymbols)
        }
    }

    /// One field of a `.symbols` file holding a value that leads outside it.
    enum MalformedField: CaseIterable {
        case localSymbolsOffset, symbolTableOffset, symbolCount, stringTableOffset, entriesOffset, entryCount, entryStartIndex, entrySymbolCount

        func spoil(_ contents: inout SymbolFileContents) {
            switch self {
            case .localSymbolsOffset: contents.localSymbolsOffset = .max
            case .symbolTableOffset: contents.symbolTableOffset = .max
            case .symbolCount: contents.symbolCount = 1
            case .stringTableOffset: contents.stringTableOffset = .max
            case .entriesOffset: contents.entriesOffset = .max
            case .entryCount: contents.entryCount = .max
            case .entryStartIndex: contents.entryStartIndex = .max
            case .entrySymbolCount: contents.entrySymbolCount = .max
            }
        }
    }

    /// A `.symbols` file listing two symbols of one image: `_first` at
    /// 0x1000, and one at 0x2000 whose name index leads nowhere.
    struct SymbolFileContents {
        let cacheIdentifier: UUID
        let imageOffset: UInt64
        var localSymbolsOffset: UInt64 = 0x300
        var symbolTableOffset: UInt32 = 24
        var symbolCount: UInt32 = 2
        var stringTableOffset: UInt32 = 56
        var entriesOffset: UInt32 = 72
        var entryCount: UInt32 = 1
        var entryStartIndex: UInt32 = 0
        var entrySymbolCount: UInt32 = 2

        var data: Data {
            var bytes = Data(count: 0x300)
            func write(_ value: some Any, at offset: Int) {
                withUnsafeBytes(of: value) { bytes.replaceSubrange(offset ..< offset + $0.count, with: $0) }
            }
            func append(_ value: some Any) {
                withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
            }
            bytes.replaceSubrange(0 ..< 15, with: "dyld_v1  arm64e".utf8)
            write(UInt32(0x228), at: 0x10)
            write(localSymbolsOffset, at: 0x48)
            write(UInt64(0x100), at: 0x50)
            write(cacheIdentifier.uuid, at: 0x58)
            for field in [symbolTableOffset, symbolCount, stringTableOffset, 16, entriesOffset, entryCount] { append(field) }
            for (nameIndex, address) in [(UInt32(1), UInt64(0x1000)), (.max, 0x2000)] {
                append(nameIndex)
                append(UInt8(0x0E))
                append(UInt8(1))
                append(UInt16(0))
                append(address)
            }
            bytes.append(contentsOf: "\0_first\0\0\0\0\0\0\0\0\0".utf8)
            append(imageOffset)
            append(entryStartIndex)
            append(entrySymbolCount)
            return bytes
        }
    }

    /// What QuartzCore reads from a `.symbols` file made for it, after `spoil`
    /// changed the file.
    private func quartzCoreSymbols(spoiledBy spoil: (inout SymbolFileContents) -> Void) throws -> UnmappedLocalSymbols {
        let archivedCache = try DyldCache(url: DyldSharedCachePath.iOS("26.0").url)
        let imageInfo = try #require(archivedCache.imageInfos?.first { $0.path(in: archivedCache) == quartzCorePath })
        var contents = SymbolFileContents(
            cacheIdentifier: archivedCache.header.symbolFileUUID,
            imageOffset: UInt64(imageInfo.address) - archivedCache.header.sharedRegionStart
        )
        spoil(&contents)
        return try quartzCoreSymbols(besideSymbolFile: .contents(contents.data))
    }

    private func quartzCoreSymbols(besideSymbolFile symbolFile: LinkedDyldSharedCache.SymbolFile) throws -> UnmappedLocalSymbols {
        try LinkedDyldSharedCache.withMainFile(of: .iOS("26.0"), symbolFile: symbolFile) { mainFileURL in
            try #require(try FullDyldCache(url: mainFileURL).machOFile(by: .path(quartzCorePath))).unmappedLocalSymbols
        }
    }
}
#endif
