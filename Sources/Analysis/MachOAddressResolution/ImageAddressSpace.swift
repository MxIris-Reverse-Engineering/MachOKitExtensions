import Foundation
import MachOKit

/// Converts between the offsets `MachOSwiftSection` uses and the virtual
/// addresses a disassembler needs: one image's address space, as the offline
/// analyses — the accessor-thunk reader, the cross-reference analysis — read
/// it. Was `ThunkAddressSpace` in `SwiftThunkAnalysis` (evolution proposal
/// `offline-cross-references-and-symbolication`).
///
/// ## Why this type exists at all
///
/// For an image **inside a dyld shared cache** the offsets threaded through
/// `MachOSwiftSection` are not file offsets. `MachOFile.Swift`'s
/// `_sectionOffsetAndSize` establishes the convention:
///
/// ```swift
/// let offset = if let cache = machO.cache {
///     section.address - cache.mainCacheHeader.sharedRegionStart.cast()
/// } else {
///     section.offset
/// }
/// ```
///
/// so every descriptor offset, every relative-pointer target, and the offset a
/// kind-9 node carries are all `unslidVirtualAddress - sharedRegionStart`.
/// Converting is one subtraction.
///
/// Three other conversions look like they would work and do not. All were
/// measured against SwiftUI on the macOS 26 cache, and all fail *silently* —
/// they return a plausible address in the wrong place rather than `nil`:
///
/// | Used instead | What goes wrong |
/// |---|---|
/// | `segment.fileOffset` / `headerStartOffsetInCache` | subcache file offsets; differ from the above by a constant (557056 for SwiftUI), yielding an address still inside `__TEXT` but off by 0x88000 |
/// | `MachOFile.fileOffset(of:)` | file accounting, **not** the accounting `readElements(offset:)` takes — the two are not inverses here |
/// | `FullDyldCache.address(of:)` | a third accounting again (a further 16384 off) |
///
/// The damage is subtle because `adrp` computes its page base from the
/// instruction's own address: an error smaller than a page leaves the
/// candidate addresses *computable and wrong*, pointing into a neighbouring
/// image's segments. Measured symptom: SwiftUI's candidates appearing to live
/// in `TextRecognition`'s `__AUTH_CONST`.
@_spi(Internals) public struct ImageAddressSpace: Sendable {
    /// `sharedRegionStart` when the image lives in a shared cache; `nil` for a
    /// standalone file, where offsets are ordinary file offsets.
    private let sharedRegionStart: UInt64?

    /// File-offset → address mapping for the standalone case, and the
    /// address ranges the image spans for ``containsAddress(_:)``. The load
    /// command's fields as they stand: MachOKit's `Int` accessors trap on a
    /// value of 2^63 or more, which a malformed binary gives, so every
    /// comparison here measures from a start instead of summing to an end.
    private let segments: [(isPageZero: Bool, fileOffset: UInt64, fileSize: UInt64, virtualMemoryAddress: UInt64, virtualMemorySize: UInt64)]

    /// Where the image's mach header sits: the start of `__TEXT`.
    private let textSegmentAddress: UInt64?

    /// The addresses `__TEXT` spans — where code the evaluator may follow
    /// into lives.
    private let textSegmentRange: Range<UInt64>?

    /// Sorted address ranges of executable code in this image (instruction
    /// sections, or executable segments without sections — covering
    /// `__TEXT_EXEC`, `__TEXT_BOOT_EXEC`, `__KLD` in kernel images as well as
    /// `__TEXT,__text` in userland binaries).
    @_spi(Internals) public let executableRanges: [Range<UInt64>]

    @_spi(Internals) public init(of machO: MachOFile) {
        if let cache = machO.cache {
            self.sharedRegionStart = numericCast(cache.mainCacheHeader.sharedRegionStart)
        } else {
            self.sharedRegionStart = nil
        }
        let namedSegments: [(name: String, fileOffset: UInt64, fileSize: UInt64, virtualMemoryAddress: UInt64, virtualMemorySize: UInt64, initialProtection: Int32, sectionCount: UInt32)] = machO.is64Bit
            ? machO.segments64.map { ($0.segmentName, UInt64($0.layout.fileoff), UInt64($0.layout.filesize), UInt64($0.layout.vmaddr), UInt64($0.layout.vmsize), $0.layout.initprot, $0.layout.nsects) }
            : machO.segments32.map { ($0.segmentName, UInt64($0.layout.fileoff), UInt64($0.layout.filesize), UInt64($0.layout.vmaddr), UInt64($0.layout.vmsize), $0.layout.initprot, $0.layout.nsects) }
        segments = namedSegments.map { ($0.name == "__PAGEZERO", $0.fileOffset, $0.fileSize, $0.virtualMemoryAddress, $0.virtualMemorySize) }
        let textSegment = namedSegments.first { $0.name == "__TEXT" }
        textSegmentAddress = textSegment?.virtualMemoryAddress
        textSegmentRange = textSegment.flatMap { segment in
            let (end, overflows) = segment.virtualMemoryAddress.addingReportingOverflow(segment.virtualMemorySize)
            return overflows ? nil : segment.virtualMemoryAddress ..< end
        }
        var collectedExecutableRanges: [Range<UInt64>] = []
        if machO.is64Bit {
            for section in machO.sections64 where section.flags.attributes.contains(.pure_instructions) || section.flags.attributes.contains(.some_instructions) {
                let start = UInt64(section.layout.addr)
                let size = UInt64(section.layout.size)
                guard size > 0, case (let end, false) = start.addingReportingOverflow(size) else { continue }
                collectedExecutableRanges.append(start ..< end)
            }
        } else {
            for section in machO.sections32 where section.flags.attributes.contains(.pure_instructions) || section.flags.attributes.contains(.some_instructions) {
                let start = UInt64(section.layout.addr)
                let size = UInt64(section.layout.size)
                guard size > 0, case (let end, false) = start.addingReportingOverflow(size) else { continue }
                collectedExecutableRanges.append(start ..< end)
            }
        }
        for segment in namedSegments where segment.sectionCount == 0 && (segment.initialProtection & 4) != 0 && segment.virtualMemorySize > 0 {
            guard case (let end, false) = segment.virtualMemoryAddress.addingReportingOverflow(segment.virtualMemorySize) else { continue }
            collectedExecutableRanges.append(segment.virtualMemoryAddress ..< end)
        }
        executableRanges = Self.mergedRanges(collectedExecutableRanges)
    }

    private static func mergedRanges(_ ranges: [Range<UInt64>]) -> [Range<UInt64>] {
        guard !ranges.isEmpty else { return [] }
        let sorted = ranges.sorted { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }
        var merged: [Range<UInt64>] = [sorted[0]]
        for range in sorted.dropFirst() {
            let lastIndex = merged.count - 1
            if range.lowerBound <= merged[lastIndex].upperBound {
                merged[lastIndex] = merged[lastIndex].lowerBound ..< max(merged[lastIndex].upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// Whether `address` lies in this image's `__TEXT` segment.
    @_spi(Internals) public func isInTextSegment(_ address: UInt64) -> Bool {
        textSegmentRange?.contains(address) ?? false
    }

    /// Whether `address` lies in any executable code range of this image
    /// (including `__TEXT_EXEC`, `__TEXT_BOOT_EXEC`, and `__KLD` in kernel
    /// images).
    @_spi(Internals) public func isExecutableAddress(_ address: UInt64) -> Bool {
        var low = 0
        var high = executableRanges.count
        while low < high {
            let middle = (low + high) / 2
            if executableRanges[middle].lowerBound <= address {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low > 0 else { return false }
        return executableRanges[low - 1].contains(address)
    }

    /// Whether `address` lies in any of this image's segments.
    ///
    /// Not the same question as ``offset(forAddress:)`` answering: inside a
    /// shared cache that conversion is one subtraction and answers for
    /// EVERY address in the cache, another image's included — so a callee
    /// reached through a rebased pointer (libswiftSynchronization's `Mutex`
    /// accessor from SwiftUICore) has an offset here that means nothing to
    /// this image's indexes. This is the test that sends such an address to
    /// the cache's image table instead.
    @_spi(Internals) public func containsAddress(_ address: UInt64) -> Bool {
        segments.contains { address >= $0.virtualMemoryAddress && address - $0.virtualMemoryAddress < $0.virtualMemorySize }
    }

    /// An `ExportedSymbol.offset` → address.
    ///
    /// The export trie stores each symbol as an offset **from the mach
    /// header**, and `MachOKit` hands that number over unchanged for a cache
    /// image — so it is NOT a file offset there, and mapping it through the
    /// segments' file ranges lands inside `__LINKEDIT` (measured:
    /// `libswiftCore`'s `_$sShMa`, header offset 4598948, "found" at
    /// 0x1FFD3E9A4 — a computable, plausible, wrong address 1.8 GB past the
    /// real one). The header is the first byte of `__TEXT`, so the address
    /// is `__TEXT`'s plus the offset, which is also right for a standalone
    /// dylib (`__TEXT` at 0) and an executable (`__TEXT` at 0x100000000).
    @_spi(Internals) public func address(forExportedSymbolOffset offset: Int) -> UInt64? {
        address(forHeaderOffset: offset)
    }

    /// The address `offset` bytes from the Mach header — the first byte of
    /// `__TEXT`. What an export trie's offsets count from, and a standalone
    /// file's chained fixups: their rebase targets are offsets from the
    /// image's preferred load address, which is `__TEXT`'s.
    @_spi(Internals) public func address(forHeaderOffset offset: Int) -> UInt64? {
        textSegmentAddress.map { UInt64(bitPattern: Int64(bitPattern: $0) &+ Int64(offset)) }
    }

    @_spi(Internals) public func address(forOffset offset: Int) -> UInt64? {
        if let sharedRegionStart {
            return UInt64(bitPattern: Int64(offset)) &+ sharedRegionStart
        }
        let unsignedOffset = UInt64(bitPattern: Int64(offset))
        if offset >= 0 {
            for segment in segments where unsignedOffset >= segment.fileOffset && unsignedOffset - segment.fileOffset < segment.fileSize {
                return segment.virtualMemoryAddress &+ (unsignedOffset - segment.fileOffset)
            }
        }
        // Zero-fill BSS tail (e.g. __DATA,__bss / __common where vmsize > filesize):
        // SymbolValueOffsetConverter leaves BSS symbols at their raw virtual address
        // so they never collide with subsequent file-backed segments.
        // Skip __PAGEZERO (vmaddr = 0, vmsize = 4 GiB, filesize = 0) so out-of-file
        // offsets on 64-bit executables keep returning `nil`.
        for segment in segments where !segment.isPageZero && segment.virtualMemorySize > segment.fileSize {
            if unsignedOffset >= segment.virtualMemoryAddress {
                let delta = unsignedOffset - segment.virtualMemoryAddress
                if delta >= segment.fileSize, delta < segment.virtualMemorySize {
                    return unsignedOffset
                }
            }
        }
        return nil
    }

    /// A `MachOFile` symbol table entry's value (`Symbol.offset`) → address,
    /// when it lies in one of this image's segments.
    ///
    /// `MachOKit` hands over the raw `n_value`, which already IS the unslid
    /// address — in a standalone file, inside a shared cache, and in a
    /// high-half kernel image alike (where bit 63 is set).
    @_spi(Internals) public func address(forSymbolValue symbolValue: Int) -> UInt64? {
        let address = UInt64(bitPattern: Int64(symbolValue))
        return containsAddress(address) ? address : nil
    }

    @_spi(Internals) public func offset(forAddress address: UInt64) -> Int? {
        if let sharedRegionStart {
            guard address >= sharedRegionStart else { return nil }
            return Int(exactly: address - sharedRegionStart)
        }
        for segment in segments where address >= segment.virtualMemoryAddress && address - segment.virtualMemoryAddress < segment.fileSize {
            return Int(exactly: segment.fileOffset &+ (address - segment.virtualMemoryAddress))
        }
        return nil
    }
}
