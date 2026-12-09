import Foundation
import Testing
import MachOKit
import MachOResolving
@_spi(Internals) @testable import MachOSymbols

/// The one-row table a detached or standalone symbol keeps: it answers every
/// query the way the former four-allocation table did, occupies a single
/// allocation, and shares nothing with the table its row came from.
@Suite
struct StandaloneSymbolTableTests {
    /// The address range of the heap block `table`'s storage occupies.
    private static func allocationRange(of table: SymbolTable) -> Range<UInt> {
        let objectAddress = Unmanaged.passUnretained(table.storage).toOpaque()
        let allocationSize = malloc_size(objectAddress)
        let start = UInt(bitPattern: objectAddress)
        return start ..< start + UInt(allocationSize)
    }

    @Test(arguments: [
        Symbol(offset: 0x1234, name: "$s10Foundation4DataV5countSivg", isExternal: false),
        Symbol(offset: 0, name: "_main", isExternal: true),
        Symbol(offset: Int(Int32.max) + 9, name: "", isExternal: false),
    ])
    func standaloneTableReadsBackTheSymbol(symbol: Symbol) {
        let table = SymbolTable(standaloneSymbol: symbol)
        #expect(table.rowCount == 1)
        #expect(table.canonicalOffset(atRow: 0) == symbol.offset)
        #expect(table.isExternal(atRow: 0) == symbol.isExternal)
        #expect(table.materializedName(atRow: 0) == symbol.name)
        #expect(table.symbol(atRow: 0) == symbol)
        #expect(table.withNameBytes(atRow: 0) { Array($0) } == Array(symbol.name.utf8))
        #expect(table.row(forName: symbol.name) == 0)
        #expect(table.row(forName: symbol.name + "x") == nil)
        #expect(table.mappedStringTableBase == nil)
        // The counts the former table reported: one 16-byte row, a one-entry
        // permutation and the copied name.
        #expect(table.privateNameByteCount == symbol.name.utf8.count)
        #expect(table.retainedByteCount == 16 + 4 + symbol.name.utf8.count)
    }

    /// The table's storage is its only allocation: the header holds no array
    /// storage (an empty array uses the shared empty singleton and has
    /// capacity 0), and the name's bytes lie inside the storage's heap block.
    @Test func standaloneTableIsOneAllocation() {
        let name = "$s7SwiftUI4ViewPAAE7paddingyQrAA4EdgeO3SetV_12CoreGraphics7CGFloatVSgtF"
        let table = SymbolTable(standaloneSymbol: Symbol(offset: 0x40, name: name, isExternal: false))
        #expect(table.storage.header.rows.capacity == 0)
        #expect(table.storage.header.rowsSortedByName.capacity == 0)
        #expect(table.storage.header.privateNameBuffer.capacity == 0)
        #expect(table.storage.header.mappedStringTableBase == nil)

        let allocationRange = Self.allocationRange(of: table)
        let nameByteRange = table.withNameBytes(atRow: 0) { nameBytes in
            let start = UInt(bitPattern: nameBytes.baseAddress)
            return start ..< start + UInt(nameBytes.count)
        }
        #expect(nameByteRange.count == name.utf8.count)
        #expect(allocationRange.lowerBound < nameByteRange.lowerBound)
        #expect(nameByteRange.upperBound <= allocationRange.upperBound)
    }

    /// A row copied out of a swept table keeps working once that table is
    /// gone: the copy holds no reference to it.
    @Test func standaloneTableDoesNotRetainTheTableItsRowCameFrom() throws {
        weak var weakSweptTableStorage: SymbolTableStorage?
        let standaloneTable: SymbolTable = try {
            var tableBuilder = SymbolTableBuilder(mappedStringTableBase: nil)
            for (offset, name) in [(0x10, "_alpha"), (0x20, "_beta"), (0x30, "_gamma")] {
                _ = tableBuilder.canonicalRow(forName: name, canonicalOffset: offset, isExternal: false)
            }
            let sweptTable = tableBuilder.freeze()
            weakSweptTableStorage = sweptTable.storage
            let row = try #require(sweptTable.row(forName: "_beta"))
            return SymbolTable(standaloneSymbol: sweptTable.symbol(atRow: row))
        }()
        #expect(weakSweptTableStorage == nil)
        #expect(standaloneTable.symbol(atRow: 0) == Symbol(offset: 0x20, name: "_beta", isExternal: false))
    }

    /// A row copied out of a table that reads a loaded image's string table
    /// copies the name: the copy keeps no tie to the image.
    @Test func standaloneTableCopiesANameReadInPlace() throws {
        let foundation = try #require(MachOImage(name: "Foundation"))
        let sweptTable = SymbolSweep(sweeping: foundation, routing: AllNamesRouting())[.all].symbolTable
        try #require(sweptTable.mappedStringTableBase != nil)
        try #require(sweptTable.rowCount > 0)
        let standaloneTable = SymbolTable(standaloneSymbol: sweptTable.symbol(atRow: 0))
        #expect(standaloneTable.mappedStringTableBase == nil)
        #expect(standaloneTable.symbol(atRow: 0) == sweptTable.symbol(atRow: 0))
        let sweptNameAddress = sweptTable.withNameBytes(atRow: 0) { UInt(bitPattern: $0.baseAddress) }
        let standaloneNameAddress = standaloneTable.withNameBytes(atRow: 0) { UInt(bitPattern: $0.baseAddress) }
        #expect(sweptNameAddress != standaloneNameAddress)
        #expect(Self.allocationRange(of: standaloneTable).contains(standaloneNameAddress))
    }
}

/// Files every name under one table, rows only.
private struct AllNamesRouting: SymbolTableRouting {
    enum Table: Hashable, Sendable {
        case all
    }

    var mayReferenceStringTablesOfLoadedImages: Bool { true }

    func table(forSymbolNamed name: UnsafePointer<CChar>, language: SymbolLanguage) -> Table? {
        .all
    }

    func offsetIndexing(in table: Table) -> SymbolOffsetIndexing {
        .nameOnly
    }
}
