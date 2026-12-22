import Foundation
@_spi(Support) import MachOKit

extension MachOFile {
    /// The symbols a device's dyld shared cache keeps out of the memory it
    /// maps, for this image: the local symbols its own symbol table lists as
    /// `<redacted>`, under their real names.
    ///
    /// They come from the `.symbols` file beside the cache or, before iOS 15,
    /// from the end of the cache file itself. Empty for a file not read from a
    /// cache, for a cache that keeps its local symbols in each image (macOS,
    /// the simulators), and when the `.symbols` file is missing or belongs to
    /// another cache.
    ///
    /// ```swift
    /// for symbol in machOFile.unmappedLocalSymbols where symbol.name.hasPrefix("_$s") {
    ///     print(symbol.address, symbol.name)
    /// }
    /// ```
    public var unmappedLocalSymbols: UnmappedLocalSymbols {
        guard isLoadedFromDyldCache, let cache else { return UnmappedLocalSymbols() }
        let mainCache = cache.mainCache ?? cache
        func symbolFile() -> DyldCache? {
            Self.unmappedLocalSymbolFile(of: mainCache, fullCache: cache._cachedFullCache)
        }
        guard let directory = UnmappedLocalSymbolDirectory.directory(ofCache: mainCache, cacheFile: symbolFile()),
              let range = directory.symbolRange(of: self, sharedRegionStart: mainCache.header.sharedRegionStart),
              let cacheFile = symbolFile()
        else { return UnmappedLocalSymbols() }
        return UnmappedLocalSymbols(range: range, of: directory, in: cacheFile, is64Bit: is64Bit) ?? UnmappedLocalSymbols()
    }

    /// The file holding the unmapped local symbols of `mainCache`: the
    /// symbols file its header names, when the one beside it is that file, or
    /// `mainCache` itself when it names none.
    ///
    /// MachOKit opens a symbols file once per full cache, or once per main
    /// cache when no full cache was opened.
    private static func unmappedLocalSymbolFile(of mainCache: DyldCache, fullCache: FullDyldCache?) -> DyldCache? {
        let header = mainCache.header
        guard header.hasProperty(\.symbolFileUUID), header.symbolFileUUID != .zero else { return mainCache }
        let symbolFile = if let fullCache { try? fullCache.symbolCache } else { try? mainCache.symbolCache }
        guard let symbolFile, symbolFile.header.uuid == header.symbolFileUUID else { return nil }
        return symbolFile
    }

    /// The unslid address of `__TEXT`, read from the load command as it
    /// stands: MachOKit's `Int` accessors trap on a malformed one.
    var textSegmentAddress: UInt64? {
        is64Bit
            ? segments64.first { $0.segmentName == "__TEXT" }.map { UInt64($0.layout.vmaddr) }
            : segments32.first { $0.segmentName == "__TEXT" }.map { UInt64($0.layout.vmaddr) }
    }
}

extension UUID {
    fileprivate static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}
