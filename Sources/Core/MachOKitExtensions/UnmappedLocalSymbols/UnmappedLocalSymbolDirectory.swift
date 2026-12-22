import Foundation
@_spi(Support) import MachOKit
import OSToolbox

/// Which of a dyld shared cache's unmapped local symbols belong to which of
/// its images.
///
/// Holds numbers only, a few dozen kilobytes for the four thousand images of
/// an iOS cache, so one is kept for every cache asked about while the process
/// runs.
struct UnmappedLocalSymbolDirectory: Sendable {
    private struct Entry {
        let imageOffset: UInt64
        let startIndex: Int
        let count: Int
    }

    /// Where the file's symbol table starts, in bytes from its start.
    let symbolsOffset: Int

    /// Where the file's names start, in bytes from its start.
    let stringsOffset: Int

    let stringsSize: Int

    /// Whether an image goes by its Mach header's offset in the cache file,
    /// as it does before iOS 15, instead of by its distance from the start of
    /// the shared region.
    private let identifiesImagesByFileOffset: Bool

    /// Ascending by `imageOffset`.
    private let entries: [Entry]

    /// Reads the directory of `cacheFile`, the file holding the local symbols
    /// of the cache whose main header is `mainHeader`; `nil` when it holds
    /// none that can be read.
    init?(cacheFile: DyldCache, mainHeader: DyldCacheHeader) {
        typealias Information = DyldCacheLocalSymbolsInfo.Layout
        let fileBytes = cacheFile.fileBytes
        guard cacheFile.header.layout.localSymbolsSize > 0,
              let start = Int(exactly: cacheFile.header.layout.localSymbolsOffset), start > 0,
              let informationBytes = fileBytes.slice(atOffset: start, size: MemoryLayout<Information>.size)
        else { return nil }
        let information = informationBytes.loadUnaligned(as: Information.self)

        // dyld's own rule: a header long enough to name a symbols file goes
        // with the entries that count from the shared region.
        let identifiesImagesByFileOffset = !mainHeader.hasProperty(\.symbolFileUUID)
        let entrySize = identifiesImagesByFileOffset
            ? MemoryLayout<DyldCacheLocalSymbolsEntry.Layout>.size
            : MemoryLayout<DyldCacheLocalSymbolsEntry64.Layout>.size
        let symbolCount = Int(information.nlistCount)
        let symbolSize = cacheFile.cpu.is64Bit ? MemoryLayout<nlist_64>.size : MemoryLayout<nlist>.size
        // The names lie at the end of a symbols file and the entries at its
        // start: a file cut short has the one without the other.
        guard let entryBytes = fileBytes.slice(atOffset: start + Int(information.entriesOffset), size: Int(information.entriesCount) * entrySize),
              fileBytes.slice(atOffset: start + Int(information.nlistOffset), size: symbolCount * symbolSize) != nil,
              fileBytes.slice(atOffset: start + Int(information.stringsOffset), size: Int(information.stringsSize)) != nil
        else { return nil }
        var entries: [Entry] = []
        entries.reserveCapacity(Int(information.entriesCount))
        for entryOffset in stride(from: 0, to: entryBytes.count, by: entrySize) {
            let entry: Entry
            if identifiesImagesByFileOffset {
                let layout = entryBytes.loadUnaligned(fromByteOffset: entryOffset, as: DyldCacheLocalSymbolsEntry.Layout.self)
                entry = Entry(imageOffset: UInt64(layout.dylibOffset), startIndex: Int(layout.nlistStartIndex), count: Int(layout.nlistCount))
            } else {
                let layout = entryBytes.loadUnaligned(fromByteOffset: entryOffset, as: DyldCacheLocalSymbolsEntry64.Layout.self)
                entry = Entry(imageOffset: layout.dylibOffset, startIndex: Int(layout.nlistStartIndex), count: Int(layout.nlistCount))
            }
            guard entry.startIndex + entry.count <= symbolCount else { continue }
            entries.append(entry)
        }
        guard !entries.isEmpty else { return nil }
        self.symbolsOffset = start + Int(information.nlistOffset)
        self.stringsOffset = start + Int(information.stringsOffset)
        self.stringsSize = Int(information.stringsSize)
        self.identifiesImagesByFileOffset = identifiesImagesByFileOffset
        self.entries = entries.sorted { $0.imageOffset < $1.imageOffset }
    }

    /// The symbols of `machOFile`, an image of the directory's cache, by index
    /// into the file's symbol table; `nil` when the directory lists none.
    func symbolRange(of machOFile: MachOFile, sharedRegionStart: UInt64) -> Range<Int>? {
        let imageOffset: UInt64
        if identifiesImagesByFileOffset {
            imageOffset = UInt64(machOFile.headerStartOffsetInCache)
        } else {
            guard let textAddress = machOFile.textSegmentAddress, textAddress >= sharedRegionStart else { return nil }
            imageOffset = textAddress - sharedRegionStart
        }
        var lowerBound = 0
        var upperBound = entries.count
        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            if entries[middle].imageOffset < imageOffset { lowerBound = middle + 1 } else { upperBound = middle }
        }
        guard lowerBound < entries.count, entries[lowerBound].imageOffset == imageOffset else { return nil }
        let entry = entries[lowerBound]
        return entry.startIndex ..< entry.startIndex + entry.count
    }
}

extension UnmappedLocalSymbolDirectory {
    /// A copy of a cache with its symbols file and one without share a UUID
    /// and not an answer, so the path is part of the key.
    private struct Key: Hashable {
        let cacheIdentifier: UUID
        let cachePath: String
    }

    private static let directoriesByCache = Mutex<[Key: UnmappedLocalSymbolDirectory?]>([:])

    /// The directory of the cache whose main file is `mainCache`, read once
    /// per process — an absent one too, so that asking for every image of a
    /// cache without a symbols file does not look for it again.
    ///
    /// `cacheFile` gives the file to read it from, or `nil` when there is none
    /// to trust.
    static func directory(ofCache mainCache: DyldCache, cacheFile: (_ mainCache: DyldCache) -> DyldCache?) -> UnmappedLocalSymbolDirectory? {
        let key = Key(cacheIdentifier: mainCache.header.uuid, cachePath: mainCache.url.path)
        if let known = directoriesByCache.withLock({ $0[key] }) { return known }
        // Read outside the lock: two threads may both do it, with one result.
        let directory = cacheFile(mainCache).flatMap { UnmappedLocalSymbolDirectory(cacheFile: $0, mainHeader: mainCache.header) }
        directoriesByCache.withLock { $0[key] = .some(directory) }
        return directory
    }
}
