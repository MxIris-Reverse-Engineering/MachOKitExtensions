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
        guard let directory = cache.unmappedLocalSymbolDirectory,
              let range = directory.symbolRange(of: self, sharedRegionStart: mainCache.header.sharedRegionStart),
              let cacheFile = cache.unmappedLocalSymbolFile
        else { return UnmappedLocalSymbols() }
        return UnmappedLocalSymbols(range: range, of: directory, in: cacheFile, is64Bit: is64Bit) ?? UnmappedLocalSymbols()
    }

    /// The unslid address of `__TEXT`, read from the load command as it
    /// stands: MachOKit's `Int` accessors trap on a malformed one.
    var textSegmentAddress: UInt64? {
        is64Bit
            ? segments64.first { $0.segmentName == "__TEXT" }.map { UInt64($0.layout.vmaddr) }
            : segments32.first { $0.segmentName == "__TEXT" }.map { UInt64($0.layout.vmaddr) }
    }
}

extension DyldCache {
    /// Whether the names of the local symbols this cache keeps out of its
    /// images can be read: what decides if `MachOFile.unmappedLocalSymbols`
    /// has any for them.
    ///
    /// `false` for a cache that keeps its local symbols in each image (macOS,
    /// the simulators), and when the `.symbols` file is missing or belongs to
    /// another cache. Two copies of one cache can differ in it, so whatever is
    /// kept about a cache beyond the process has to tell them apart.
    public var hasUnmappedLocalSymbols: Bool {
        unmappedLocalSymbolDirectory != nil
    }

    /// `nil` when the names cannot be read.
    fileprivate var unmappedLocalSymbolDirectory: UnmappedLocalSymbolDirectory? {
        UnmappedLocalSymbolDirectory.directory(ofCache: mainCache ?? self) { mainCache in
            // Asked before MachOKit opens the file, which stops the process
            // on one too short for the tables its header lists.
            if let symbolFileUUID = mainCache.header.namedSymbolFileUUID,
               !Self.isCompleteSymbolFile(at: URL(fileURLWithPath: mainCache.url.path + ".symbols"), withUUID: symbolFileUUID) {
                return nil
            }
            return unmappedLocalSymbolFile
        }
    }

    /// The file holding this cache's unmapped local symbols: the symbols file
    /// beside it when its main header names one, the main file itself
    /// otherwise. Only for a cache with an ``unmappedLocalSymbolDirectory``,
    /// which says that the file beside it is the one named.
    ///
    /// MachOKit opens a symbols file once per full cache, or once per main
    /// cache when no full cache was opened.
    fileprivate var unmappedLocalSymbolFile: DyldCache? {
        let mainCache = mainCache ?? self
        guard mainCache.header.namedSymbolFileUUID != nil else { return mainCache }
        if let fullCache = _cachedFullCache { return try? fullCache.symbolCache }
        return try? mainCache.symbolCache
    }

    /// Whether the file at `url` is the symbols file with `uuid` as far as its
    /// header, the mapping tables the header lists and the header of its local
    /// symbols go.
    private static func isCompleteSymbolFile(at url: URL, withUUID uuid: UUID) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let headerSize = MemoryLayout<DyldCacheHeader.Layout>.size
        guard let headerBytes = try? file.read(upToCount: headerSize), headerBytes.count == headerSize,
              let fileSize = try? file.seekToEnd()
        else { return false }
        let header = headerBytes.withUnsafeBytes { $0.loadUnaligned(as: DyldCacheHeader.Layout.self) }
        guard headerBytes.starts(with: "dyld_".utf8), UUID(uuid: header.uuid) == uuid else { return false }

        func holds(offset: UInt64, count: UInt64, elementSize: Int) -> Bool {
            guard case (let size, false) = count.multipliedReportingOverflow(by: UInt64(elementSize)),
                  case (let end, false) = offset.addingReportingOverflow(size)
            else { return false }
            return end <= fileSize
        }
        return holds(offset: UInt64(header.mappingOffset), count: UInt64(header.mappingCount), elementSize: MemoryLayout<DyldCacheMappingInfo.Layout>.size)
            && holds(offset: UInt64(header.mappingWithSlideOffset), count: UInt64(header.mappingWithSlideCount), elementSize: MemoryLayout<DyldCacheMappingAndSlideInfo.Layout>.size)
            && holds(offset: header.localSymbolsOffset, count: 1, elementSize: MemoryLayout<DyldCacheLocalSymbolsInfo.Layout>.size)
    }
}

extension FullDyldCache {
    /// Whether the names of the local symbols this cache keeps out of its
    /// images can be read — `DyldCache.hasUnmappedLocalSymbols`.
    ///
    /// The first answer opens the `.symbols` file, which the cache then keeps:
    /// ask before sharing the cache between threads, instead of reading
    /// `symbolCache`, which stops the process on a file cut short.
    public var hasUnmappedLocalSymbols: Bool {
        mainCache.hasUnmappedLocalSymbols
    }
}

extension DyldCacheHeader {
    /// The UUID of the symbols file this main header names; `nil` for a cache
    /// older than those files, or one that has none (macOS, the simulators).
    fileprivate var namedSymbolFileUUID: UUID? {
        guard hasProperty(\.symbolFileUUID) else { return nil }
        let isZero = withUnsafeBytes(of: layout.symbolFileUUID) { $0.allSatisfy { $0 == 0 } }
        return isZero ? nil : symbolFileUUID
    }
}
