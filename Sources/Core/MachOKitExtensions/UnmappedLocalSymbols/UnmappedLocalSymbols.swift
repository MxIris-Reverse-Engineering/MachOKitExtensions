import Foundation
@_spi(Support) import MachOKit

/// The local symbols of one image that its dyld shared cache keeps out of the
/// memory it maps — see `MachOFile.unmappedLocalSymbols`.
///
/// The symbols are read where the cache's file is mapped, and the collection
/// keeps it mapped. Cache files are untrusted input: a symbol whose name lies
/// outside the file has an empty one.
public struct UnmappedLocalSymbols: RandomAccessCollection, @unchecked Sendable {
    /// One local symbol: a function or piece of data its image defines and
    /// does not export.
    public struct Element: Hashable, Sendable {
        /// The name as the symbol table spells it (`_$s…`, `__ZN…`, `_main`).
        public let name: String

        /// The symbol's unslid address.
        public let address: UInt64

        /// The position of the symbol's section among the image's, from 1.
        public let sectionNumber: Int
    }

    /// The file the symbols are in — the `.symbols` file or, before iOS 15,
    /// the cache itself — held so that it stays mapped. `nil` when there are
    /// none.
    let cacheFile: DyldCache?

    /// The image's part of the file's symbol table.
    private let entryBytes: UnsafeRawBufferPointer

    /// The names of every image's symbols, ending with a NUL.
    private let stringBytes: UnsafeRawBufferPointer

    /// Whether the entries are `nlist_64`; `nlist` otherwise.
    private let is64Bit: Bool

    /// No symbols.
    init() {
        self.cacheFile = nil
        self.entryBytes = UnsafeRawBufferPointer(start: nil, count: 0)
        self.stringBytes = UnsafeRawBufferPointer(start: nil, count: 0)
        self.is64Bit = true
    }

    /// The symbols at `range` of `cacheFile`'s symbol table; `nil` when they
    /// do not lie wholly inside the file.
    init?(range: Range<Int>, of directory: UnmappedLocalSymbolDirectory, in cacheFile: DyldCache, is64Bit: Bool) {
        let entrySize = Self.entrySize(is64Bit: is64Bit)
        let fileBytes = cacheFile.fileBytes
        guard case (let startOffset, false) = range.lowerBound.multipliedReportingOverflow(by: entrySize),
              case (let size, false) = range.count.multipliedReportingOverflow(by: entrySize),
              case (let offset, false) = directory.symbolsOffset.addingReportingOverflow(startOffset),
              let entryBytes = fileBytes.slice(atOffset: offset, size: size),
              let stringBytes = fileBytes.slice(atOffset: directory.stringsOffset, size: directory.stringsSize),
              // Names are read up to their NUL, so the last one needs one.
              let lastTerminator = stringBytes.lastIndex(of: 0)
        else { return nil }
        self.cacheFile = cacheFile
        self.entryBytes = entryBytes
        self.stringBytes = UnsafeRawBufferPointer(rebasing: stringBytes[...lastTerminator])
        self.is64Bit = is64Bit
    }

    public var startIndex: Int { 0 }

    public var endIndex: Int { entryBytes.count / Self.entrySize(is64Bit: is64Bit) }

    public subscript(position: Int) -> Element {
        let entry = entry(at: position)
        return Element(
            name: name(ofSymbolAt: position).map { String(cString: $0) } ?? "",
            address: entry.n_value,
            sectionNumber: Int(entry.n_sect)
        )
    }

    /// The symbol table entry at `position`, a 32-bit cache's widened.
    @_spi(Internals)
    public func entry(at position: Int) -> nlist_64 {
        precondition(indices.contains(position), "Index out of range")
        guard !is64Bit else {
            return entryBytes.loadUnaligned(fromByteOffset: position * MemoryLayout<nlist_64>.size, as: nlist_64.self)
        }
        let entry = entryBytes.loadUnaligned(fromByteOffset: position * MemoryLayout<nlist>.size, as: nlist.self)
        return nlist_64(
            n_un: .init(n_strx: entry.n_un.n_strx),
            n_type: entry.n_type,
            n_sect: entry.n_sect,
            n_desc: UInt16(bitPattern: entry.n_desc),
            n_value: UInt64(entry.n_value)
        )
    }

    /// The name of the symbol at `position` where the file holds it, valid
    /// while the collection lives; `nil` when its index lies outside the
    /// names.
    @_spi(Internals)
    public func name(ofSymbolAt position: Int) -> UnsafePointer<CChar>? {
        let nameOffset = Int(entry(at: position).n_un.n_strx)
        guard nameOffset < stringBytes.count else { return nil }
        return stringBytes.baseAddress?.advanced(by: nameOffset).assumingMemoryBound(to: CChar.self)
    }

    private static func entrySize(is64Bit: Bool) -> Int {
        is64Bit ? MemoryLayout<nlist_64>.size : MemoryLayout<nlist>.size
    }
}

/// Whether `name` is what a dyld shared cache's images give a local symbol
/// whose real name the cache builder moved out of them: `<redacted>`.
@_spi(Internals)
public func isRedactedSymbolName(_ name: UnsafePointer<CChar>) -> Bool {
    name[0] == 0x3C && strcmp(name, "<redacted>") == 0
}

extension UnsafeRawBufferPointer {
    /// The `size` bytes at `offset`, or `nil` when they do not lie wholly
    /// inside the buffer.
    func slice(atOffset offset: Int, size: Int) -> UnsafeRawBufferPointer? {
        guard offset >= 0, size >= 0, offset <= count, size <= count - offset else { return nil }
        return UnsafeRawBufferPointer(rebasing: self[offset ..< offset + size])
    }
}
