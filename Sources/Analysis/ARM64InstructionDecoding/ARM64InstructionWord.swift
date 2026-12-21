/// Readers for the few A64 encodings this package decodes by hand.
///
/// Each reader answers `nil` for a word that is not the instruction it reads.
/// Addresses may be in any address space — unslid or runtime — as long as
/// the instruction's own address is given in the same one: `adrp`, `adr` and
/// the immediate branches are relative to it.
///
/// Hand decoding exists for throughput: scanning every function of a dyld
/// shared cache through Capstone costs about 950 CPU seconds, through these
/// readers about 20 (measured on macOS 27.2, evolution proposal
/// `cross-reference-analysis`).
@_spi(Internals) public enum ARM64InstructionWord {
    /// The register number that names the zero register or the stack
    /// pointer, depending on the instruction.
    @_spi(Internals) public static let zeroOrStackPointerRegister = 31

    @inlinable
    @_spi(Internals) public static func signExtended(_ value: UInt64, bitWidth: Int) -> Int64 {
        let shift = UInt64(64 - bitWidth)
        return Int64(bitPattern: value << shift) >> Int64(shift)
    }

    @inlinable
    @_spi(Internals) public static func adding(_ displacement: Int64, to address: UInt64) -> UInt64 {
        UInt64(bitPattern: Int64(bitPattern: address) &+ displacement)
    }

    /// `bl label`: the call's target.
    @inlinable
    @_spi(Internals) public static func callTarget(_ word: UInt32, at address: UInt64) -> UInt64? {
        guard word & 0xFC00_0000 == 0x9400_0000 else { return nil }
        return adding(signExtended(UInt64(word & 0x03FF_FFFF) << 2, bitWidth: 28), to: address)
    }

    /// `b label`, the unconditional form: the branch's target.
    @inlinable
    @_spi(Internals) public static func branchTarget(_ word: UInt32, at address: UInt64) -> UInt64? {
        guard word & 0xFC00_0000 == 0x1400_0000 else { return nil }
        return adding(signExtended(UInt64(word & 0x03FF_FFFF) << 2, bitWidth: 28), to: address)
    }

    /// `b.cond`, `cbz` / `cbnz` and `tbz` / `tbnz`: the target taken when the
    /// condition holds.
    @inlinable
    @_spi(Internals) public static func conditionalBranchTarget(_ word: UInt32, at address: UInt64) -> UInt64? {
        if word & 0xFF00_0010 == 0x5400_0000 || word & 0x7E00_0000 == 0x3400_0000 {
            return adding(signExtended(UInt64((word >> 5) & 0x7FFFF) << 2, bitWidth: 21), to: address)
        }
        if word & 0x7E00_0000 == 0x3600_0000 {
            return adding(signExtended(UInt64((word >> 5) & 0x3FFF) << 2, bitWidth: 16), to: address)
        }
        return nil
    }

    /// `adrp xd, label` and `adr xd, label`: the register written, the
    /// address it receives, and whether that is only a page's — `adrp`,
    /// which an `add` completes — rather than the whole address `adr` builds
    /// at once. ld64 turns an `adrp` / `add` pair whose address lies within a
    /// megabyte into `adr` / `nop`.
    @inlinable
    @_spi(Internals) public static func addressMaterialization(_ word: UInt32, at address: UInt64) -> (destination: Int, address: UInt64, isPageAddress: Bool)? {
        let destination = Int(word & 0x1F)
        let immediate = (UInt64((word >> 5) & 0x7FFFF) << 2) | UInt64((word >> 29) & 0x3)
        if word & 0x9F00_0000 == 0x9000_0000 {
            return (destination, adding(signExtended(immediate << 12, bitWidth: 33), to: address & ~UInt64(0xFFF)), true)
        }
        if word & 0x9F00_0000 == 0x1000_0000 {
            return (destination, adding(signExtended(immediate, bitWidth: 21), to: address), false)
        }
        return nil
    }

    /// `add xd, xn, #imm{, lsl #12}` and `sub xd, xn, #imm{, lsl #12}` on
    /// 64-bit registers, the subtraction as a negative addend.
    @inlinable
    @_spi(Internals) public static func addImmediate(_ word: UInt32) -> (destination: Int, source: Int, addend: Int64)? {
        let opcode = word & 0xFF80_0000
        guard opcode == 0x9100_0000 || opcode == 0xD100_0000 else { return nil }
        let shift: UInt64 = (word >> 22) & 1 == 1 ? 12 : 0
        let magnitude = Int64(bitPattern: UInt64((word >> 10) & 0xFFF) << shift)
        return (Int(word & 0x1F), Int((word >> 5) & 0x1F), opcode == 0x9100_0000 ? magnitude : -magnitude)
    }

    /// A 64-bit load from a base register plus a constant displacement:
    /// `ldr xt, [xn, #imm]`, `ldur xt, [xn, #simm]`, the pre-indexed
    /// `ldr xt, [xn, #simm]!`, and `ldraa` / `ldrab`.
    @inlinable
    @_spi(Internals) public static func load(_ word: UInt32) -> (destination: Int, base: Int, displacement: Int64, writesBack: Bool)? {
        let destination = Int(word & 0x1F)
        let base = Int((word >> 5) & 0x1F)
        if word & 0xFFC0_0000 == 0xF940_0000 {
            return (destination, base, Int64((word >> 10) & 0xFFF) << 3, false)
        }
        if word & 0xFFE0_0C00 == 0xF840_0000 {
            return (destination, base, signExtended(UInt64((word >> 12) & 0x1FF), bitWidth: 9), false)
        }
        if word & 0xFFE0_0C00 == 0xF840_0C00 {
            return (destination, base, signExtended(UInt64((word >> 12) & 0x1FF), bitWidth: 9), true)
        }
        if word & 0xFF20_0400 == 0xF820_0400 {
            let immediate = (UInt64((word >> 22) & 1) << 9) | UInt64((word >> 12) & 0x1FF)
            return (destination, base, signExtended(immediate, bitWidth: 10) << 3, (word >> 11) & 1 == 1)
        }
        return nil
    }

    /// A 32-bit load from a base register plus an unsigned, scaled
    /// displacement: `ldr wt, [xn, #imm]` and `ldrsw xt, [xn, #imm]` — how
    /// code reads an Objective-C instance variable's offset variable, a
    /// 32-bit value. The destination is the register written, its 64-bit
    /// view for `ldrsw`.
    @inlinable
    @_spi(Internals) public static func wordLoad(_ word: UInt32) -> (destination: Int, base: Int, displacement: Int64)? {
        switch word & 0xFFC0_0000 {
        case 0xB940_0000, 0xB980_0000:
            return (Int(word & 0x1F), Int((word >> 5) & 0x1F), Int64((word >> 10) & 0xFFF) << 2)
        default:
            return nil
        }
    }

    /// `ldr wt, label` and `ldrsw xt, label`: a 32-bit load from a slot
    /// within a megabyte of the instruction — what ld64 makes of an `adrp` /
    /// `ldrsw` pair reading an instance variable's offset that close.
    @inlinable
    @_spi(Internals) public static func wordLoadLiteral(_ word: UInt32, at address: UInt64) -> (destination: Int, slotAddress: UInt64)? {
        // `ldr wt` is opc 00, `ldrsw` opc 10; 01 is the 64-bit load, 11 a prefetch.
        guard word & 0x7F00_0000 == 0x1800_0000 else { return nil }
        return (Int(word & 0x1F), adding(signExtended(UInt64((word >> 5) & 0x7FFFF) << 2, bitWidth: 21), to: address))
    }

    /// `ldr xt, label`, a 64-bit load from a slot within a megabyte of the
    /// instruction: the register loaded and the slot's address. ld64 turns an
    /// `adrp` / `ldr` pair whose slot lies that close into `nop` / this load —
    /// in a function's body and in a lazily bound stub alike.
    @inlinable
    @_spi(Internals) public static func loadLiteral(_ word: UInt32, at address: UInt64) -> (destination: Int, slotAddress: UInt64)? {
        guard word & 0xFF00_0000 == 0x5800_0000 else { return nil }
        return (Int(word & 0x1F), adding(signExtended(UInt64((word >> 5) & 0x7FFFF) << 2, bitWidth: 21), to: address))
    }

    /// `ret`, `retaa`, `retab`.
    @inlinable
    @_spi(Internals) public static func isReturn(_ word: UInt32) -> Bool {
        word & 0xFFFF_FC1F == 0xD65F_0000 || word == 0xD65F_0BFF || word == 0xD65F_0FFF
    }

    /// A branch or a call through a register.
    @_spi(Internals) public struct RegisterBranch: Equatable, Sendable {
        /// The register holding the destination.
        @_spi(Internals) public let target: Int
        /// The register holding the pointer-authentication modifier
        /// (`blraa` / `blrab` / `braa` / `brab`); `nil` for the forms without one.
        @_spi(Internals) public let modifier: Int?
        @_spi(Internals) public let isCall: Bool
        @_spi(Internals) public let isAuthenticated: Bool

        @inlinable
        @_spi(Internals) public init(target: Int, modifier: Int?, isCall: Bool, isAuthenticated: Bool) {
            self.target = target
            self.modifier = modifier
            self.isCall = isCall
            self.isAuthenticated = isAuthenticated
        }
    }

    /// `blr`, `br`, and their authenticating forms `blraa` / `blrab` /
    /// `blraaz` / `blrabz` / `braa` / `brab` / `braaz` / `brabz`.
    @inlinable
    @_spi(Internals) public static func registerBranch(_ word: UInt32) -> RegisterBranch? {
        let target = Int((word >> 5) & 0x1F)
        switch word & 0xFFFF_FC1F {
        case 0xD63F_0000:
            return RegisterBranch(target: target, modifier: nil, isCall: true, isAuthenticated: false)
        case 0xD61F_0000:
            return RegisterBranch(target: target, modifier: nil, isCall: false, isAuthenticated: false)
        case 0xD63F_081F, 0xD63F_0C1F:
            return RegisterBranch(target: target, modifier: nil, isCall: true, isAuthenticated: true)
        case 0xD61F_081F, 0xD61F_0C1F:
            return RegisterBranch(target: target, modifier: nil, isCall: false, isAuthenticated: true)
        default:
            break
        }
        switch word & 0xFFFF_F800 {
        case 0xD73F_0800:
            return RegisterBranch(target: target, modifier: Int(word & 0x1F), isCall: true, isAuthenticated: true)
        case 0xD71F_0800:
            return RegisterBranch(target: target, modifier: Int(word & 0x1F), isCall: false, isAuthenticated: true)
        default:
            return nil
        }
    }

    /// `movz xd, #imm{, lsl #shift}` and `movk xd, #imm{, lsl #shift}` on
    /// 64-bit registers. `keepsOtherBits` is true for `movk`.
    @inlinable
    @_spi(Internals) public static func moveWide(_ word: UInt32) -> (destination: Int, immediate: UInt16, shift: Int, keepsOtherBits: Bool)? {
        let opcode = word & 0xFF80_0000
        guard opcode == 0xD280_0000 || opcode == 0xF280_0000 else { return nil }
        return (Int(word & 0x1F), UInt16(truncatingIfNeeded: word >> 5), Int((word >> 21) & 0x3) * 16, opcode == 0xF280_0000)
    }

    /// `movz`, `movk`, and `movn` on 32-bit or 64-bit registers.
    /// `keepsOtherBits` is true for `movk`; `isInverted` is true for `movn`.
    @inlinable
    @_spi(Internals) public static func moveWideImmediate(_ word: UInt32) -> (destination: Int, immediate: UInt16, shift: Int, keepsOtherBits: Bool, isInverted: Bool, is64Bit: Bool)? {
        guard (word & 0x1F80_0000) == 0x1280_0000 else { return nil }
        let opcode = (word >> 29) & 0x3
        guard opcode == 0 || opcode == 2 || opcode == 3 else { return nil }
        let is64Bit = (word >> 31) != 0
        let halfwordIndex = Int((word >> 21) & 0x3)
        guard is64Bit || halfwordIndex < 2 else { return nil }
        return (
            destination: Int(word & 0x1F),
            immediate: UInt16(truncatingIfNeeded: word >> 5),
            shift: halfwordIndex * 16,
            keepsOtherBits: opcode == 3,
            isInverted: opcode == 0,
            is64Bit: is64Bit
        )
    }

    /// `mov xd, xm`, which is `orr xd, xzr, xm`.
    @inlinable
    @_spi(Internals) public static func moveRegister(_ word: UInt32) -> (destination: Int, source: Int)? {
        guard word & 0xFFE0_FFE0 == 0xAA00_03E0 else { return nil }
        return (Int(word & 0x1F), Int((word >> 16) & 0x1F))
    }

    /// `mov xd, xm` (`orr xd, xzr, xm`) and `mov wd, wm` (`orr wd, wzr, wm`).
    @inlinable
    @_spi(Internals) public static func moveRegisterAnyWidth(_ word: UInt32) -> (destination: Int, source: Int, is64Bit: Bool)? {
        guard (word & 0x7FE0_FFE0) == 0x2A00_03E0 else { return nil }
        return (
            destination: Int(word & 0x1F),
            source: Int((word >> 16) & 0x1F),
            is64Bit: (word >> 31) != 0
        )
    }

    /// `orr xd, xn, #imm` and `orr wd, wn, #imm` (including the `mov rd, #imm`
    /// bitmask alias when `source == zeroOrStackPointerRegister`).
    @inlinable
    @_spi(Internals) public static func orrImmediate(_ word: UInt32) -> (destination: Int, source: Int, immediate: UInt64, is64Bit: Bool)? {
        guard (word & 0x7F80_0000) == 0x3200_0000 else { return nil }
        let is64Bit = (word >> 31) != 0
        let bitN = Int((word >> 22) & 1)
        guard is64Bit || bitN == 0 else { return nil }
        let rotateAmount = Int((word >> 16) & 0x3F)
        let sizeField = Int((word >> 10) & 0x3F)
        let combined = (bitN << 6) | (~sizeField & 0x3F)
        guard combined >= 2 else { return nil }
        let length = (Int.bitWidth - 1) - combined.leadingZeroBitCount
        let levels = (1 << length) - 1
        let onesMinusOne = sizeField & levels
        guard onesMinusOne != levels else { return nil }
        let effectiveRotate = rotateAmount & levels
        let elementSize = 1 << length
        let onesCount = onesMinusOne + 1
        let rawElement: UInt64 = (UInt64(1) << onesCount) &- 1
        let elementMask: UInt64 = elementSize == 64 ? ~UInt64(0) : ((UInt64(1) << elementSize) &- 1)
        let rotatedElement: UInt64 = if effectiveRotate == 0 {
            rawElement
        } else {
            ((rawElement >> effectiveRotate) | (rawElement << (elementSize - effectiveRotate))) & elementMask
        }
        let totalBits = is64Bit ? 64 : 32
        var replicatedImmediate: UInt64 = 0
        var bitOffset = 0
        while bitOffset < totalBits {
            replicatedImmediate |= rotatedElement << bitOffset
            bitOffset += elementSize
        }
        return (
            destination: Int(word & 0x1F),
            source: Int((word >> 5) & 0x1F),
            immediate: replicatedImmediate,
            is64Bit: is64Bit
        )
    }

    /// A 64-bit store to a base register plus a constant displacement:
    /// `str xt, [xn, #uimm]`, `stur xt, [xn, #simm]`, and the pre-indexed
    /// `str xt, [xn, #simm]!`.
    @inlinable
    @_spi(Internals) public static func store(_ word: UInt32) -> (source: Int, base: Int, displacement: Int64, writesBack: Bool)? {
        let source = Int(word & 0x1F)
        let base = Int((word >> 5) & 0x1F)
        if (word & 0xFFC0_0000) == 0xF900_0000 {
            return (source, base, Int64((word >> 10) & 0xFFF) << 3, false)
        }
        if (word & 0xFFE0_0C00) == 0xF800_0000 {
            return (source, base, signExtended(UInt64((word >> 12) & 0x1FF), bitWidth: 9), false)
        }
        if (word & 0xFFE0_0C00) == 0xF800_0C00 {
            return (source, base, signExtended(UInt64((word >> 12) & 0x1FF), bitWidth: 9), true)
        }
        return nil
    }

    /// `nop`.
    @_spi(Internals) public static let noOperation: UInt32 = 0xD503_201F
}
