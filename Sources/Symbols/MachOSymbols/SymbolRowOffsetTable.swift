/// The rows at each offset, flattened: offsets in ascending order, where each
/// offset's rows end, and the rows one after another in the order the sweep
/// added them — a row a later symbol of the same name moved away included.
///
/// A sweep accumulates rows in a `[Int: SymbolRowBucket]` dictionary, which
/// random insertion needs, and freezes it into this table: three arrays with
/// no per-offset allocation and no hash-table slack, searched by binary
/// search over the offsets. Each offset's rows keep the bucket's insertion
/// order — they are never sorted — so every query reads the same row
/// sequence the dictionary gave.
///
/// Offsets are `Int`: a file's raw symbol value is a virtual address, which
/// may not fit 32 bits. Row indices and end positions are `UInt32`, like the
/// rows of a ``SymbolTable``.
///
/// Iterating the table visits each offset once, ascending, with its rows.
@_spi(Internals)
public struct SymbolRowOffsetTable: Sendable {
    /// Every offset that holds at least one row, ascending, without repeats.
    public let offsets: [Int]

    /// For the offset at each position of ``offsets``, the position in
    /// `rowsInOffsetOrder` just past its last row; its first row sits where
    /// the previous offset's rows end (0 for the first offset).
    private let rowEndPositions: [UInt32]

    /// The rows of every offset, offset after offset.
    private let rowsInOffsetOrder: [UInt32]

    /// A table with no offsets.
    public init() {
        self.offsets = []
        self.rowEndPositions = []
        self.rowsInOffsetOrder = []
    }

    /// Freezes an offset → rows dictionary, each offset's rows in the
    /// bucket's iteration order. An empty bucket lists no offset.
    public init(rowsByOffset: [Int: SymbolRowBucket]) {
        var sortedOffsets: [Int] = []
        sortedOffsets.reserveCapacity(rowsByOffset.count)
        var rowCount = 0
        for (offset, bucket) in rowsByOffset where !bucket.isEmpty {
            sortedOffsets.append(offset)
            rowCount += bucket.count
        }
        sortedOffsets.sort()
        // Compared heterogeneously: `Int(UInt32.max)` overflows where `Int`
        // is 32 bits, and the compiler then folds this initializer into an
        // unconditional trap.
        precondition(rowCount <= UInt32.max, "an offset table holds at most UInt32.max rows")

        var rowEndPositions: [UInt32] = []
        rowEndPositions.reserveCapacity(sortedOffsets.count)
        var rows: [UInt32] = []
        rows.reserveCapacity(rowCount)
        for offset in sortedOffsets {
            // Never nil: `sortedOffsets` holds exactly the dictionary's keys
            // with a non-empty bucket.
            rows.append(contentsOf: rowsByOffset[offset].unsafelyUnwrapped)
            rowEndPositions.append(UInt32(rows.count))
        }
        self.offsets = sortedOffsets
        self.rowEndPositions = rowEndPositions
        self.rowsInOffsetOrder = rows
    }

    /// The number of offsets that hold a row.
    public var offsetCount: Int {
        offsets.count
    }

    /// The rows filed under `offset`, in the order they were added; empty
    /// when no row is.
    public func rows(atOffset offset: Int) -> ArraySlice<UInt32> {
        guard let position = position(ofOffset: offset) else { return [] }
        return rows(atPosition: position)
    }

    /// Whether `row` is filed under `offset`.
    public func containsRow(_ row: UInt32, atOffset offset: Int) -> Bool {
        rows(atOffset: offset).contains(row)
    }

    /// The bytes the table keeps alive: its offsets, the end of each
    /// offset's rows, and the rows.
    public var retainedByteCount: Int {
        offsets.count * MemoryLayout<Int>.stride
            + rowEndPositions.count * MemoryLayout<UInt32>.stride
            + rowsInOffsetOrder.count * MemoryLayout<UInt32>.stride
    }

    /// The position of `offset` in ``offsets``, by binary search.
    private func position(ofOffset offset: Int) -> Int? {
        var lowerBound = 0
        var upperBound = offsets.count
        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            if offsets[middle] < offset {
                lowerBound = middle + 1
            } else {
                upperBound = middle
            }
        }
        guard lowerBound < offsets.count, offsets[lowerBound] == offset else { return nil }
        return lowerBound
    }

    private func rows(atPosition position: Int) -> ArraySlice<UInt32> {
        let startPosition = position == 0 ? 0 : Int(rowEndPositions[position - 1])
        return rowsInOffsetOrder[startPosition ..< Int(rowEndPositions[position])]
    }
}

@_spi(Internals)
extension SymbolRowOffsetTable: RandomAccessCollection {
    public typealias Element = (offset: Int, rows: ArraySlice<UInt32>)

    public var startIndex: Int { 0 }

    public var endIndex: Int { offsets.count }

    public subscript(position: Int) -> Element {
        (offsets[position], rows(atPosition: position))
    }
}
