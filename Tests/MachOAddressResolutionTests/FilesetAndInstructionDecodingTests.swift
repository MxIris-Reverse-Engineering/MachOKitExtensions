import Foundation
import Testing
import MachOKit
import MachOKitExtensions
@_spi(Internals) import ARM64InstructionDecoding
@_spi(Internals) import MachOAddressResolution

@Suite("FilesetAndInstructionDecodingTests")
struct FilesetAndInstructionDecodingTests {
    // MARK: - ARM64InstructionWord extensions

    @Test func moveWideImmediateDecodes32BitAnd64BitMovzMovkMovn() {
        // movz w3, #0x100 -> sf=0, opc=10, hw=0, imm16=0x100, rd=3
        let moveZero32: UInt32 = 0x5280_2003
        let decodedZero32 = ARM64InstructionWord.moveWideImmediate(moveZero32)
        #expect(decodedZero32?.destination == 3)
        #expect(decodedZero32?.immediate == 0x100)
        #expect(decodedZero32?.shift == 0)
        #expect(decodedZero32?.keepsOtherBits == false)
        #expect(decodedZero32?.isInverted == false)
        #expect(decodedZero32?.is64Bit == false)

        // movk w3, #0x0002, lsl #16 -> sf=0, opc=11, hw=1, imm16=2, rd=3
        let moveKeep32: UInt32 = 0x72A0_0043
        let decodedKeep32 = ARM64InstructionWord.moveWideImmediate(moveKeep32)
        #expect(decodedKeep32?.destination == 3)
        #expect(decodedKeep32?.immediate == 0x0002)
        #expect(decodedKeep32?.shift == 16)
        #expect(decodedKeep32?.keepsOtherBits == true)
        #expect(decodedKeep32?.isInverted == false)
        #expect(decodedKeep32?.is64Bit == false)

        // movn x8, #0 -> sf=1, opc=00, hw=0, imm16=0, rd=8
        let moveNot64: UInt32 = 0x9280_0008
        let decodedNot64 = ARM64InstructionWord.moveWideImmediate(moveNot64)
        #expect(decodedNot64?.destination == 8)
        #expect(decodedNot64?.immediate == 0)
        #expect(decodedNot64?.shift == 0)
        #expect(decodedNot64?.keepsOtherBits == false)
        #expect(decodedNot64?.isInverted == true)
        #expect(decodedNot64?.is64Bit == true)

        // Invalid 32-bit hw=2 must return nil.
        let invalidShift32: UInt32 = 0x52C0_0003
        #expect(ARM64InstructionWord.moveWideImmediate(invalidShift32) == nil)
    }

    @Test func moveRegisterAnyWidthDecodes32BitAnd64BitRegisterMoves() {
        // mov x0, x19 (orr x0, xzr, x19)
        let move64: UInt32 = 0xAA13_03E0
        let decoded64 = ARM64InstructionWord.moveRegisterAnyWidth(move64)
        #expect(decoded64?.destination == 0)
        #expect(decoded64?.source == 19)
        #expect(decoded64?.is64Bit == true)

        // mov w3, w20 (orr w3, wzr, w20)
        let move32: UInt32 = 0x2A14_03E3
        let decoded32 = ARM64InstructionWord.moveRegisterAnyWidth(move32)
        #expect(decoded32?.destination == 3)
        #expect(decoded32?.source == 20)
        #expect(decoded32?.is64Bit == false)
    }

    @Test func orrImmediateDecodes32BitAnd64BitBitmaskImmediates() {
        // orr w3, wzr, #0x100 (mov w3, #0x100): sf=0, N=0, immr=24, imms=0, rn=31, rd=3
        let orrPowerOfTwo32: UInt32 = 0x3218_03E3
        let decodedPowerOfTwo = ARM64InstructionWord.orrImmediate(orrPowerOfTwo32)
        #expect(decodedPowerOfTwo?.destination == 3)
        #expect(decodedPowerOfTwo?.source == ARM64InstructionWord.zeroOrStackPointerRegister)
        #expect(decodedPowerOfTwo?.immediate == 0x100)
        #expect(decodedPowerOfTwo?.is64Bit == false)

        // orr x2, xzr, #0xFF: sf=1, N=1, immr=0, imms=7, rn=31, rd=2
        let orrLowByte64: UInt32 = 0xB240_1FE2
        let decodedLowByte = ARM64InstructionWord.orrImmediate(orrLowByte64)
        #expect(decodedLowByte?.destination == 2)
        #expect(decodedLowByte?.immediate == 0xFF)
        #expect(decodedLowByte?.is64Bit == true)

        // orr w4, wzr, #0x55555555: sf=0, N=0, immr=0, imms=0x3C (len=1, s=0), rn=31, rd=4
        let orrRepeating32: UInt32 = 0x3200_F3E4
        let decodedRepeating = ARM64InstructionWord.orrImmediate(orrRepeating32)
        #expect(decodedRepeating?.destination == 4)
        #expect(decodedRepeating?.immediate == 0x5555_5555)
        #expect(decodedRepeating?.is64Bit == false)

        // Reserved N=1 with sf=0 must return nil.
        let invalidN32: UInt32 = 0x3240_03E3
        #expect(ARM64InstructionWord.orrImmediate(invalidN32) == nil)
    }

    @Test func storeDecodesUnsignedUnscaledAndPreIndexed64BitStores() {
        // str x8, [x0]
        let storeZeroOffset: UInt32 = 0xF900_0008
        let decodedZero = ARM64InstructionWord.store(storeZeroOffset)
        #expect(decodedZero?.source == 8)
        #expect(decodedZero?.base == 0)
        #expect(decodedZero?.displacement == 0)
        #expect(decodedZero?.writesBack == false)

        // str x20, [x19, #0x10] (imm12 = 2 -> 16)
        let storeOffset16: UInt32 = 0xF900_0A74
        let decoded16 = ARM64InstructionWord.store(storeOffset16)
        #expect(decoded16?.source == 20)
        #expect(decoded16?.base == 19)
        #expect(decoded16?.displacement == 16)
        #expect(decoded16?.writesBack == false)

        // stur x8, [x0, #-8] (imm9 = 0x1F8)
        let storeNegative: UInt32 = 0xF81F_8008
        let decodedNegative = ARM64InstructionWord.store(storeNegative)
        #expect(decodedNegative?.source == 8)
        #expect(decodedNegative?.base == 0)
        #expect(decodedNegative?.displacement == -8)
        #expect(decodedNegative?.writesBack == false)

        // str x8, [x0, #-16]! (imm9 = 0x1F0, pre-index)
        let storePreIndex: UInt32 = 0xF81F_0C08
        let decodedPreIndex = ARM64InstructionWord.store(storePreIndex)
        #expect(decodedPreIndex?.source == 8)
        #expect(decodedPreIndex?.base == 0)
        #expect(decodedPreIndex?.displacement == -16)
        #expect(decodedPreIndex?.writesBack == true)
    }

    // MARK: - FilesetImageLocator, ImageAddressSpace, and SlotResolver

    private static let outerTextAddress: UInt64 = 0xFFFF_FE00_0700_4000
    private static let kernelTextAddress: UInt64 = 0xFFFF_FE00_0700_8000
    private static let kernelTextFileOffset: UInt64 = 0x4000
    private static let kernelTextExecAddress: UInt64 = 0xFFFF_FE00_0700_C000
    private static let kernelTextExecFileOffset: UInt64 = 0x8000
    private static let driverTextAddress: UInt64 = 0xFFFF_FE00_0701_0000
    private static let driverTextFileOffset: UInt64 = 0xC000
    private static let driverTextExecAddress: UInt64 = 0xFFFF_FE00_0701_4000
    private static let driverTextExecFileOffset: UInt64 = 0x10000
    private static let dataConstAddress: UInt64 = 0xFFFF_FE00_0701_8000
    private static let dataConstFileOffset: UInt64 = 0x14000
    private static let dataConstSize: UInt64 = 0x8000
    private static let linkEditAddress: UInt64 = 0xFFFF_FE00_0702_0000
    private static let linkEditFileOffset: UInt64 = 0x1C000
    private static let linkEditFileSize: UInt64 = 0x1000

    private static let driverSlotFileOffset: UInt64 = 0x18010
    private static let driverSlotAddress: UInt64 = dataConstAddress + 0x4010
    private static let kernelFunctionRuntimeOffset: UInt64 = 0x8200 // outerTextAddress + 0x8200 == kernelTextExecAddress + 0x200

    private static func makeSyntheticKernelFileset() -> Data {
        var bytes = [UInt8](repeating: 0, count: Int(linkEditFileOffset + linkEditFileSize))

        func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + index] = byte
                }
            }
        }

        func writeString(_ string: String, at offset: Int) {
            for (index, byte) in string.utf8.enumerated() {
                bytes[offset + index] = byte
            }
        }

        func writeSegment64(
            named name: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32,
            sections: [(name: String, address: UInt64, size: UInt64, offset: UInt32, flags: UInt32)] = []
        ) -> Int {
            let commandSize = 72 + sections.count * 80
            write(UInt32(0x19), at: offset)
            write(UInt32(commandSize), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
            write(UInt32(sections.count), at: offset + 64)

            var sectionCursor = offset + 72
            for section in sections {
                writeString(section.name, at: sectionCursor)
                writeString(name, at: sectionCursor + 16)
                write(section.address, at: sectionCursor + 32)
                write(section.size, at: sectionCursor + 40)
                write(section.offset, at: sectionCursor + 48)
                write(UInt32(2), at: sectionCursor + 52)
                write(section.flags, at: sectionCursor + 64)
                sectionCursor += 80
            }
            return commandSize
        }

        func writeFilesetEntry(
            identifier: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            fileOffset: UInt64
        ) -> Int {
            let alignedSize = (32 + identifier.utf8.count + 1 + 7) & ~7
            write(UInt32(0x8000_0035), at: offset)
            write(UInt32(alignedSize), at: offset + 4)
            write(virtualMemoryAddress, at: offset + 8)
            write(fileOffset, at: offset + 16)
            write(UInt32(32), at: offset + 24)
            writeString(identifier, at: offset + 32)
            return alignedSize
        }

        // Chained fixups for outer __DATA_CONST page 1 (driver's slot at 0x18010 -> kernel function at outerTextAddress + 0x8200)
        let fixupsOffset = Int(linkEditFileOffset)
        write(UInt32(0), at: fixupsOffset + 0)
        write(UInt32(32), at: fixupsOffset + 4)
        write(UInt32(128), at: fixupsOffset + 8)
        write(UInt32(128), at: fixupsOffset + 12)
        write(UInt32(0), at: fixupsOffset + 16)
        write(UInt32(1), at: fixupsOffset + 20)
        write(UInt32(0), at: fixupsOffset + 24)

        let startsInImageOffset = fixupsOffset + 32
        write(UInt32(3), at: startsInImageOffset + 0)
        write(UInt32(0), at: startsInImageOffset + 4)
        write(UInt32(20), at: startsInImageOffset + 8)
        write(UInt32(0), at: startsInImageOffset + 12)

        let segmentStartsOffset = startsInImageOffset + 20
        write(UInt32(26), at: segmentStartsOffset + 0)
        write(UInt16(0x4000), at: segmentStartsOffset + 4)
        write(UInt16(8), at: segmentStartsOffset + 6) // DYLD_CHAINED_PTR_64_KERNEL_CACHE
        write(dataConstFileOffset, at: segmentStartsOffset + 8)
        write(UInt32(0), at: segmentStartsOffset + 16)
        write(UInt16(2), at: segmentStartsOffset + 20)
        write(UInt16(0xFFFF), at: segmentStartsOffset + 22) // DYLD_CHAINED_PTR_START_NONE on page 0
        write(UInt16(0x10), at: segmentStartsOffset + 24) // page 1 at 0x18010
        write(kernelFunctionRuntimeOffset & 0x3FFF_FFFF, at: Int(driverSlotFileOffset))

        // Outer header + load commands
        var cursor = 32
        cursor += writeSegment64(
            named: "__TEXT",
            at: cursor,
            virtualMemoryAddress: outerTextAddress,
            virtualMemorySize: 0x14000,
            fileOffset: 0,
            fileSize: 0x14000,
            protection: 5
        )
        cursor += writeSegment64(
            named: "__DATA_CONST",
            at: cursor,
            virtualMemoryAddress: dataConstAddress,
            virtualMemorySize: dataConstSize,
            fileOffset: dataConstFileOffset,
            fileSize: dataConstSize,
            protection: 3
        )
        cursor += writeSegment64(
            named: "__LINKEDIT",
            at: cursor,
            virtualMemoryAddress: linkEditAddress,
            virtualMemorySize: linkEditFileSize,
            fileOffset: linkEditFileOffset,
            fileSize: linkEditFileSize,
            protection: 1
        )
        write(UInt32(0x8000_0034), at: cursor) // LC_DYLD_CHAINED_FIXUPS
        write(UInt32(16), at: cursor + 4)
        write(UInt32(fixupsOffset), at: cursor + 8)
        write(UInt32(160), at: cursor + 12)
        cursor += 16
        cursor += writeFilesetEntry(
            identifier: "com.apple.kernel",
            at: cursor,
            virtualMemoryAddress: kernelTextAddress,
            fileOffset: kernelTextFileOffset
        )
        cursor += writeFilesetEntry(
            identifier: "com.apple.driver.Example",
            at: cursor,
            virtualMemoryAddress: driverTextAddress,
            fileOffset: driverTextFileOffset
        )

        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0xC000_0002), at: 8)
        write(UInt32(0xC), at: 12)
        write(UInt32(6), at: 16)
        write(UInt32(cursor - 32), at: 20)

        func writeChild(
            at entryOffset: Int,
            fileType: UInt32,
            textAddress: UInt64,
            textFileOffset: UInt64,
            textExecAddress: UInt64,
            textExecFileOffset: UInt64,
            dataConstSliceAddress: UInt64,
            dataConstSliceFileOffset: UInt64
        ) {
            var childCursor = entryOffset + 32
            childCursor += writeSegment64(
                named: "__TEXT",
                at: childCursor,
                virtualMemoryAddress: textAddress,
                virtualMemorySize: 0x4000,
                fileOffset: textFileOffset,
                fileSize: 0x4000,
                protection: 5,
                sections: [
                    (name: "__cstring", address: textAddress + 0x1000, size: 0x100, offset: UInt32(textFileOffset + 0x1000), flags: 0x2),
                ]
            )
            childCursor += writeSegment64(
                named: "__TEXT_EXEC",
                at: childCursor,
                virtualMemoryAddress: textExecAddress,
                virtualMemorySize: 0x4000,
                fileOffset: textExecFileOffset,
                fileSize: 0x4000,
                protection: 5,
                sections: [
                    (name: "__text", address: textExecAddress, size: 0x1000, offset: UInt32(textExecFileOffset), flags: 0x8000_0400),
                ]
            )
            childCursor += writeSegment64(
                named: "__DATA_CONST",
                at: childCursor,
                virtualMemoryAddress: dataConstSliceAddress,
                virtualMemorySize: 0x4000,
                fileOffset: dataConstSliceFileOffset,
                fileSize: 0x4000,
                protection: 3,
                sections: [
                    (name: "__const", address: dataConstSliceAddress, size: 0x1000, offset: UInt32(dataConstSliceFileOffset), flags: 0),
                ]
            )
            childCursor += writeSegment64(
                named: "__LINKEDIT",
                at: childCursor,
                virtualMemoryAddress: linkEditAddress,
                virtualMemorySize: linkEditFileSize,
                fileOffset: linkEditFileOffset,
                fileSize: linkEditFileSize,
                protection: 1
            )

            write(UInt32(0xFEED_FACF), at: entryOffset + 0)
            write(UInt32(0x0100_000C), at: entryOffset + 4)
            write(UInt32(0xC000_0002), at: entryOffset + 8)
            write(fileType, at: entryOffset + 12)
            write(UInt32(4), at: entryOffset + 16)
            write(UInt32(childCursor - (entryOffset + 32)), at: entryOffset + 20)
        }

        writeChild(
            at: Int(kernelTextFileOffset),
            fileType: 0x2,
            textAddress: kernelTextAddress,
            textFileOffset: kernelTextFileOffset,
            textExecAddress: kernelTextExecAddress,
            textExecFileOffset: kernelTextExecFileOffset,
            dataConstSliceAddress: dataConstAddress,
            dataConstSliceFileOffset: dataConstFileOffset
        )
        writeChild(
            at: Int(driverTextFileOffset),
            fileType: 0xB,
            textAddress: driverTextAddress,
            textFileOffset: driverTextFileOffset,
            textExecAddress: driverTextExecAddress,
            textExecFileOffset: driverTextExecFileOffset,
            dataConstSliceAddress: dataConstAddress + 0x4000,
            dataConstSliceFileOffset: dataConstFileOffset + 0x4000
        )

        return Data(bytes)
    }

    @Test func imageAddressSpaceLocatorAndSlotResolverHandleKernelFileset() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilesetAddressResolution-\(UUID().uuidString)")
        try Self.makeSyntheticKernelFileset().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let fileset = try MachOFile(url: url)
        let locator = try #require(FilesetImageLocator(filesetOf: fileset))
        #expect(locator.bundleIdentifiers == ["com.apple.kernel", "com.apple.driver.Example"])

        let kernel = try #require(locator.image(forBundleIdentifier: "com.apple.kernel"))
        let driver = try #require(locator.image(forBundleIdentifier: "com.apple.driver.Example"))

        // ImageAddressSpace separates __TEXT_EXEC executable code from __TEXT,__cstring data
        // and converts bit-63 symbol values without rejecting them.
        let kernelSpace = ImageAddressSpace(of: kernel)
        #expect(kernelSpace.isExecutableAddress(Self.kernelTextExecAddress + 0x200))
        #expect(!kernelSpace.isExecutableAddress(Self.kernelTextAddress + 0x1000))
        #expect(!kernelSpace.isExecutableAddress(Self.dataConstAddress + 0x10))

        let highHalfSymbolValue = Int(bitPattern: UInt(Self.kernelTextExecAddress + 0x200))
        #expect(kernelSpace.address(forSymbolValue: highHalfSymbolValue) == Self.kernelTextExecAddress + 0x200)
        let outOfImageAbsoluteValue = Int(bitPattern: UInt(0x8000_0000_0000_1234))
        #expect(kernelSpace.address(forSymbolValue: outOfImageAbsoluteValue) == nil)

        // FilesetImageLocator resolves cross-image code and data addresses and code membership.
        #expect(locator.bundleIdentifier(containing: Self.kernelTextExecAddress + 0x200) == "com.apple.kernel")
        #expect(locator.bundleIdentifier(containing: Self.driverSlotAddress) == "com.apple.driver.Example")
        #expect(locator.image(containing: Self.driverSlotAddress)?.imagePath == "com.apple.driver.Example")
        #expect(locator.isCode(Self.kernelTextExecAddress + 0x200))
        #expect(locator.isCode(Self.driverTextExecAddress + 0x40))
        #expect(!locator.isCode(Self.kernelTextAddress + 0x1000))
        #expect(!locator.isCode(Self.driverSlotAddress))

        // SlotResolver decodes a fileset child's pointer slot relative to the outer fileset base.
        let driverSlots = SlotResolver(machO: driver)
        #expect(driverSlots.rebaseTarget(ofSlotAt: Self.driverSlotAddress) == Self.kernelTextExecAddress + 0x200)
        #expect(driverSlots.content(ofSlotAt: Self.driverSlotAddress) == .address(Self.kernelTextExecAddress + 0x200))
    }

    @Test func imageAddressSpaceResolvesZeroFillBSSTailWithoutFollowingSegmentCollision() throws {
        // Reproduces standalone kernel layout where __DATA has vmsize > filesize and
        // __LINKINFO starts immediately at __DATA.fileoff + __DATA.filesize.
        let textAddress: UInt64 = 0xFFFF_FE00_0700_0000
        let dataAddress: UInt64 = 0xFFFF_FE00_0700_4000
        let linkInfoAddress: UInt64 = 0xFFFF_FE00_0700_8000
        var bytes = [UInt8](repeating: 0, count: 0x6000)

        func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + index] = byte
                }
            }
        }
        func writeString(_ string: String, at offset: Int) {
            for (index, byte) in string.utf8.enumerated() {
                bytes[offset + index] = byte
            }
        }
        func writeSegment64(
            named name: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32
        ) {
            write(UInt32(0x19), at: offset)
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
        }

        writeSegment64(named: "__TEXT", at: 32, virtualMemoryAddress: textAddress, virtualMemorySize: 0x4000, fileOffset: 0, fileSize: 0x4000, protection: 5)
        writeSegment64(named: "__DATA", at: 104, virtualMemoryAddress: dataAddress, virtualMemorySize: 0x4000, fileOffset: 0x4000, fileSize: 0x1000, protection: 3)
        writeSegment64(named: "__LINKINFO", at: 176, virtualMemoryAddress: linkInfoAddress, virtualMemorySize: 0x1000, fileOffset: 0x5000, fileSize: 0x1000, protection: 1)

        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0xC000_0002), at: 8)
        write(UInt32(0x2), at: 12)
        write(UInt32(3), at: 16)
        write(UInt32(216), at: 20)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAddressSpaceBSS-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let kernel = try MachOFile(url: url)
        let addressSpace = ImageAddressSpace(of: kernel)

        let bssAddress = dataAddress + 0x1200 // in __DATA zerofill tail (delta 0x1200 >= filesize 0x1000)
        let bssRawOffset = Int(bitPattern: UInt(bssAddress))
        #expect(addressSpace.address(forOffset: bssRawOffset) == bssAddress)
        #expect(kernel.address(forOffset: bssRawOffset) == bssAddress)
        // Meanwhile file offset 0x5200 maps cleanly to __LINKINFO + 0x200.
        #expect(addressSpace.address(forOffset: 0x5200) == linkInfoAddress + 0x200)
        #expect(kernel.address(forOffset: 0x5200) == linkInfoAddress + 0x200)
        // Out-of-segment negative offsets still return nil in ImageAddressSpace.
        #expect(addressSpace.address(forOffset: -16) == nil)
    }

    @Test func pageZeroExecutableDoesNotMatchZeroFillBSSFallback() throws {
        // Reproduces a normal 64-bit userland executable with __PAGEZERO
        // (vmaddr = 0, vmsize = 4 GiB, filesize = 0) followed by __TEXT at 0x100000000.
        var bytes = [UInt8](repeating: 0, count: 0x4000)
        func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + index] = byte
                }
            }
        }
        func writeString(_ string: String, at offset: Int) {
            for (index, byte) in string.utf8.enumerated() {
                bytes[offset + index] = byte
            }
        }
        func writeSegment64(
            named name: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32
        ) {
            write(UInt32(0x19), at: offset)
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
        }

        writeSegment64(named: "__PAGEZERO", at: 32, virtualMemoryAddress: 0, virtualMemorySize: 0x1_0000_0000, fileOffset: 0, fileSize: 0, protection: 0)
        writeSegment64(named: "__TEXT", at: 104, virtualMemoryAddress: 0x1_0000_0000, virtualMemorySize: 0x4000, fileOffset: 0, fileSize: 0x4000, protection: 5)
        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0x0000_0000), at: 8)
        write(UInt32(0x2), at: 12)
        write(UInt32(2), at: 16)
        write(UInt32(144), at: 20)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAddressSpacePageZero-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let executable = try MachOFile(url: url)
        let addressSpace = ImageAddressSpace(of: executable)
        // Offset 0x20000 lies past __TEXT's fileSize and inside __PAGEZERO's VM range:
        // ImageAddressSpace must still return nil, and MachORepresentableWithCache must
        // fall through to preferredLoadAddress + offset (0x100020000), never 0x20000.
        #expect(addressSpace.address(forOffset: 0x20000) == nil)
        #expect(executable.address(forOffset: 0x20000) == 0x1_0002_0000)
    }
}
