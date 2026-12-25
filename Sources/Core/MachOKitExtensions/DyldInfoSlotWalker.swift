import MachOKit

/// Walks the slots an `LC_DYLD_INFO(_ONLY)` opcode stream names, within what
/// the file can hold.
///
/// The stream is binary-supplied input: a segment offset, a repeat count and
/// a skip are raw numbers up to 2^64, and so are the segment's own bounds in
/// its load command. The walker hands over a slot only when it lies wholly
/// inside its segment's file contents and inside the file, ends a repeat run
/// at the first slot that does not, and ends the stream once it has visited
/// as many slots as the file has words: a linker names each slot once, while
/// a run may be written to stay where it is, or to go over one segment again
/// and again.
struct DyldInfoSlotWalker {
    static let pointerSize: UInt = 8

    /// The segment the stream points into, by its position among the
    /// segments; `nil` until the stream sets one.
    var segmentIndex: Int?

    /// The current slot, in bytes from the segment's start. Wraps, as dyld's
    /// pointer arithmetic does.
    var segmentOffset: UInt = 0

    /// Each segment's place in the file, no longer than the file has bytes
    /// for.
    private let segmentFileRanges: [(start: UInt64, size: UInt64)]

    private var remainingSlotCount: UInt64

    /// `sliceStart` is where the Mach-O starts in a file of `fileSize` bytes;
    /// the segments' file offsets count from there.
    ///
    /// The segments' fields are read as the load command holds them:
    /// MachOKit's `Int` accessors trap on a value of 2^63 or more.
    init(segments: some Sequence<SegmentCommand64>, fileSize: UInt64, sliceStart: UInt64) {
        let sliceSize = fileSize >= sliceStart ? fileSize - sliceStart : 0
        segmentFileRanges = segments.map { segment in
            let start = UInt64(segment.layout.fileoff)
            return (start, min(UInt64(segment.layout.filesize), start <= sliceSize ? sliceSize - start : 0))
        }
        remainingSlotCount = sliceSize / UInt64(Self.pointerSize)
    }

    /// Whether the stream has visited more slots than the file can hold, so
    /// that nothing after this is worth reading.
    var isExhausted: Bool {
        remainingSlotCount == 0
    }

    /// Hands the current slot's file offset to `body`, when the file holds
    /// such a slot, and moves on by `stride` either way.
    mutating func visitSlot(advancingBy stride: UInt, _ body: (_ slotFileOffset: UInt64) -> Void) {
        if remainingSlotCount > 0, let slotFileOffset = currentSlotFileOffset {
            remainingSlotCount -= 1
            body(slotFileOffset)
        }
        segmentOffset &+= stride
    }

    /// Hands over `count` slots `stride` bytes apart, from the current one
    /// on, up to the first the file does not hold.
    mutating func visitSlots(count: UInt, advancingBy stride: UInt, _ body: (_ slotFileOffset: UInt64) -> Void) {
        for _ in 0 ..< count {
            guard remainingSlotCount > 0, let slotFileOffset = currentSlotFileOffset else { return }
            remainingSlotCount -= 1
            body(slotFileOffset)
            segmentOffset &+= stride
        }
    }

    private var currentSlotFileOffset: UInt64? {
        guard let segmentIndex, segmentFileRanges.indices.contains(segmentIndex) else { return nil }
        let (start, size) = segmentFileRanges[segmentIndex]
        guard size >= UInt64(Self.pointerSize), UInt64(segmentOffset) <= size - UInt64(Self.pointerSize) else { return nil }
        return start + UInt64(segmentOffset)
    }
}
