/// Row-index bucket for row indexes keyed in a dictionary (MachOSwiftSection
/// evolution proposal 0003): almost every key maps to exactly one
/// symbol-table row, so the single-row form stays inline in the dictionary
/// slot and only a bucket that actually collects a second row pays a heap
/// allocation. The former `[UInt32]` buckets paid an array allocation per
/// key — one per hundreds of thousands of keys in a framework-scale image.
///
/// A sweep fills one per offset while it runs and freezes them into a
/// ``SymbolRowOffsetTable``; MachOSwiftSection's member indexes keep theirs.
///
/// Iteration order is insertion order in both forms (`multiple` preserves
/// the array's append order, `single` is trivially ordered), so query
/// output is byte-identical to the `[UInt32]` representation it replaces.
@_spi(Internals)
public enum SymbolRowBucket: Equatable, Sendable {
    case single(UInt32)
    case multiple([UInt32])

    /// Starting value for the `dictionary[key, default: .empty].append(row)`
    /// accumulation idiom. `.multiple([])` allocates nothing (an empty
    /// `Array` shares the global empty storage singleton) and the first
    /// `append` rewrites it to the inline `single` form.
    public static var empty: SymbolRowBucket { .multiple([]) }

    public mutating func append(_ row: UInt32) {
        switch self {
        case .multiple(let rows) where rows.isEmpty:
            self = .single(row)
        case .single(let existingRow):
            self = .multiple([existingRow, row])
        case .multiple(var rows):
            // Drop the payload's array reference before mutating so the
            // append never triggers a copy-on-write of the whole bucket.
            self = .empty
            rows.append(row)
            self = .multiple(rows)
        }
    }
}

@_spi(Internals)
extension SymbolRowBucket: RandomAccessCollection {
    public var startIndex: Int { 0 }

    public var endIndex: Int {
        switch self {
        case .single:
            return 1
        case .multiple(let rows):
            return rows.count
        }
    }

    public subscript(position: Int) -> UInt32 {
        switch self {
        case .single(let row):
            precondition(position == 0, "single-row bucket only has index 0")
            return row
        case .multiple(let rows):
            return rows[position]
        }
    }
}
