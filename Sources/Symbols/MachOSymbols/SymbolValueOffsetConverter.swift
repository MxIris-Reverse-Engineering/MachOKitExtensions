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
        let fileSize: UInt64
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
                ? machOFile.segments64.compactMap {
                    guard $0.segmentName != "__PAGEZERO" else { return nil }
                    return SegmentMapping(
                        virtualMemoryAddress: UInt64($0.layout.vmaddr),
                        virtualMemorySize: UInt64($0.layout.vmsize),
                        fileOffset: UInt64($0.layout.fileoff),
                        fileSize: UInt64($0.layout.filesize)
                    )
                }
                : machOFile.segments32.compactMap {
                    guard $0.segmentName != "__PAGEZERO" else { return nil }
                    return SegmentMapping(
                        virtualMemoryAddress: UInt64($0.layout.vmaddr),
                        virtualMemorySize: UInt64($0.layout.vmsize),
                        fileOffset: UInt64($0.layout.fileoff),
                        fileSize: UInt64($0.layout.filesize)
                    )
                })
        }
    }

    /// The index offset for `value`.
    ///
    /// - Addresses backed by file bytes (`delta < segment.fileSize`) map
    ///   bijectively to their non-negative file offset (`segment.fileOffset + delta`),
    ///   including high-half kernel addresses (bit 63 set, e.g. `0xfffffe00...`).
    /// - Addresses in a segment's zero-fill BSS tail (`delta >= segment.fileSize`)
    ///   have no file bytes; projecting them past `segment.fileOffset + fileSize`
    ///   would collide with the next file-backed segment (`__LINKEDIT`,
    ///   `__HIBDATA`, `__LINKINFO`, etc.), so they stay under their raw virtual
    ///   address `value`.
    /// - Values outside every segment (such as userland `N_ABS` constants) stay
    ///   unchanged.
    public func offset(forSymbolValue value: Int) -> Int {
        switch accounting {
        case .unchanged:
            return value
        case .sharedRegion(let sharedRegionStart):
            return value >= 0 ? value - sharedRegionStart : value
        case .segments(let segments):
            let address = UInt64(bitPattern: Int64(value))
            for segment in segments where address >= segment.virtualMemoryAddress && address - segment.virtualMemoryAddress < segment.virtualMemorySize {
                let delta = address - segment.virtualMemoryAddress
                guard delta < segment.fileSize else {
                    return value
                }
                let (fileOffset, overflows) = segment.fileOffset.addingReportingOverflow(delta)
                return overflows ? value : Int(exactly: fileOffset) ?? value
            }
            return value
        }
    }
}
