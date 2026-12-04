import MachOKit
import MachOKitExtensions

/// Converts a symbol table entry's value into the offset the symbol index
/// files it under — the accounting every descriptor-derived offset (a vtable
/// slot's implementation, a witness, a relative pointer's target) asks with.
///
/// `MachOKit` hands a `MachOFile` symbol over with its raw `n_value`, which is
/// a virtual address, whatever its documentation says:
///
/// | Image | Symbol value | Index offset |
/// |---|---|---|
/// | `MachOImage` (in-process) | already an offset from the mach header | unchanged |
/// | `MachOFile` in a dyld shared cache | unslid address | the value minus `sharedRegionStart` |
/// | standalone `MachOFile` | address | the file offset its segment maps it to |
///
/// A dylib links `__TEXT` at 0, where a standalone file's addresses and file
/// offsets coincide — which hid the standalone case until a main executable
/// (`__TEXT` at 0x100000000) had every symbol filed 0x100000000 too high: its
/// member addresses printed doubled, and no vtable slot found its name.
@_spi(Internals)
public struct SymbolValueOffsetConverter: Sendable {
    /// A segment's load command fields as they stand: MachOKit's `Int`
    /// accessors trap on a value of 2^63 or more, which a malformed binary
    /// gives.
    private struct SegmentMapping {
        let virtualMemoryAddress: UInt64
        let virtualMemorySize: UInt64
        let fileOffset: UInt64
    }

    private enum Accounting {
        case unchanged
        case sharedRegion(start: Int)
        case segments([SegmentMapping])
    }

    private let accounting: Accounting

    public init(for machO: some MachORepresentableWithCache) {
        guard let machOFile = machO.asMachOFile else {
            accounting = .unchanged
            return
        }
        if let cache = machOFile.cache {
            accounting = .sharedRegion(start: cache.mainCacheHeader.sharedRegionStart.cast())
        } else {
            // Read once: `segments` walks the load commands on every access.
            accounting = .segments(machOFile.is64Bit
                ? machOFile.segments64.map { SegmentMapping(virtualMemoryAddress: UInt64($0.layout.vmaddr), virtualMemorySize: UInt64($0.layout.vmsize), fileOffset: UInt64($0.layout.fileoff)) }
                : machOFile.segments32.map { SegmentMapping(virtualMemoryAddress: UInt64($0.layout.vmaddr), virtualMemorySize: UInt64($0.layout.vmsize), fileOffset: UInt64($0.layout.fileoff)) })
        }
    }

    /// The index offset for `value`. A value that is no address in the image
    /// — negative (bit 63 set) or outside every segment, as an absolute
    /// symbol's constant can be — is returned unchanged, and so is one whose
    /// file offset no `Int` holds: a malformed segment's.
    public func offset(forSymbolValue value: Int) -> Int {
        switch accounting {
        case .unchanged:
            return value
        case .sharedRegion(let sharedRegionStart):
            return value >= 0 ? value - sharedRegionStart : value
        case .segments(let segments):
            guard value >= 0 else { return value }
            let address = UInt64(value)
            for segment in segments where address >= segment.virtualMemoryAddress && address - segment.virtualMemoryAddress < segment.virtualMemorySize {
                let (fileOffset, overflows) = segment.fileOffset.addingReportingOverflow(address - segment.virtualMemoryAddress)
                return overflows ? value : Int(exactly: fileOffset) ?? value
            }
            return value
        }
    }
}
