import MachOKit

/// Converts between a file's offsets and its unslid addresses by the
/// segments its load commands list: for a standalone file, or an image out of
/// an `MH_FILESET`, whose segments give offsets in the outer file. An image
/// of a dyld shared cache counts its offsets from the shared region instead
/// and has no use for this.
///
/// The one place that knows how a zero-filled variable is filed. It has an
/// address and no bytes in the file, so its offset is its address, and
/// ``offset(forSymbolValue:)`` and ``address(forOffset:)`` have to agree on
/// that. The two were written separately, and in two modules, and the second
/// took such an offset for a file offset wherever one was that large.
package struct SegmentAddressMap: Sendable {
    /// A segment's load command fields as they stand: MachOKit's `Int`
    /// accessors trap on a value of 2^63 or more, which a malformed or a
    /// high-half kernel binary gives. Every comparison measures from a start
    /// instead of summing to an end, for the same reason.
    private struct Segment: Sendable {
        let isLinkEdit: Bool
        let address: UInt64
        let addressSize: UInt64
        let fileOffset: UInt64
        let fileSize: UInt64

        func address(atFileOffset offset: UInt64) -> UInt64? {
            guard offset >= fileOffset, offset - fileOffset < fileSize else { return nil }
            return address &+ (offset - fileOffset)
        }

        /// Whether `address` lies in the part of the segment the file has no
        /// bytes for.
        func isZeroFilled(at address: UInt64) -> Bool {
            guard address >= self.address else { return false }
            let delta = address - self.address
            return delta >= fileSize && delta < addressSize
        }
    }

    /// Every segment but `__PAGEZERO`, which holds nothing an offset or a
    /// symbol names, and whose four gigabytes from address zero would claim
    /// every small number as zero-filled.
    private let segments: [Segment]

    package init(of machO: MachOFile) {
        if machO.is64Bit {
            segments = Self.segments(machO.segments64)
        } else {
            segments = Self.segments(machO.segments32)
        }
    }

    private static func segments(_ commands: some Sequence<some SegmentCommandProtocol>) -> [Segment] {
        commands.compactMap { command in
            let name = command.segmentName
            guard name != "__PAGEZERO" else { return nil }
            return Segment(
                isLinkEdit: name == "__LINKEDIT",
                address: command.unsignedVirtualMemoryAddress,
                addressSize: command.unsignedVirtualMemorySize,
                fileOffset: command.unsignedFileOffset,
                fileSize: command.unsignedFileSize
            )
        }
    }

    /// The offset a symbol table entry's value is filed under: the file
    /// offset of the byte at that address, or the value itself where the file
    /// has none — a zero-filled variable, or a value in no segment, such as an
    /// absolute symbol's.
    package func offset(forSymbolValue value: Int) -> Int {
        let address = UInt64(bitPattern: Int64(value))
        for segment in segments where address >= segment.address && address - segment.address < segment.addressSize {
            guard address - segment.address < segment.fileSize else { return value }
            return fileOffset(ofAddress: address, in: segment) ?? value
        }
        return value
    }

    /// The file offset of the byte at `address`; `nil` where the file has
    /// none.
    package func fileOffset(forAddress address: UInt64) -> Int? {
        for segment in segments where address >= segment.address && address - segment.address < segment.fileSize {
            return fileOffset(ofAddress: address, in: segment)
        }
        return nil
    }

    private func fileOffset(ofAddress address: UInt64, in segment: Segment) -> Int? {
        let (fileOffset, overflows) = segment.fileOffset.addingReportingOverflow(address - segment.address)
        return overflows ? nil : Int(exactly: fileOffset)
    }

    /// The address `offset` stands for — a file offset, or the address of
    /// something zero-filled, as ``offset(forSymbolValue:)`` files it; `nil`
    /// for an offset that is neither.
    ///
    /// In a library linked at zero one number can be both. `__LINKEDIT`
    /// follows `__DATA` in the file right where `__DATA`'s zero-filled part
    /// begins in memory, and there the zero-filled variable is meant: no
    /// symbol and no pointer leads into `__LINKEDIT`, whose tables are read
    /// by the offsets in the load commands. A segment with contents of its
    /// own at that offset is still taken for the file offset: one a linker
    /// was asked to lay out between the two, or the `__DWARF` of a library's
    /// debug symbol file, whose other segments have no contents at all.
    package func address(forOffset offset: Int) -> UInt64? {
        let unsignedOffset = UInt64(bitPattern: Int64(offset))
        if offset >= 0 {
            for segment in segments where !segment.isLinkEdit {
                if let address = segment.address(atFileOffset: unsignedOffset) {
                    return address
                }
            }
        }
        if segments.contains(where: { $0.isZeroFilled(at: unsignedOffset) }) {
            return unsignedOffset
        }
        guard offset >= 0 else { return nil }
        for segment in segments where segment.isLinkEdit {
            if let address = segment.address(atFileOffset: unsignedOffset) {
                return address
            }
        }
        return nil
    }
}

extension MachOCached where Base == MachOFile {
    /// The file's ``SegmentAddressMap``, made once.
    package var segmentAddressMap: SegmentAddressMap {
        storage.memoized(\.segmentAddressMap) { SegmentAddressMap(of: base) }
    }
}
