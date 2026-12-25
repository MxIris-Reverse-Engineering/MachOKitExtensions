import Foundation
import MachOKit
@_spi(Internals) import MachOKitExtensions

/// One pass over an image's symbol table and export trie, filing each name
/// into the table its routing chooses.
///
/// ```swift
/// let sweep = SymbolSweep(sweeping: machO, routing: someRouting)
/// let swept = sweep[.symbols]
/// swept.symbolTable.row(forName: "_main")
/// ```
///
/// What the sweep decides for every symbol, whatever the routing:
///
/// - an import (`N_UNDF` with `N_EXT`) is never filed;
/// - an entry a dyld shared cache's image spells `<redacted>` has no name to
///   file: where it sits goes to the routing's
///   ``SymbolTableRouting/tableForUnnamedSymbols``. An image read from a cache
///   file is swept for `MachOFile.unmappedLocalSymbols` too, which names
///   those the cache keeps the names of;
/// - a debug-map (STABS) entry only reserves its name's row: it never decides
///   an offset, and the row keeps the place the debug map gives it, which is
///   source order;
/// - one offset may hold many rows (aliases, identical code folding), but a
///   row is listed once per offset;
/// - a file's symbol value is a virtual address, converted to the offset the
///   rest of the package uses (``SymbolValueOffsetConverter``), and its row is
///   listed under both;
/// - an image read from a file also gets the names the registered
///   ``SupplementalSymbolProviding`` providers have for it, at the addresses
///   it does not name itself;
/// - every export-trie entry counts as export information, routed or not.
///
/// Rows of an in-process image point into its string table instead of
/// copying names when the image cannot be unloaded — see
/// ``SymbolTableRouting/mayReferenceStringTablesOfLoadedImages``.
///
/// Each name's ``SymbolLanguage``, which the routing gets, comes from the
/// registry the sweep is given, as it stood when the sweep began.
@_spi(Internals)
public struct SymbolSweep<Routing: SymbolTableRouting>: Sendable {
    private let sweptTablesByTable: [Routing.Table: SweptSymbolTable]

    private let emptyTable: SweptSymbolTable

    /// What the sweep filed under `table`; an empty table when the routing
    /// filed nothing there.
    public subscript(table: Routing.Table) -> SweptSymbolTable {
        sweptTablesByTable[table] ?? emptyTable
    }

    public init(
        sweeping machO: some MachORepresentableWithCache,
        routing: Routing,
        languageRegistry: SymbolLanguageRegistry = .shared,
        supplementalSymbolProviders: SupplementalSymbolProviderRegistry = .shared
    ) {
        self.init(sweeping: machO, routing: routing, classifier: languageRegistry.classifier(), supplementalSymbolProviders: supplementalSymbolProviders)
    }

    /// Sweeps classifying every name with `classifier`, one registry's
    /// registrations at one moment.
    init(
        sweeping machO: some MachORepresentableWithCache,
        routing: Routing,
        classifier: SymbolLanguageClassifier,
        supplementalSymbolProviders: SupplementalSymbolProviderRegistry = .shared
    ) {
        let machOImage = machO.asMachOImage
        let mappedSymbols64 = machOImage?.symbols64
        let mappedSymbols32 = machOImage?.symbols32
        let mappedStringTableBase = mappedSymbols64.map { UnsafeRawPointer($0.stringBase) } ?? mappedSymbols32.map { UnsafeRawPointer($0.stringBase) }
        let referencesMappedNames = mappedStringTableBase != nil
            && (routing.mayReferenceStringTablesOfLoadedImages || machOImage?.header.isInDyldCache == true)
        let builderStringTableBase = referencesMappedNames ? mappedStringTableBase : nil

        var accumulators: [Routing.Table: TableAccumulator] = [:]
        func makeAccumulator(for table: Routing.Table) -> TableAccumulator {
            TableAccumulator(mappedStringTableBase: builderStringTableBase, offsetIndexing: routing.offsetIndexing(in: table))
        }
        let unnamedSymbolTable = routing.tableForUnnamedSymbols
        func collectUnnamedSymbol(canonicalOffset: Int) {
            guard let unnamedSymbolTable else { return }
            accumulators[unnamedSymbolTable, default: makeAccumulator(for: unnamedSymbolTable)].collectOffset(canonicalOffset: canonicalOffset, isDebuggingEntry: false)
        }

        // Symbol-table leg for a loaded image: names are read in place
        // through `nameC`, and a `String` is made only for a routed name, as
        // the builder's de-duplication key. A loaded image's symbol values are
        // already offsets from its header, so canonical == raw here.
        // Neither leg indexes an import or an indirect entry (`N_INDR`, a
        // symbol of another image re-exported by name), whose value is no
        // offset in this image.
        func collectMappedSymbolRows(_ mappedSymbols: some Sequence<MachOImage.Symbol>, stringBase: UnsafeRawPointer) {
            for symbol in mappedSymbols where !symbol.nlist.isExternal && !symbol.nlist.isIndirect {
                let nameC = symbol.nameC
                guard !isRedactedSymbolName(nameC) else {
                    collectUnnamedSymbol(canonicalOffset: symbol.offset)
                    continue
                }
                guard let table = routing.table(forSymbolNamed: nameC, language: classifier.language(ofSymbolNameBytes: nameC)) else { continue }
                let offset = symbol.offset
                guard routing.offsetIndexing(in: table).keepsRows else {
                    accumulators[table, default: makeAccumulator(for: table)].collectOffset(canonicalOffset: offset, isDebuggingEntry: symbol.nlist.isDebuggingEntry)
                    continue
                }
                let name = String(cString: nameC)
                if referencesMappedNames {
                    let mappedNameByteOffset = UnsafeRawPointer(nameC) - stringBase
                    let nameByteLength = strlen(nameC)
                    accumulators[table, default: makeAccumulator(for: table)].collectSymbol(
                        named: name,
                        mappedNameByteOffset: mappedNameByteOffset,
                        nameByteLength: nameByteLength,
                        rawOffset: offset,
                        canonicalOffset: offset,
                        isDebuggingEntry: symbol.nlist.isDebuggingEntry,
                        isLocal: symbol.nlist.isLocal
                    )
                } else {
                    accumulators[table, default: makeAccumulator(for: table)].collectSymbol(
                        named: name,
                        rawOffset: offset,
                        canonicalOffset: offset,
                        isDebuggingEntry: symbol.nlist.isDebuggingEntry,
                        isLocal: symbol.nlist.isLocal
                    )
                }
            }
        }

        if let mappedSymbols64, let mappedStringTableBase {
            collectMappedSymbolRows(mappedSymbols64, stringBase: mappedStringTableBase)
        } else if let mappedSymbols32, let mappedStringTableBase {
            collectMappedSymbolRows(mappedSymbols32, stringBase: mappedStringTableBase)
        } else {
            // Symbol-table leg for every other reader: names are decoded per
            // entry and copied into the table's private buffer, and a symbol
            // value is converted to the offset the index files it under.
            let symbolValueOffsetConverter = SymbolValueOffsetConverter(for: machO)
            func collectCopiedSymbol(named nameC: UnsafePointer<CChar>, name: @autoclosure () -> String, rawOffset: Int, isDebuggingEntry: Bool, isLocal: Bool) {
                guard let table = routing.table(forSymbolNamed: nameC, language: classifier.language(ofSymbolNameBytes: nameC)) else { return }
                let canonicalOffset = symbolValueOffsetConverter.offset(forSymbolValue: rawOffset)
                guard routing.offsetIndexing(in: table).keepsRows else {
                    accumulators[table, default: makeAccumulator(for: table)].collectOffset(canonicalOffset: canonicalOffset, isDebuggingEntry: isDebuggingEntry)
                    return
                }
                accumulators[table, default: makeAccumulator(for: table)].collectSymbol(
                    named: name(),
                    rawOffset: rawOffset,
                    canonicalOffset: canonicalOffset,
                    isDebuggingEntry: isDebuggingEntry,
                    isLocal: isLocal
                )
            }
            // The names others have for the image go in first. A name keeps
            // the offset it was last filed under, so where the image spells
            // the same name at another address (two files' `static` functions),
            // the image's own stands.
            if let machOFile = machO.asMachOFile {
                let supplementalSymbols = supplementalSymbolProviders.supplementalSymbols(for: machOFile)
                if !supplementalSymbols.isEmpty {
                    var ownAddresses: Set<Int> = []
                    for symbol in machO.symbols where !symbol.nlist.isExternal && !symbol.nlist.isIndirect && !symbol.nlist.isDebuggingEntry {
                        ownAddresses.insert(symbol.offset)
                    }
                    for supplementalSymbol in supplementalSymbols {
                        let address = Int(bitPattern: UInt(supplementalSymbol.address))
                        guard !ownAddresses.contains(address) else { continue }
                        supplementalSymbol.name.withCString { nameC in
                            collectCopiedSymbol(named: nameC, name: supplementalSymbol.name, rawOffset: address, isDebuggingEntry: false, isLocal: true)
                        }
                    }
                }
            }
            for symbol in machO.symbols where !symbol.nlist.isExternal && !symbol.nlist.isIndirect {
                let name = symbol.name
                name.withCString { nameC in
                    guard !isRedactedSymbolName(nameC) else {
                        collectUnnamedSymbol(canonicalOffset: symbolValueOffsetConverter.offset(forSymbolValue: symbol.offset))
                        return
                    }
                    collectCopiedSymbol(named: nameC, name: name, rawOffset: symbol.offset, isDebuggingEntry: symbol.nlist.isDebuggingEntry, isLocal: symbol.nlist.isLocal)
                }
            }
            if let unmappedLocalSymbols = machO.asMachOFile?.unmappedLocalSymbols {
                for position in unmappedLocalSymbols.indices {
                    guard let nameC = unmappedLocalSymbols.name(ofSymbolAt: position) else { continue }
                    let address = unmappedLocalSymbols.entry(at: position).n_value
                    collectCopiedSymbol(named: nameC, name: String(cString: nameC), rawOffset: Int(bitPattern: UInt(address)), isDebuggingEntry: false, isLocal: true)
                }
            }
        }

        // Export-trie leg. Nothing else remembers trie membership — the
        // symbol-table legs see an exported symbol only if the table lists
        // it, and the rows minted here are conditional — so the facts are
        // recorded as the trie is walked. A trie offset counts from the
        // image's header, as a loaded image's index offsets do. An image of a
        // dyld cache counts its index offsets from the shared region, where
        // its header lies at its start offset. In any other file the trie's
        // offset is an address less the header's, which the segments place in
        // the file as they do a symbol's.
        var hasExportInformation = false
        let exportConverter: (SymbolValueOffsetConverter, UInt64)?
        let exportedSymbolOffsetBase: Int
        if let file = machO.asMachOFile, file.cache == nil {
            exportConverter = file.preferredLoadAddress.map { (SymbolValueOffsetConverter(for: file), $0) }
            exportedSymbolOffsetBase = 0
        } else {
            exportConverter = nil
            exportedSymbolOffsetBase = machO.asMachOFile == nil ? 0 : machO.startOffset
        }
        for exportedSymbol in machO.exportedSymbols {
            hasExportInformation = true
            let name = exportedSymbol.name
            guard let table = name.withCString({ routing.table(forSymbolNamed: $0, language: classifier.language(ofSymbolNameBytes: $0)) }) else { continue }
            let canonicalOffset = exportedSymbol.offset.map { exportOffset in
                guard let (converter, headerAddress) = exportConverter else { return exportOffset &+ exportedSymbolOffsetBase }
                return converter.offset(forSymbolValue: Int(truncatingIfNeeded: headerAddress) &+ exportOffset)
            }
            accumulators[table, default: makeAccumulator(for: table)].collectExportedSymbol(
                named: name,
                // A fileset image's own number counts from a header inside
                // the file, which no lookup asks by.
                rawOffset: machO.asMachOFile?.isLoadedFromFileset == true ? canonicalOffset : exportedSymbol.offset,
                canonicalOffset: canonicalOffset
            )
        }

        self.sweptTablesByTable = accumulators.mapValues { $0.freeze(hasExportInformation: hasExportInformation) }
        self.emptyTable = TableAccumulator(mappedStringTableBase: nil, offsetIndexing: .nameOnly).freeze(hasExportInformation: hasExportInformation)
    }
}

/// What a sweep filed under one table.
@_spi(Internals)
public struct SweptSymbolTable: Sendable {
    public let symbolTable: SymbolTable

    /// Rows by offset — the raw symbol value and, when it differs, the
    /// canonical offset — each offset's rows in the order the sweep filed
    /// them. Empty for a table the routing does not index by offset.
    public let rowOffsetTable: SymbolRowOffsetTable

    /// Every canonical offset a row is filed under, ascending — for a table
    /// that keeps no rows, every canonical offset a name was filed under.
    /// Empty unless the routing asked for
    /// ``SymbolOffsetIndexing/byOffsetWithSortedOffsets`` or
    /// ``SymbolOffsetIndexing/sortedOffsetsOnly``.
    /// Unlike the offsets of ``rowOffsetTable``, never a file's raw symbol value,
    /// which is a virtual address and would sort among the offsets as if it
    /// were one.
    public let sortedCanonicalOffsets: [Int]

    public let exportFacts: SymbolExportFacts

    /// Whether a local (`N_EXT` clear), non-debug symbol was filed here,
    /// counting one whose name the packed layout refused. `false` for an
    /// image stripped of its local symbols, which keeps only its exports.
    public let hasLocalSymbols: Bool
}

/// The export-trie facts of one swept table.
@_spi(Internals)
public struct SymbolExportFacts: Sendable {
    /// Whether the image's export trie had any entry, whatever the routing
    /// kept. Without one, "not exported" is no distinction worth drawing, so
    /// ``isExported(name:in:)`` answers `nil`.
    public let hasExportInformation: Bool

    /// One bit per row of the table: set when the row's name has an
    /// export-trie entry. Padded to `(rowCount + 63) / 64` words.
    private let exportedRowBitmap: [UInt64]

    /// Exported names with no row: offset-less trie entries (re-exports) and
    /// names whose row the packed layout refused. Expected empty or tiny.
    private let exportedNamesWithoutRows: Set<String>

    init(hasExportInformation: Bool, exportedRowBitmap: [UInt64], exportedNamesWithoutRows: Set<String>) {
        self.hasExportInformation = hasExportInformation
        self.exportedRowBitmap = exportedRowBitmap
        self.exportedNamesWithoutRows = exportedNamesWithoutRows
    }

    /// Whether `row` of the table these facts belong to has an export-trie
    /// entry. `false` when the image carries no export information.
    public func isExported(row: UInt32) -> Bool {
        let rowIndex = Int(row)
        guard rowIndex >> 6 < exportedRowBitmap.count else { return false }
        return exportedRowBitmap[rowIndex >> 6] & (1 << UInt64(rowIndex & 63)) != 0
    }

    /// `nil` when the image carries no export information; otherwise whether
    /// `name` has an export-trie entry. `symbolTable` is the table these
    /// facts belong to.
    public func isExported(name: String, in symbolTable: SymbolTable) -> Bool? {
        guard hasExportInformation else { return nil }
        if let row = symbolTable.row(forName: name) {
            return isExported(row: row)
        }
        return exportedNamesWithoutRows.contains(name)
    }
}

/// One table's state while a sweep runs.
struct TableAccumulator {
    private var builder: SymbolTableBuilder

    private let offsetIndexing: SymbolOffsetIndexing

    /// Rows by offset while the sweep runs, which inserts at random; frozen
    /// into a ``SymbolRowOffsetTable``.
    private var rowsByOffset: [Int: SymbolRowBucket] = [:]

    /// Every canonical offset a row was filed under, in filing order and with
    /// repeats; sorted and de-duplicated at freeze. Kept only when the
    /// routing asks for it.
    private var canonicalOffsets: [Int] = []

    private var hasLocalSymbols = false

    private var exportedRowBitmap: [UInt64] = []

    private var exportedNamesWithoutRows: Set<String> = []

    init(mappedStringTableBase: UnsafeRawPointer?, offsetIndexing: SymbolOffsetIndexing) {
        self.builder = SymbolTableBuilder(mappedStringTableBase: mappedStringTableBase)
        self.offsetIndexing = offsetIndexing
    }

    /// Files a symbol-table entry whose name points into the image's mapped
    /// string table.
    mutating func collectSymbol(
        named name: String,
        mappedNameByteOffset: Int,
        nameByteLength: Int,
        rawOffset: Int,
        canonicalOffset: Int,
        isDebuggingEntry: Bool,
        isLocal: Bool
    ) {
        if isDebuggingEntry {
            builder.reserveRow(forName: name, mappedNameByteOffset: mappedNameByteOffset, nameByteLength: nameByteLength, canonicalOffset: canonicalOffset)
            return
        }
        if isLocal {
            hasLocalSymbols = true
        }
        // A `nil` row means the name's binary-supplied geometry exceeds the
        // packed budgets (a malformed or hostile string table): the symbol is
        // skipped instead of trapping.
        guard let (row, isNewRow) = builder.canonicalRow(
            forName: name,
            mappedNameByteOffset: mappedNameByteOffset,
            nameByteLength: nameByteLength,
            canonicalOffset: canonicalOffset,
            isExternal: false
        ) else { return }
        registerRow(row, rawOffset: rawOffset, canonicalOffset: canonicalOffset, isNewRow: isNewRow)
    }

    /// Files a symbol-table entry whose name goes into the table's private
    /// buffer.
    mutating func collectSymbol(
        named name: String,
        rawOffset: Int,
        canonicalOffset: Int,
        isDebuggingEntry: Bool,
        isLocal: Bool
    ) {
        if isDebuggingEntry {
            builder.reserveRow(forName: name, canonicalOffset: canonicalOffset)
            return
        }
        if isLocal {
            hasLocalSymbols = true
        }
        guard let (row, isNewRow) = builder.canonicalRow(forName: name, canonicalOffset: canonicalOffset, isExternal: false) else { return }
        registerRow(row, rawOffset: rawOffset, canonicalOffset: canonicalOffset, isNewRow: isNewRow)
    }

    /// Files the offset alone, for a table that keeps no rows. A debug-map
    /// entry never decides an offset.
    mutating func collectOffset(canonicalOffset: Int, isDebuggingEntry: Bool) {
        guard !isDebuggingEntry else { return }
        canonicalOffsets.append(canonicalOffset)
    }

    /// Records an export-trie entry: its row's bit when the name has a row
    /// already, a new row when the entry carries an offset, and the name
    /// alone otherwise. A table that keeps no rows takes nothing from the
    /// trie: an exported symbol is in the symbol table too, which gave its
    /// offset already.
    mutating func collectExportedSymbol(named name: String, rawOffset: Int?, canonicalOffset: Int?) {
        guard offsetIndexing.keepsRows else { return }
        if let existingRow = builder.existingRow(forName: name) {
            recordExportedRow(existingRow)
        } else if let rawOffset, let canonicalOffset {
            // The name has no row yet, so this always mints one. A trie name
            // is a decoded string with no home in the mapped string table, so
            // it takes the private buffer on every reader.
            guard let (row, isNewRow) = builder.canonicalRow(forName: name, canonicalOffset: canonicalOffset, isExternal: false) else {
                // Refused by the packed-reference budget: the export fact
                // still stands, it just has no row.
                exportedNamesWithoutRows.insert(name)
                return
            }
            registerRow(row, rawOffset: rawOffset, canonicalOffset: canonicalOffset, isNewRow: isNewRow)
            recordExportedRow(row)
        } else {
            // An offset-less entry (a re-export): exported, no row.
            exportedNamesWithoutRows.insert(name)
        }
    }

    /// Lists `row` under its raw offset and, when it differs, its canonical
    /// one.
    ///
    /// A row repeats under an offset for two reasons, each headed off without
    /// scanning the bucket: raw and canonical offsets coincide whenever there
    /// is nothing to adjust, which comparing them settles; and two entries of
    /// the same name at the same address (aliases, weak definitions) fold
    /// onto one row, which only an existing row can do — a freshly minted row
    /// index is greater than every row issued so far, so no bucket holds it.
    /// Scanning instead would go quadratic on a degenerate address where
    /// thousands of names pile onto one offset.
    private mutating func registerRow(_ row: UInt32, rawOffset: Int, canonicalOffset: Int, isNewRow: Bool) {
        guard offsetIndexing.indexesByOffset else { return }
        if offsetIndexing.keepsSortedOffsets {
            canonicalOffsets.append(canonicalOffset)
        }
        appendRow(row, atOffset: rawOffset, mayAlreadyBeListed: !isNewRow)
        if canonicalOffset != rawOffset {
            appendRow(row, atOffset: canonicalOffset, mayAlreadyBeListed: !isNewRow)
        }
    }

    private mutating func appendRow(_ row: UInt32, atOffset offset: Int, mayAlreadyBeListed: Bool) {
        if mayAlreadyBeListed, rowsByOffset[offset]?.contains(row) == true {
            return
        }
        rowsByOffset[offset, default: .empty].append(row)
    }

    /// Row indices only grow, so the bitmap grows monotonically; it is padded
    /// to full width at freeze.
    private mutating func recordExportedRow(_ row: UInt32) {
        let wordIndex = Int(row) >> 6
        while exportedRowBitmap.count <= wordIndex {
            exportedRowBitmap.append(0)
        }
        exportedRowBitmap[wordIndex] |= 1 << UInt64(Int(row) & 63)
    }

    func freeze(hasExportInformation: Bool) -> SweptSymbolTable {
        let symbolTable = builder.freeze()
        var exportedRowBitmap = exportedRowBitmap
        let exportedRowBitmapWordCount = (symbolTable.rowCount + 63) / 64
        while exportedRowBitmap.count < exportedRowBitmapWordCount {
            exportedRowBitmap.append(0)
        }
        var sortedCanonicalOffsets = canonicalOffsets
        sortedCanonicalOffsets.sort()
        var uniqueCount = 0
        for offset in sortedCanonicalOffsets where uniqueCount == 0 || sortedCanonicalOffsets[uniqueCount - 1] != offset {
            sortedCanonicalOffsets[uniqueCount] = offset
            uniqueCount += 1
        }
        sortedCanonicalOffsets.removeLast(sortedCanonicalOffsets.count - uniqueCount)
        return SweptSymbolTable(
            symbolTable: symbolTable,
            rowOffsetTable: SymbolRowOffsetTable(rowsByOffset: rowsByOffset),
            sortedCanonicalOffsets: sortedCanonicalOffsets,
            exportFacts: SymbolExportFacts(
                hasExportInformation: hasExportInformation,
                exportedRowBitmap: exportedRowBitmap,
                exportedNamesWithoutRows: exportedNamesWithoutRows
            ),
            hasLocalSymbols: hasLocalSymbols
        )
    }
}
