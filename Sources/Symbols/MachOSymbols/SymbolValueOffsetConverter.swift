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

    /// The index offset for `value`. A value that lies outside every segment
    /// (such as an absolute symbol's arbitrary constant, e.g. bit 63 set on
    /// userland `N_ABS`) is returned unchanged, whereas a kernel's high-half
    /// address (bit 63 set, e.g. `0xfffffe00...`) matches its segment and maps
    /// to its non-negative file offset.
    public func offset(forSymbolValue value: Int) -> Int {
        switch accounting {
        case .unchanged:
            return value
        case .sharedRegion(let sharedRegionStart):
            return value >= 0 ? value - sharedRegionStart : value
        case .segments(let segments):
            let address = UInt64(bitPattern: Int64(value))
            for segment in segments where address >= segment.virtualMemoryAddress && address - segment.virtualMemoryAddress < segment.virtualMemorySize {
                let (fileOffset, overflows) = segment.fileOffset.addingReportingOverflow(address - segment.virtualMemoryAddress)
                return overflows ? value : Int(exactly: fileOffset) ?? value
            }
            return value
        }
    }
}
