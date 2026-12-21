import MachOKit

/// Compact virtual-to-file mapping for a single file-backed Mach-O segment.
///
/// Segments with zero `fileSize` (such as `__PAGEZERO` and pure zerofill
/// segments) are omitted because no file offset belongs to them and no
/// cross-segment relative pointer can resolve to file bytes inside them.
internal struct SegmentFileMapping: Sendable {
    let virtualAddressStart: UInt64
    let virtualMemorySize: UInt64
    let fileOffsetStart: Int
    let fileOffsetEnd: Int

    var fileSize: UInt64 {
        UInt64(fileOffsetEnd - fileOffsetStart)
    }

    func contains(fileOffset: Int) -> Bool {
        fileOffset >= fileOffsetStart && fileOffset < fileOffsetEnd
    }

    func contains(virtualAddress: UInt64) -> Bool {
        virtualAddress >= virtualAddressStart
            && virtualAddress - virtualAddressStart < virtualMemorySize
    }
}

extension MachOCached where Base == MachOFile {
    /// Cached table of file-backed segment mappings sorted by header-relative
    /// file offset.
    var segmentFileMappings: [SegmentFileMapping] {
        storage.memoized(\.segmentFileMappings) {
            Self.makeSegmentFileMappings(for: base)
        }
    }

    private static func makeSegmentFileMappings(for machOFile: MachOFile) -> [SegmentFileMapping] {
        if machOFile.is64Bit {
            collectSegmentFileMappings(from: machOFile.segments64)
        } else {
            collectSegmentFileMappings(from: machOFile.segments32)
        }
    }

    private static func collectSegmentFileMappings<Segments: Sequence>(
        from segments: Segments
    ) -> [SegmentFileMapping] where Segments.Element: SegmentCommandProtocol {
        var mappings: [SegmentFileMapping] = []
        for segment in segments {
            let fileSize = segment.unsignedFileSize
            let virtualMemorySize = segment.unsignedVirtualMemorySize
            guard fileSize > 0, virtualMemorySize > 0 else { continue }

            let mappedFileSize = min(fileSize, virtualMemorySize)
            let fileOffsetStartUnsigned = segment.unsignedFileOffset
            let (fileOffsetEndUnsigned, fileOffsetOverflow) = fileOffsetStartUnsigned.addingReportingOverflow(mappedFileSize)
            guard !fileOffsetOverflow,
                  let fileOffsetStart = Int(exactly: fileOffsetStartUnsigned),
                  let fileOffsetEnd = Int(exactly: fileOffsetEndUnsigned) else {
                continue
            }

            let virtualAddressStart = segment.unsignedVirtualMemoryAddress
            guard virtualAddressStart <= UInt64.max - (virtualMemorySize - 1) else {
                continue
            }

            mappings.append(
                SegmentFileMapping(
                    virtualAddressStart: virtualAddressStart,
                    virtualMemorySize: virtualMemorySize,
                    fileOffsetStart: fileOffsetStart,
                    fileOffsetEnd: fileOffsetEnd
                )
            )
        }
        mappings.sort { $0.fileOffsetStart < $1.fileOffsetStart }
        return mappings
    }
}

extension MachOFile {
    /// Advances a header-relative file offset by a virtual-memory signed delta.
    ///
    /// Takes a direct `fileOffset + delta` fast path when the file is loaded
    /// from a dyld shared cache or fileset (whose offsets are not standalone
    /// header-relative file offsets), or when the target stays inside the
    /// source segment's file-backed range. When `delta` crosses a segment
    /// boundary — such as over a zerofill BSS tail between `__DATA` and a
    /// following file-backed segment — the offset is translated through the
    /// virtual address space into the target segment's file range.
    ///
    /// When the source or target is unmapped, lands in zerofill BSS
    /// (`offsetInTarget >= target.fileSize`), or overflows, falls back to
    /// `fileOffset &+ delta` without trapping.
    package func advanceFileOffset(_ fileOffset: Int, byVirtualDelta delta: Int) -> Int {
        guard !isLoadedFromDyldCache, !isLoadedFromFileset else {
            return fileOffset + delta
        }
        let mappings = cached.segmentFileMappings
        guard let source = mappings.first(where: { $0.contains(fileOffset: fileOffset) }) else {
            return fileOffset &+ delta
        }
        let (directTarget, directOverflow) = fileOffset.addingReportingOverflow(delta)
        if !directOverflow, source.contains(fileOffset: directTarget) {
            return directTarget
        }
        let sourceVirtualAddress = source.virtualAddressStart &+ UInt64(fileOffset - source.fileOffsetStart)
        let (targetVirtualAddress, virtualOverflow): (UInt64, Bool) = if delta >= 0 {
            sourceVirtualAddress.addingReportingOverflow(UInt64(delta))
        } else {
            sourceVirtualAddress.subtractingReportingOverflow(UInt64(delta.magnitude))
        }
        guard !virtualOverflow else {
            return directTarget
        }
        guard let target = mappings.first(where: { $0.contains(virtualAddress: targetVirtualAddress) }) else {
            return directTarget
        }
        let offsetInTarget = targetVirtualAddress - target.virtualAddressStart
        guard offsetInTarget < target.fileSize else {
            return directTarget
        }
        return target.fileOffsetStart + Int(offsetInTarget)
    }
}
