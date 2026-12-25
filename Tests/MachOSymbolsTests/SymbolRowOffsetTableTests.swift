import Foundation
import Testing
import MachOKit
import MachOKitExtensions
@_spi(Internals) @testable import MachOSymbols
import MachOFixtureSupport

/// Files every name under one table, indexed by offset.
private struct AllNamesByOffsetRouting: SymbolTableRouting {
    enum Table: Hashable, Sendable {
        case all
    }

    var mayReferenceStringTablesOfLoadedImages: Bool { true }

    func table(forSymbolNamed name: UnsafePointer<CChar>, language: SymbolLanguage) -> Table? {
        .all
    }

    func offsetIndexing(in table: Table) -> SymbolOffsetIndexing {
        .byOffset
    }
}

/// The offset → rows index a sweep built before the flattened table, rebuilt
/// from the same symbol stream by the same rules: a row is listed under its
/// raw offset and, when it differs, its canonical one; an existing row is
/// listed once per offset; a debug-map entry reserves a row but lists none;
/// an export-trie name with no row yet mints one under its trie offset.
/// The reference the flattened table must reproduce, offset by offset and
/// row by row.
private struct ReferenceRowsByOffset {
    private var builder = SymbolTableBuilder(mappedStringTableBase: nil)

    private(set) var rowsByOffset: [Int: [UInt32]] = [:]

    mutating func collectSymbol(named name: String, rawOffset: Int, canonicalOffset: Int, isDebuggingEntry: Bool) {
        if isDebuggingEntry {
            builder.reserveRow(forName: name, canonicalOffset: canonicalOffset)
            return
        }
        guard let (row, isNewRow) = builder.canonicalRow(forName: name, canonicalOffset: canonicalOffset, isExternal: false) else { return }
        register(row, rawOffset: rawOffset, canonicalOffset: canonicalOffset, isNewRow: isNewRow)
    }

    mutating func collectExportedSymbol(named name: String, rawOffset: Int?, canonicalOffset: Int?) {
        guard builder.existingRow(forName: name) == nil, let rawOffset, let canonicalOffset else { return }
        guard let (row, isNewRow) = builder.canonicalRow(forName: name, canonicalOffset: canonicalOffset, isExternal: false) else { return }
        register(row, rawOffset: rawOffset, canonicalOffset: canonicalOffset, isNewRow: isNewRow)
    }

    private mutating func register(_ row: UInt32, rawOffset: Int, canonicalOffset: Int, isNewRow: Bool) {
        append(row, atOffset: rawOffset, mayAlreadyBeListed: !isNewRow)
        if canonicalOffset != rawOffset {
            append(row, atOffset: canonicalOffset, mayAlreadyBeListed: !isNewRow)
        }
    }

    private mutating func append(_ row: UInt32, atOffset offset: Int, mayAlreadyBeListed: Bool) {
        if mayAlreadyBeListed, rowsByOffset[offset]?.contains(row) == true {
            return
        }
        rowsByOffset[offset, default: []].append(row)
    }

    /// The reference for everything `machO` files, read in the order a sweep
    /// reads it: the symbol table, then the export trie.
    static func sweeping(_ machO: some MachORepresentableWithCache) -> [Int: [UInt32]] {
        var reference = ReferenceRowsByOffset()
        let symbolValueOffsetConverter = SymbolValueOffsetConverter(for: machO)
        let isFile = machO.asMachOFile != nil
        for symbol in machO.symbols where !symbol.nlist.isExternal && !symbol.nlist.isIndirect {
            let canonicalOffset = isFile ? symbolValueOffsetConverter.offset(forSymbolValue: symbol.offset) : symbol.offset
            reference.collectSymbol(named: symbol.name, rawOffset: symbol.offset, canonicalOffset: canonicalOffset, isDebuggingEntry: symbol.nlist.isDebuggingEntry)
        }
        for exportedSymbol in machO.exportedSymbols {
            // A trie offset counts from the header: at the start offset of an
            // image of a cache, at `__TEXT`'s address in any other file.
            let canonicalOffset = exportedSymbol.offset.map { exportOffset in
                if let file = machO.asMachOFile, file.cache == nil {
                    return symbolValueOffsetConverter.offset(forSymbolValue: Int(file.preferredLoadAddress ?? 0) + exportOffset)
                }
                return exportOffset + (isFile ? machO.startOffset : 0)
            }
            let isFiledByItsAddress = machO.asMachOFile.map { $0.cache == nil } ?? false
            reference.collectExportedSymbol(named: exportedSymbol.name, rawOffset: isFiledByItsAddress ? canonicalOffset : exportedSymbol.offset, canonicalOffset: canonicalOffset)
        }
        return reference.rowsByOffset
    }
}

@Suite
struct SymbolRowOffsetTableTests {
    /// Whether `table` lists exactly `expectedRowsByOffset`: the same
    /// offsets, ascending, each with the same rows in the same order.
    private static func mismatches(between table: SymbolRowOffsetTable, and expectedRowsByOffset: [Int: [UInt32]]) -> [String] {
        var mismatches: [String] = []
        if table.offsetCount != expectedRowsByOffset.count {
            mismatches.append("\(table.offsetCount) offsets, expected \(expectedRowsByOffset.count)")
        }
        for (offset, expectedRows) in expectedRowsByOffset {
            let rows = Array(table.rows(atOffset: offset))
            if rows != expectedRows, mismatches.count < 10 {
                mismatches.append("offset \(offset): \(rows), expected \(expectedRows)")
            }
        }
        if table.offsets != expectedRowsByOffset.keys.sorted() {
            mismatches.append("offsets are not the expected ones in ascending order")
        }
        for (offset, rows) in table where Array(rows) != expectedRowsByOffset[offset] {
            if mismatches.count < 10 {
                mismatches.append("iterating offset \(offset): \(Array(rows)), expected \(String(describing: expectedRowsByOffset[offset]))")
            }
        }
        return mismatches
    }

    // MARK: - The table on its own

    @Test func emptyTableListsNoOffset() {
        for table in [SymbolRowOffsetTable(), SymbolRowOffsetTable(rowsByOffset: [:]), SymbolRowOffsetTable(rowsByOffset: [16: .empty])] {
            #expect(table.offsetCount == 0)
            #expect(table.isEmpty)
            #expect(table.offsets.isEmpty)
            #expect(table.rows(atOffset: 0).isEmpty)
            #expect(table.rows(atOffset: 16).isEmpty)
            #expect(!table.containsRow(0, atOffset: 0))
            #expect(table.retainedByteCount == 0)
        }
    }

    /// Each offset's rows come back in the bucket's order — never sorted —
    /// and an offset between, below or above the listed ones holds none.
    @Test func rowsKeepTheirInsertionOrderAtEveryOffset() {
        var rowsByOffset: [Int: SymbolRowBucket] = [:]
        let insertions: [(offset: Int, row: UInt32)] = [
            (0x40, 9), (0x10, 4), (0x40, 3), (0x1_0000_0040, 7), (0x40, 7), (0, 1), (Int.max, 2), (-8, 5), (0x10, 0),
        ]
        var expectedRowsByOffset: [Int: [UInt32]] = [:]
        for (offset, row) in insertions {
            rowsByOffset[offset, default: .empty].append(row)
            expectedRowsByOffset[offset, default: []].append(row)
        }
        let table = SymbolRowOffsetTable(rowsByOffset: rowsByOffset)

        #expect(Self.mismatches(between: table, and: expectedRowsByOffset).isEmpty)
        #expect(Array(table.rows(atOffset: 0x40)) == [9, 3, 7])
        #expect(Array(table.rows(atOffset: 0x10)) == [4, 0])
        #expect(Array(table.rows(atOffset: 0x1_0000_0040)) == [7])
        #expect(table.offsets == [-8, 0, 0x10, 0x40, 0x1_0000_0040, Int.max])
        for absentOffset in [Int.min, -16, -7, 1, 0x20, 0x41, 0x1_0000_0000, Int.max - 1] {
            #expect(table.rows(atOffset: absentOffset).isEmpty, "\(absentOffset)")
        }
        #expect(table.containsRow(3, atOffset: 0x40))
        #expect(!table.containsRow(4, atOffset: 0x40))
        #expect(table.retainedByteCount == 6 * MemoryLayout<Int>.stride + 6 * MemoryLayout<UInt32>.stride + 9 * MemoryLayout<UInt32>.stride)
    }

    // MARK: - What a sweep files

    /// Synthetic input for the cases a real image rarely shows: a name
    /// filed again at another offset moves its row there (last wins) and
    /// leaves it listed at the old one, behind the rows that came after it;
    /// a second filing at the same offset adds nothing; a debug-map entry
    /// lists nothing; a file's row is listed under its raw value and its
    /// file offset; an export-trie name with no row is listed under its trie
    /// offset plus the base.
    @Test func sweptRowsMatchTheDictionaryTheyWereFrozenFrom() {
        var accumulator = TableAccumulator(mappedStringTableBase: nil, offsetIndexing: .byOffset)
        var reference = ReferenceRowsByOffset()
        let symbols: [(name: String, rawOffset: Int, canonicalOffset: Int, isDebuggingEntry: Bool)] = [
            ("_first", 0x10, 0x10, false),
            ("_alias", 0x10, 0x10, false),
            ("_first", 0x30, 0x30, false),
            ("_third", 0x10, 0x10, false),
            ("_alias", 0x10, 0x10, false),
            ("_described", 0x0, 0x0, true),
            ("_described", 0x50, 0x50, false),
            ("_fileRow", 0x1_0000_0060, 0x60, false),
        ]
        for symbol in symbols {
            accumulator.collectSymbol(named: symbol.name, rawOffset: symbol.rawOffset, canonicalOffset: symbol.canonicalOffset, isDebuggingEntry: symbol.isDebuggingEntry, isLocal: true)
            reference.collectSymbol(named: symbol.name, rawOffset: symbol.rawOffset, canonicalOffset: symbol.canonicalOffset, isDebuggingEntry: symbol.isDebuggingEntry)
        }
        for exportedSymbol in [("_exportedOnly", 0x70), ("_alias", 0x80)] {
            accumulator.collectExportedSymbol(named: exportedSymbol.0, rawOffset: exportedSymbol.1, canonicalOffset: exportedSymbol.1 + 0x1000)
            reference.collectExportedSymbol(named: exportedSymbol.0, rawOffset: exportedSymbol.1, canonicalOffset: exportedSymbol.1 + 0x1000)
        }
        let swept = accumulator.freeze(hasExportInformation: true)
        let table = swept.rowOffsetTable
        let symbolTable = swept.symbolTable

        #expect(Self.mismatches(between: table, and: reference.rowsByOffset).isEmpty)
        func row(_ name: String) -> UInt32? {
            symbolTable.row(forName: name)
        }
        // `_first` moved to 0x30 and stays listed at 0x10, ahead of the rows
        // filed after it.
        #expect(table.rows(atOffset: 0x10).map { symbolTable.materializedName(atRow: $0) } == ["_first", "_alias", "_third"])
        #expect(table.rows(atOffset: 0x30).map { symbolTable.materializedName(atRow: $0) } == ["_first"])
        #expect(symbolTable.canonicalOffset(atRow: row("_first")!) == 0x30)
        // The debug-map entry's value is no offset.
        #expect(table.rows(atOffset: 0x0).isEmpty)
        #expect(table.rows(atOffset: 0x50).map { symbolTable.materializedName(atRow: $0) } == ["_described"])
        // Both keys of a file's row.
        #expect(table.containsRow(row("_fileRow")!, atOffset: 0x1_0000_0060))
        #expect(table.containsRow(row("_fileRow")!, atOffset: 0x60))
        // The trie's offset and the offset the base gives it.
        #expect(table.containsRow(row("_exportedOnly")!, atOffset: 0x70))
        #expect(table.containsRow(row("_exportedOnly")!, atOffset: 0x1070))
        // A trie entry for a name with a row adds no offset.
        #expect(table.rows(atOffset: 0x80).isEmpty)
        #expect(table.rows(atOffset: 0x1080).isEmpty)
    }

    /// A loaded cache image: rows point into its string table and many
    /// offsets hold several rows (aliases, folded identical code).
    @Test func foundationRowsMatchTheFormerDictionary() throws {
        let foundation = try #require(MachOImage(name: "Foundation"))
        let table = SymbolSweep(sweeping: foundation, routing: AllNamesByOffsetRouting())[.all].rowOffsetTable
        let reference = ReferenceRowsByOffset.sweeping(foundation)
        try #require(reference.values.contains { $0.count > 1 }, "no offset holds two rows; the comparison would not cover multi-row offsets")
        #expect(Self.mismatches(between: table, and: reference).isEmpty)
    }

    /// This test bundle, outside the cache: a debug build carries a debug
    /// map, whose entries reserve rows without listing them.
    @Test func testBundleRowsMatchTheFormerDictionary() throws {
        let image = MachOImage.current()
        let table = SymbolSweep(sweeping: image, routing: AllNamesByOffsetRouting())[.all].rowOffsetTable
        let reference = ReferenceRowsByOffset.sweeping(image)
        try #require(!reference.isEmpty)
        #expect(Self.mismatches(between: table, and: reference).isEmpty)
    }

    /// A file: each row is listed under its symbol value and its file
    /// offset, and an export-trie row under its trie offset and the slice's
    /// start offset added to it.
    @Test func fileRowsMatchTheFormerDictionary() throws {
        let curl = try HostSlice.machOFile(at: URL(fileURLWithPath: "/usr/bin/curl"))
        let table = SymbolSweep(sweeping: curl, routing: AllNamesByOffsetRouting())[.all].rowOffsetTable
        let reference = ReferenceRowsByOffset.sweeping(curl)
        try #require(reference.keys.contains { $0 >= 0x1_0000_0000 }, "no raw symbol value beyond 32 bits; the file's second key goes untested")
        #expect(Self.mismatches(between: table, and: reference).isEmpty)
    }
}
