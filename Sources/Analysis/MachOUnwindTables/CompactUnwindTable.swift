import Foundation

/// An image's `__TEXT,__unwind_info`: the compact unwind format of
/// `<mach-o/compact_unwind_encoding.h>`, read in place.
///
/// Every offset in it — a function's, a language-specific data area's —
/// counts from the image's Mach header, in a dyld shared cache image too.
/// Two lookups, both binary searches over tables sorted by function offset:
///
/// - the LSDA index array, one entry per function that has a
///   language-specific data area, keyed by the function's exact start;
/// - the encoding of the function at an offset: the first-level index finds
///   the second-level page, the page — regular or compressed — the entry
///   whose range holds the offset. Neighboring functions with one encoding
///   share an entry, so the entry may start before the function asked
///   about.
struct CompactUnwindTable {
    /// One second-level entry: the function offset its range starts at and
    /// the compact encoding of every function in the range.
    struct Entry: Hashable {
        let functionOffset: UInt32
        let encoding: CompactUnwindEncoding
    }

    private struct IndexEntry {
        let functionOffset: UInt32
        let secondLevelPageOffset: UInt32
        let languageSpecificDataAreaIndexOffset: UInt32
    }

    private static let regularPageKind: UInt32 = 2
    private static let compressedPageKind: UInt32 = 3

    private let cursor: ByteCursor
    private let commonEncodingsOffset: Int
    private let commonEncodingsCount: Int
    private let indexOffset: Int
    private let indexCount: Int
    private let languageSpecificDataAreaIndexStart: Int
    private let languageSpecificDataAreaIndexCount: Int

    /// The table in `bytes`, the section's contents starting at
    /// `sectionAddress`. Throws when the header's tables do not fit.
    init(bytes: UnsafeRawBufferPointer, sectionAddress: UInt64) throws(UnwindTableError) {
        let cursor = ByteCursor(bytes: bytes, baseAddress: sectionAddress)
        guard let version = cursor.value(of: UInt32.self, at: 0),
              let commonEncodingsOffset = cursor.value(of: UInt32.self, at: 4),
              let commonEncodingsCount = cursor.value(of: UInt32.self, at: 8),
              let indexOffset = cursor.value(of: UInt32.self, at: 20),
              let indexCount = cursor.value(of: UInt32.self, at: 24)
        else {
            throw .malformedUnwindInfo(reason: "the section is shorter than its header")
        }
        guard version == 1 else {
            throw .malformedUnwindInfo(reason: "version \(version)")
        }
        guard cursor.contains(Int(commonEncodingsCount) * 4, at: Int(commonEncodingsOffset)),
              cursor.contains(Int(indexCount) * 12, at: Int(indexOffset))
        else {
            throw .malformedUnwindInfo(reason: "the common encodings or the first-level index lie past the section")
        }
        self.cursor = cursor
        self.commonEncodingsOffset = Int(commonEncodingsOffset)
        self.commonEncodingsCount = Int(commonEncodingsCount)
        self.indexOffset = Int(indexOffset)
        self.indexCount = Int(indexCount)

        // The LSDA index array runs from the first index entry's offset into
        // it to the last's — the sentinel, which lists no function.
        if indexCount > 0,
           let start = cursor.value(of: UInt32.self, at: Int(indexOffset) + 8),
           let end = cursor.value(of: UInt32.self, at: Int(indexOffset) + (Int(indexCount) - 1) * 12 + 8),
           end >= start {
            guard cursor.contains(Int(end - start), at: Int(start)) else {
                throw .malformedUnwindInfo(reason: "the LSDA index lies past the section")
            }
            self.languageSpecificDataAreaIndexStart = Int(start)
            self.languageSpecificDataAreaIndexCount = Int(end - start) / 8
        } else {
            self.languageSpecificDataAreaIndexStart = 0
            self.languageSpecificDataAreaIndexCount = 0
        }
    }

    /// The offset from the Mach header of the language-specific data area of
    /// the function starting exactly at `functionOffset`; `nil` when the LSDA
    /// index lists no such function.
    func languageSpecificDataAreaOffset(ofFunctionAtOffset functionOffset: UInt32) -> UInt32? {
        var lowerBound = 0
        var upperBound = languageSpecificDataAreaIndexCount
        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            let entryPosition = languageSpecificDataAreaIndexStart + middle * 8
            guard let entryFunctionOffset = cursor.value(of: UInt32.self, at: entryPosition) else { return nil }
            if entryFunctionOffset == functionOffset {
                return cursor.value(of: UInt32.self, at: entryPosition + 4)
            } else if entryFunctionOffset < functionOffset {
                lowerBound = middle + 1
            } else {
                upperBound = middle
            }
        }
        return nil
    }

    /// The second-level entry whose range holds `functionOffset`; `nil` when
    /// the offset lies past the last function or in a range with no
    /// second-level page.
    func entry(containingFunctionOffset functionOffset: UInt32) throws(UnwindTableError) -> Entry? {
        // The last first-level entry is a sentinel at the end of the code.
        guard indexCount >= 2 else { return nil }
        guard let indexEntry = lastIndexEntry(atOrBefore: functionOffset) else { return nil }
        guard indexEntry.secondLevelPageOffset != 0 else { return nil }
        let pagePosition = Int(indexEntry.secondLevelPageOffset)
        guard let kind = cursor.value(of: UInt32.self, at: pagePosition) else {
            throw .malformedUnwindInfo(reason: "a second-level page lies past the section")
        }
        switch kind {
        case Self.regularPageKind:
            return try regularEntry(containing: functionOffset, pageAt: pagePosition)
        case Self.compressedPageKind:
            return try compressedEntry(containing: functionOffset, pageAt: pagePosition, indexFunctionOffset: indexEntry.functionOffset)
        default:
            throw .malformedUnwindInfo(reason: "second-level page kind \(kind)")
        }
    }

    // MARK: - Lookups

    /// The first-level entry whose range holds `functionOffset`: the last
    /// entry before the sentinel starting at or before it.
    private func lastIndexEntry(atOrBefore functionOffset: UInt32) -> IndexEntry? {
        guard let sentinel = indexEntry(at: indexCount - 1), functionOffset < sentinel.functionOffset else { return nil }
        var lowerBound = 0
        var upperBound = indexCount - 1
        var found: IndexEntry?
        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            guard let entry = indexEntry(at: middle) else { return nil }
            if entry.functionOffset <= functionOffset {
                found = entry
                lowerBound = middle + 1
            } else {
                upperBound = middle
            }
        }
        return found
    }

    private func indexEntry(at index: Int) -> IndexEntry? {
        let position = indexOffset + index * 12
        guard let functionOffset = cursor.value(of: UInt32.self, at: position),
              let secondLevelPageOffset = cursor.value(of: UInt32.self, at: position + 4),
              let languageSpecificDataAreaIndexOffset = cursor.value(of: UInt32.self, at: position + 8)
        else { return nil }
        return IndexEntry(
            functionOffset: functionOffset,
            secondLevelPageOffset: secondLevelPageOffset,
            languageSpecificDataAreaIndexOffset: languageSpecificDataAreaIndexOffset
        )
    }

    /// A regular page: a header (kind, entry offset, entry count) and
    /// eight-byte entries of a function offset and an encoding.
    private func regularEntry(containing functionOffset: UInt32, pageAt pagePosition: Int) throws(UnwindTableError) -> Entry? {
        guard let entriesOffset = cursor.value(of: UInt16.self, at: pagePosition + 4),
              let entryCount = cursor.value(of: UInt16.self, at: pagePosition + 6),
              cursor.contains(Int(entryCount) * 8, at: pagePosition + Int(entriesOffset))
        else {
            throw .malformedUnwindInfo(reason: "a regular second-level page lies past the section")
        }
        let entriesPosition = pagePosition + Int(entriesOffset)
        guard let index = lastIndex(count: Int(entryCount), atOrBefore: functionOffset, functionOffsetAt: { index in
            cursor.value(of: UInt32.self, at: entriesPosition + index * 8)
        }) else { return nil }
        guard let entryFunctionOffset = cursor.value(of: UInt32.self, at: entriesPosition + index * 8),
              let encoding = cursor.value(of: UInt32.self, at: entriesPosition + index * 8 + 4)
        else { return nil }
        return Entry(functionOffset: entryFunctionOffset, encoding: CompactUnwindEncoding(rawValue: encoding))
    }

    /// A compressed page: a header (kind, entry offset, entry count, its own
    /// encodings' offset and count) and four-byte entries, each a 24-bit
    /// function offset from the first-level entry's and an 8-bit index into
    /// the common encodings followed by the page's own.
    private func compressedEntry(containing functionOffset: UInt32, pageAt pagePosition: Int, indexFunctionOffset: UInt32) throws(UnwindTableError) -> Entry? {
        guard let entriesOffset = cursor.value(of: UInt16.self, at: pagePosition + 4),
              let entryCount = cursor.value(of: UInt16.self, at: pagePosition + 6),
              let encodingsOffset = cursor.value(of: UInt16.self, at: pagePosition + 8),
              let encodingsCount = cursor.value(of: UInt16.self, at: pagePosition + 10),
              cursor.contains(Int(entryCount) * 4, at: pagePosition + Int(entriesOffset)),
              cursor.contains(Int(encodingsCount) * 4, at: pagePosition + Int(encodingsOffset))
        else {
            throw .malformedUnwindInfo(reason: "a compressed second-level page lies past the section")
        }
        let entriesPosition = pagePosition + Int(entriesOffset)
        func entryFunctionOffset(at index: Int) -> UInt32? {
            cursor.value(of: UInt32.self, at: entriesPosition + index * 4).map { indexFunctionOffset &+ ($0 & 0x00FF_FFFF) }
        }
        guard let index = lastIndex(count: Int(entryCount), atOrBefore: functionOffset, functionOffsetAt: entryFunctionOffset),
              let rawEntry = cursor.value(of: UInt32.self, at: entriesPosition + index * 4),
              let startOffset = entryFunctionOffset(at: index)
        else { return nil }
        let encodingIndex = Int(rawEntry >> 24)
        let encodingPosition: Int
        if encodingIndex < commonEncodingsCount {
            encodingPosition = commonEncodingsOffset + encodingIndex * 4
        } else {
            let pageEncodingIndex = encodingIndex - commonEncodingsCount
            guard pageEncodingIndex < Int(encodingsCount) else {
                throw .malformedUnwindInfo(reason: "encoding index \(encodingIndex) past the page's \(encodingsCount) encodings")
            }
            encodingPosition = pagePosition + Int(encodingsOffset) + pageEncodingIndex * 4
        }
        guard let encoding = cursor.value(of: UInt32.self, at: encodingPosition) else {
            throw .malformedUnwindInfo(reason: "an encoding lies past the section")
        }
        return Entry(functionOffset: startOffset, encoding: CompactUnwindEncoding(rawValue: encoding))
    }

    /// The index of the last of `count` entries, sorted by function offset,
    /// that starts at or before `functionOffset`.
    private func lastIndex(count: Int, atOrBefore functionOffset: UInt32, functionOffsetAt: (Int) -> UInt32?) -> Int? {
        var lowerBound = 0
        var upperBound = count
        var found: Int?
        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            guard let entryFunctionOffset = functionOffsetAt(middle) else { return nil }
            if entryFunctionOffset <= functionOffset {
                found = middle
                lowerBound = middle + 1
            } else {
                upperBound = middle
            }
        }
        return found
    }
}

/// A function's compact unwind encoding, as arm64 spells it.
struct CompactUnwindEncoding: Hashable {
    let rawValue: UInt32

    private static let hasLanguageSpecificDataArea: UInt32 = 0x4000_0000
    private static let modeMask: UInt32 = 0x0F00_0000
    private static let dwarfMode: UInt32 = 0x0300_0000
    private static let dwarfSectionOffsetMask: UInt32 = 0x00FF_FFFF

    /// Whether the LSDA index lists the function (`UNWIND_HAS_LSDA`).
    var hasLanguageSpecificDataArea: Bool {
        rawValue & Self.hasLanguageSpecificDataArea != 0
    }

    /// For a function unwound through DWARF (`UNWIND_ARM64_MODE_DWARF`), the
    /// offset of its frame description entry in `__eh_frame`; `nil` for any
    /// other mode.
    var frameDescriptionEntryOffset: Int? {
        guard rawValue & Self.modeMask == Self.dwarfMode else { return nil }
        return Int(rawValue & Self.dwarfSectionOffsetMask)
    }
}
