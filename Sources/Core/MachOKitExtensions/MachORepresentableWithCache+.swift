import Foundation
import MachOKit

extension MachORepresentableWithCache {
    /// Bitmask to get a valid range of vmaddr from raw vmaddr
    ///
    /// | Arch | `MACH_VM_MAX_ADDRESS` | mask |
    /// |---------|------------------|----------|
    /// | **arm** | `0x80000000` | `0x7FFFFFFF` |
    /// | **arm64 (mac or driver)** | `0x00007FFFFE000000` | `0x00007FFFFFFFFFFF` |
    /// | **arm64 (other)** | `0x0000000FC0000000` | `0x0000000FFFFFFFFF` |
    /// | **i386** | `0x00007FFFFFE00000` | `0x00007FFFFFFFFFFF` |
    ///
    /// [xnu implementation](https://github.com/apple-oss-distributions/xnu/blob/8d741a5de7ff4191bf97d57b9f54c2f6d4a15585/osfmk/mach/arm/vm_param.h#L126)
    public var vmaddrMask: UInt64? {
        // CPU_TYPE_I386 and CPU_TYPE_X86 share raw value 7. MachOKit decodes it
        // as `.x86` before 0.53 and as `.i386` from 0.53 on, where `.x86` no
        // longer exists, so match the raw value to work with both.
        if header.cpu.typeRawValue == CPUType.i386.rawValue {
            return 0xFFFF_FFFF
        }
        switch header.cpuType {
        case .x86_64:
            return 0x0000_7FFF_FFFF_FFFF
        case .arm:
            return 0x7FFF_FFFF
        case .arm64:
            if let platform = loadCommands.info(of: LoadCommand.buildVersion)?.platform {
                if [
                    .macOS,
                    .driverKit,
                ].contains(platform) || isMacOS == true {
                    return 0x0000_7FFF_FFFF_FFFF
                } else {
                    return 0x0000_000F_FFFF_FFFF
                }
            }
            return 0x0000_000F_FFFF_FFFF // FIXME: fallback
        case .arm64_32:
            return 0x7FFF_FFFF
        default:
            return nil
        }
    }

    /// Canonical high-bit mask for high-half kernel address spaces (`nil` for
    /// userland binaries).
    ///
    /// Derives the leading-ones canonical prefix from the lowest high-half
    /// segment address, while preserving known XNU `T1SZ_BOOT` configurations
    /// whose segments link above the base of `TTBR1`:
    /// - iOS / x86_64 kernels (`>= 0xFFFF_FF80_0000_0000`, e.g. `0xFFFF_FFF0_...`
    ///   with `T1SZ_BOOT == 25`) -> `0xFFFF_FF80_0000_0000` (25 leading 1-bits).
    /// - macOS arm64e kernels and kernelcache filesets (`0xFFFF_FE00_...`
    ///   with `T1SZ_BOOT == 17`) -> `0xFFFF_8000_0000_0000` (17 leading 1-bits),
    ///   so canonical 47-bit addresses below `0xFFFF_FE00_0000_0000` are preserved.
    /// - Other high-half layouts (e.g. `T1SZ == 22` preloaded kernels linked at
    ///   `0xFFFF_FC00_0000_0000`, or `T1SZ == 16...24`) -> exact leading-ones
    ///   prefix `~UInt64(0) << (64 - leadingOneBitCount)`.
    private var highHalfCanonicalMask: UInt64? {
        guard is64Bit else { return nil }
        var minimumHighAddress: UInt64?
        for segment in segments64 where segment.unsignedVirtualMemoryAddress >= 0xFFFF_0000_0000_0000 {
            minimumHighAddress = min(minimumHighAddress ?? segment.unsignedVirtualMemoryAddress, segment.unsignedVirtualMemoryAddress)
        }
        guard let minimumHighAddress else {
            return header.fileType == .fileset ? 0xFFFF_8000_0000_0000 : nil
        }
        let leadingOneBitCount = (~minimumHighAddress).leadingZeroBitCount
        if leadingOneBitCount >= 25 {
            return 0xFFFF_FF80_0000_0000
        }
        if leadingOneBitCount == 23 {
            return 0xFFFF_8000_0000_0000
        }
        let canonicalLeadingOneBitCount = max(leadingOneBitCount, 16)
        return ~UInt64(0) << (64 - canonicalLeadingOneBitCount)
    }

    /// Strips pointer authentication codes (PAC) and Objective-C tagged pointer bits from a raw virtual memory address.
    ///
    /// This method applies the appropriate architecture-specific bitmask to remove extra bits
    /// used for pointer authentication or tagged pointers, returning the "clean" virtual memory address.
    ///
    /// - Parameter rawVMAddr: The raw virtual memory address, potentially containing PAC or tagged pointer bits.
    /// - Returns: The virtual memory address with PAC and tagged pointer bits removed.
    public func stripPointerTags(of rawVMAddr: UInt64) -> UInt64 {
        if let highHalfCanonicalMask {
            // Signed arm64e kernel pointers carry bit 55 == 1; always restore
            // the canonical high bits (even if bits 48..63 happen to be 0xFFFF
            // while lower canonical prefix bits such as bit 47, 22-bit bits
            // 42..46, or iOS bits 39..46 carry PAC zeros).
            if (rawVMAddr & (UInt64(1) << 55)) != 0 {
                return rawVMAddr | highHalfCanonicalMask
            }
            return rawVMAddr
        }
        var vmaddr = rawVMAddr
        if let vmaddrMask {
            vmaddr &= vmaddrMask // PAC & objc tagged pointer
        }
        // vmaddr &= ~3 // objc pointer union
        return vmaddr
    }

    public func stripPointerTags(of ptr: UnsafeRawPointer) throws -> UnsafeRawPointer {
        let address: UInt64 = .init(UInt(bitPattern: ptr))
        let strippedPtr: UInt64 = stripPointerTags(of: address)
        return try UnsafeRawPointer(nonZeroBitPattern: UInt(strippedPtr))
    }
}

extension MachORepresentableWithCache {
    private var isMacOS: Bool? {
        let loadCommands = loadCommands
        if let platform = loadCommands.info(of: LoadCommand.buildVersion)?.platform {
            return [
                .macOS,
                .macOSExclaveKit,
                .macOSExclaveCore,
                .macCatalyst,
            ].contains(
                platform
            )
        }
        if loadCommands.info(of: LoadCommand.versionMinMacosx) != nil {
            return true
        }

        if loadCommands.info(of: LoadCommand.versionMinIphoneos) != nil ||
            loadCommands.info(of: LoadCommand.versionMinWatchos) != nil ||
            loadCommands.info(of: LoadCommand.versionMinTvos) != nil {
            return false
        }

        if header.isInDyldCache,
           let cache = cache {
            return cache.header.platform == .macOS
        }

        return nil
    }
}

public func stripPointerTags(of rawVMAddr: UInt64) -> UInt64 {
    MachOImage.current().stripPointerTags(of: rawVMAddr)
}

extension UnsafeRawPointer {
    public func stripPointerTags() throws -> UnsafeRawPointer {
        try .init(nonZeroBitPattern: UInt(MachOKitExtensions.stripPointerTags(of: UInt64(UInt(bitPattern: self)))))
    }
}
