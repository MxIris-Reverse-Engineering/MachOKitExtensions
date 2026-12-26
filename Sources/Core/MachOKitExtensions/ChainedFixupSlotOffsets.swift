import MachOKit

/// Where in the file the slots of a file's chained fixups are.
///
/// A `DyldChainedFixupPointer` states its slot as a VM offset, relative to the
/// image's preferred load address. The rest of a file is read by file offset,
/// and so are its slots, `resolveRebase(fileOffset:)` first of all. The two
/// part once a segment ends in zero-fill memory: every segment behind it lies
/// further from the header in memory than in the file, as `__BOOTDATA` of a
/// kernel does.
public struct ChainedFixupSlotOffsets: Sendable {
    private struct Segment: Sendable {
        /// The VM offsets the segment's file bytes are at.
        let virtualMemoryOffsets: Range<UInt64>
        let fileOffset: UInt64
    }

    private let segments: [Segment]

    /// Reads where the segments with chained fixups of `machOFile` are.
    public init(of machOFile: MachOFile) {
        guard let dyldChainedFixups = machOFile.cached.dyldChainedFixups else {
            segments = []
            return
        }
        let segmentCommands = machOFile.segments
        segments = dyldChainedFixups.startsInSegments(of: dyldChainedFixups.startsInImage).compactMap { startsInSegment in
            guard startsInSegment.page_count > 0,
                  segmentCommands.indices.contains(startsInSegment.segmentIndex) else {
                return nil
            }
            let segmentCommand = segmentCommands[startsInSegment.segmentIndex]
            let (end, overflow) = startsInSegment.segment_offset.addingReportingOverflow(segmentCommand.unsignedFileSize)
            guard !overflow else { return nil }
            return Segment(
                virtualMemoryOffsets: startsInSegment.segment_offset ..< end,
                fileOffset: segmentCommand.unsignedFileOffset
            )
        }
    }

    /// The offset of `pointer`'s slot from the Mach-O header, or `nil` when no
    /// segment holds it.
    public func fileOffset(of pointer: DyldChainedFixupPointer) -> Int? {
        guard let virtualMemoryOffset = UInt64(exactly: pointer.offset),
              let segment = segments.first(where: { $0.virtualMemoryOffsets.contains(virtualMemoryOffset) }) else {
            return nil
        }
        return Int(exactly: segment.fileOffset &+ (virtualMemoryOffset - segment.virtualMemoryOffsets.lowerBound))
    }
}
