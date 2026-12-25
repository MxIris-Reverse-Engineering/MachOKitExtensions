import Foundation
import Testing
import MachOKit
@testable import MachOKitExtensions
@_spi(Internals) @testable import MachOSymbols

@Suite("KernelAddressSymbolTests")
struct KernelAddressSymbolTests {
    private static let outerTextAddress: UInt64 = 0xFFFF_FE00_0700_4000
    private static let kernelTextAddress: UInt64 = 0xFFFF_FE00_0700_8000
    private static let kernelTextFileOffset: UInt64 = 0x4000
    private static let driverTextAddress: UInt64 = 0xFFFF_FE00_0700_C000
    private static let driverTextFileOffset: UInt64 = 0x8000

    private static let dataConstAddress: UInt64 = 0xFFFF_FE00_0701_0000
    private static let dataConstFileOffset: UInt64 = 0xC000
    private static let dataConstSize: UInt64 = 0x8000

    private static let dataAddress: UInt64 = 0xFFFF_FE00_0702_0000
    private static let dataFileOffset: UInt64 = 0x14000
    private static let dataFileSize: UInt64 = 0x4000
    private static let dataVirtualMemorySize: UInt64 = 0x8000

    private static let linkEditAddress: UInt64 = 0xFFFF_FE00_0703_0000
    private static let linkEditFileOffset: UInt64 = 0x18000
    private static let linkEditFileSize: UInt64 = 0x1000

    private static let kernelRebaseSlotOffset: UInt64 = 0xC010
    private static let driverRebaseSlotOffset: UInt64 = 0x10018
    private static let kernelRebaseTargetOffset: UInt64 = 0x4200
    private static let driverRebaseTargetOffset: UInt64 = 0x8400

    private static let kernelVirtualTableAddress: UInt64 = dataConstAddress + 0x10
    private static let kernelMetaClassBSSAddress: UInt64 = dataAddress + 0x5020
    private static let driverMetaClassAddress: UInt64 = dataConstAddress + 0x4018

    private static let kernelBundleIdentifier = "com.apple.kernel"
    private static let driverBundleIdentifier = "com.apple.driver.SyntheticDriver"

    private static func makeKernelCacheRebaseWord(
        target: UInt64,
        next: UInt64 = 0
    ) -> UInt64 {
        (target & 0x3FFF_FFFF) | ((next & 0xFFF) << 51)
    }

    private static func makeSyntheticFileset(
        outerUUID: UUID,
        kernelUUID: UUID,
        driverUUID: UUID
    ) -> Data {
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

        func writeUUIDCommand(_ uuid: UUID, at offset: Int) {
            write(UInt32(0x1B), at: offset) // LC_UUID
            write(UInt32(24), at: offset + 4)
            withUnsafeBytes(of: uuid.uuid) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + 8 + index] = byte
                }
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
            write(UInt32(0x19), at: offset) // LC_SEGMENT_64
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
            write(UInt32(0), at: offset + 64)
        }

        func writeFilesetEntry(
            identifier: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            fileOffset: UInt64
        ) -> Int {
            let stringByteCount = identifier.utf8.count + 1
            let rawCommandSize = 32 + stringByteCount
            let alignedCommandSize = (rawCommandSize + 7) & ~7
            write(UInt32(0x8000_0035), at: offset) // LC_FILESET_ENTRY
            write(UInt32(alignedCommandSize), at: offset + 4)
            write(virtualMemoryAddress, at: offset + 8)
            write(fileOffset, at: offset + 16)
            write(UInt32(32), at: offset + 24)
            write(UInt32(0), at: offset + 28)
            writeString(identifier, at: offset + 32)
            return alignedCommandSize
        }

        let kernelSymbolTableOffset = Int(linkEditFileOffset)
        let driverSymbolTableOffset = Int(linkEditFileOffset) + 32
        let stringTableOffset = Int(linkEditFileOffset) + 0x60
        let fixupsOffset = Int(linkEditFileOffset) + 0x160

        let kernelVirtualTableSymbolName = "__ZTV8OSObject"
        let kernelMetaClassSymbolName = "__ZN8OSObject10gMetaClassE"
        let driverMetaClassSymbolName = "__ZN15SyntheticDriver10gMetaClassE"

        let kernelVirtualTableStringIndex = 1
        let kernelMetaClassStringIndex = kernelVirtualTableStringIndex + kernelVirtualTableSymbolName.utf8.count + 1
        let driverMetaClassStringIndex = kernelMetaClassStringIndex + kernelMetaClassSymbolName.utf8.count + 1
        writeString(kernelVirtualTableSymbolName, at: stringTableOffset + kernelVirtualTableStringIndex)
        writeString(kernelMetaClassSymbolName, at: stringTableOffset + kernelMetaClassStringIndex)
        writeString(driverMetaClassSymbolName, at: stringTableOffset + driverMetaClassStringIndex)
        let stringTableSize = driverMetaClassStringIndex + driverMetaClassSymbolName.utf8.count + 1

        // kernel nlist_64[0]: __ZTV8OSObject in __DATA_CONST
        write(UInt32(kernelVirtualTableStringIndex), at: kernelSymbolTableOffset)
        write(UInt8(0x0F), at: kernelSymbolTableOffset + 4) // N_SECT | N_EXT
        write(UInt8(1), at: kernelSymbolTableOffset + 5)
        write(kernelVirtualTableAddress, at: kernelSymbolTableOffset + 8)

        // kernel nlist_64[1]: __ZN8OSObject10gMetaClassE in __DATA zero-fill BSS tail
        write(UInt32(kernelMetaClassStringIndex), at: kernelSymbolTableOffset + 16)
        write(UInt8(0x0F), at: kernelSymbolTableOffset + 20)
        write(UInt8(2), at: kernelSymbolTableOffset + 21)
        write(kernelMetaClassBSSAddress, at: kernelSymbolTableOffset + 24)

        // driver nlist_64[0]: __ZN15SyntheticDriver10gMetaClassE in __DATA_CONST
        write(UInt32(driverMetaClassStringIndex), at: driverSymbolTableOffset)
        write(UInt8(0x0F), at: driverSymbolTableOffset + 4)
        write(UInt8(1), at: driverSymbolTableOffset + 5)
        write(driverMetaClassAddress, at: driverSymbolTableOffset + 8)

        // Chained fixups payload at fixupsOffset
        write(UInt32(0), at: fixupsOffset + 0)
        write(UInt32(32), at: fixupsOffset + 4)
        write(UInt32(128), at: fixupsOffset + 8)
        write(UInt32(128), at: fixupsOffset + 12)
        write(UInt32(0), at: fixupsOffset + 16)
        write(UInt32(1), at: fixupsOffset + 20)
        write(UInt32(0), at: fixupsOffset + 24)

        let startsInImageOffset = fixupsOffset + 32
        write(UInt32(4), at: startsInImageOffset + 0) // __TEXT, __DATA_CONST, __DATA, __LINKEDIT
        write(UInt32(0), at: startsInImageOffset + 4)
        write(UInt32(24), at: startsInImageOffset + 8)
        write(UInt32(0), at: startsInImageOffset + 12)
        write(UInt32(0), at: startsInImageOffset + 16)

        let segmentStartsOffset = startsInImageOffset + 24
        write(UInt32(26), at: segmentStartsOffset + 0)
        write(UInt16(0x4000), at: segmentStartsOffset + 4)
        write(UInt16(8), at: segmentStartsOffset + 6) // DYLD_CHAINED_PTR_64_KERNEL_CACHE
        write(dataConstFileOffset, at: segmentStartsOffset + 8)
        write(UInt32(0), at: segmentStartsOffset + 16)
        write(UInt16(2), at: segmentStartsOffset + 20)
        write(UInt16(0x10), at: segmentStartsOffset + 22)
        write(UInt16(0x18), at: segmentStartsOffset + 24)

        write(makeKernelCacheRebaseWord(target: kernelRebaseTargetOffset), at: Int(kernelRebaseSlotOffset))
        write(makeKernelCacheRebaseWord(target: driverRebaseTargetOffset), at: Int(driverRebaseSlotOffset))

        // Outer MH_FILESET load commands
        var cursor = 32
        writeSegment64(
            named: "__TEXT",
            at: cursor,
            virtualMemoryAddress: outerTextAddress,
            virtualMemorySize: 0xC000,
            fileOffset: 0,
            fileSize: 0xC000,
            protection: 5
        )
        cursor += 72
        writeSegment64(
            named: "__DATA_CONST",
            at: cursor,
            virtualMemoryAddress: dataConstAddress,
            virtualMemorySize: dataConstSize,
            fileOffset: dataConstFileOffset,
            fileSize: dataConstSize,
            protection: 3
        )
        cursor += 72
        writeSegment64(
            named: "__DATA",
            at: cursor,
            virtualMemoryAddress: dataAddress,
            virtualMemorySize: dataVirtualMemorySize,
            fileOffset: dataFileOffset,
            fileSize: dataFileSize,
            protection: 3
        )
        cursor += 72
        writeSegment64(
            named: "__LINKEDIT",
            at: cursor,
            virtualMemoryAddress: linkEditAddress,
            virtualMemorySize: linkEditFileSize,
            fileOffset: linkEditFileOffset,
            fileSize: linkEditFileSize,
            protection: 1
        )
        cursor += 72
        writeUUIDCommand(outerUUID, at: cursor)
        cursor += 24
        write(UInt32(0x8000_0034), at: cursor) // LC_DYLD_CHAINED_FIXUPS
        write(UInt32(16), at: cursor + 4)
        write(UInt32(fixupsOffset), at: cursor + 8)
        write(UInt32(160), at: cursor + 12)
        cursor += 16
        cursor += writeFilesetEntry(
            identifier: kernelBundleIdentifier,
            at: cursor,
            virtualMemoryAddress: kernelTextAddress,
            fileOffset: kernelTextFileOffset
        )
        cursor += writeFilesetEntry(
            identifier: driverBundleIdentifier,
            at: cursor,
            virtualMemoryAddress: driverTextAddress,
            fileOffset: driverTextFileOffset
        )

        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0xC000_0002), at: 8)
        write(UInt32(0xC), at: 12) // MH_FILESET
        write(UInt32(8), at: 16)
        write(UInt32(cursor - 32), at: 20)

        func writeChildMachO(
            at entryOffset: Int,
            fileType: UInt32,
            uuid: UUID,
            textAddress: UInt64,
            textFileOffset: UInt64,
            dataConstSliceAddress: UInt64,
            dataConstSliceFileOffset: UInt64,
            includeDataSegment: Bool,
            symbolTableOffset: Int,
            symbolCount: UInt32
        ) {
            var childCursor = entryOffset + 32
            var commandCount: UInt32 = 0
            writeSegment64(
                named: "__TEXT",
                at: childCursor,
                virtualMemoryAddress: textAddress,
                virtualMemorySize: 0x4000,
                fileOffset: textFileOffset,
                fileSize: 0x4000,
                protection: 5
            )
            childCursor += 72
            commandCount += 1
            writeSegment64(
                named: "__DATA_CONST",
                at: childCursor,
                virtualMemoryAddress: dataConstSliceAddress,
                virtualMemorySize: 0x4000,
                fileOffset: dataConstSliceFileOffset,
                fileSize: 0x4000,
                protection: 3
            )
            childCursor += 72
            commandCount += 1
            if includeDataSegment {
                writeSegment64(
                    named: "__DATA",
                    at: childCursor,
                    virtualMemoryAddress: dataAddress,
                    virtualMemorySize: dataVirtualMemorySize,
                    fileOffset: dataFileOffset,
                    fileSize: dataFileSize,
                    protection: 3
                )
                childCursor += 72
                commandCount += 1
            }
            writeSegment64(
                named: "__LINKEDIT",
                at: childCursor,
                virtualMemoryAddress: linkEditAddress,
                virtualMemorySize: linkEditFileSize,
                fileOffset: linkEditFileOffset,
                fileSize: linkEditFileSize,
                protection: 1
            )
            childCursor += 72
            commandCount += 1
            writeUUIDCommand(uuid, at: childCursor)
            childCursor += 24
            commandCount += 1
            write(UInt32(0x2), at: childCursor) // LC_SYMTAB
            write(UInt32(24), at: childCursor + 4)
            write(UInt32(symbolTableOffset), at: childCursor + 8)
            write(symbolCount, at: childCursor + 12)
            write(UInt32(stringTableOffset), at: childCursor + 16)
            write(UInt32(stringTableSize), at: childCursor + 20)
            childCursor += 24
            commandCount += 1

            write(UInt32(0xFEED_FACF), at: entryOffset + 0)
            write(UInt32(0x0100_000C), at: entryOffset + 4)
            write(UInt32(0xC000_0002), at: entryOffset + 8)
            write(fileType, at: entryOffset + 12)
            write(commandCount, at: entryOffset + 16)
            write(UInt32(childCursor - (entryOffset + 32)), at: entryOffset + 20)
        }

        writeChildMachO(
            at: Int(kernelTextFileOffset),
            fileType: 0x2,
            uuid: kernelUUID,
            textAddress: kernelTextAddress,
            textFileOffset: kernelTextFileOffset,
            dataConstSliceAddress: dataConstAddress,
            dataConstSliceFileOffset: dataConstFileOffset,
            includeDataSegment: true,
            symbolTableOffset: kernelSymbolTableOffset,
            symbolCount: 2
        )
        writeChildMachO(
            at: Int(driverTextFileOffset),
            fileType: 0xB,
            uuid: driverUUID,
            textAddress: driverTextAddress,
            textFileOffset: driverTextFileOffset,
            dataConstSliceAddress: dataConstAddress + 0x4000,
            dataConstSliceFileOffset: dataConstFileOffset + 0x4000,
            includeDataSegment: false,
            symbolTableOffset: driverSymbolTableOffset,
            symbolCount: 1
        )

        return Data(bytes)
    }

    private func writeTemporaryFileset(
        outerUUID: UUID = UUID(),
        kernelUUID: UUID = UUID(),
        driverUUID: UUID = UUID()
    ) throws -> (url: URL, fileset: MachOFile) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("KernelAddressSymbolTests-\(UUID().uuidString)")
        try Self.makeSyntheticFileset(
            outerUUID: outerUUID,
            kernelUUID: kernelUUID,
            driverUUID: driverUUID
        ).write(to: url)
        return (url, try MachOFile(url: url))
    }

    @Test func filesetImagesReceiveDistinctTargetIdentifiersAcrossBuilds() throws {
        let sharedKernelUUID = UUID()
        let firstOuterUUID = UUID()
        let secondOuterUUID = UUID()

        let first = try writeTemporaryFileset(outerUUID: firstOuterUUID, kernelUUID: sharedKernelUUID)
        defer { try? FileManager.default.removeItem(at: first.url) }
        let second = try writeTemporaryFileset(outerUUID: secondOuterUUID, kernelUUID: sharedKernelUUID)
        defer { try? FileManager.default.removeItem(at: second.url) }

        let firstChildren = try first.fileset.filesetMachOFiles()
        let secondChildren = try second.fileset.filesetMachOFiles()
        let firstKernel = try #require(firstChildren.first)
        let firstDriver = try #require(firstChildren.last)
        let secondKernel = try #require(secondChildren.first)

        #expect(firstKernel.identifier == .filesetImage(
            path: Self.kernelBundleIdentifier,
            uuid: sharedKernelUUID,
            filesetUUID: firstOuterUUID
        ))
        #expect(firstKernel.identifier != firstDriver.identifier)
        #expect(firstKernel.identifier != secondKernel.identifier)
    }

    @Test func filesetImagesWithoutOuterUUIDDoNotCollideAcrossDistinctFiles() throws {
        // Strip the LC_UUID commands by crafting two minimal filesets without LC_UUID
        // at distinct temporary URLs and verify their identifiers differ.
        let firstURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("KernelNoUUID-A-\(UUID().uuidString)")
        let secondURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("KernelNoUUID-B-\(UUID().uuidString)")
        let rawBytes = Self.makeMinimalUUIDlessFileset()
        try rawBytes.write(to: firstURL)
        try rawBytes.write(to: secondURL)
        defer {
            try? FileManager.default.removeItem(at: firstURL)
            try? FileManager.default.removeItem(at: secondURL)
        }

        let firstKernel = try #require(try MachOFile(url: firstURL).filesetMachOFiles().first)
        let secondKernel = try #require(try MachOFile(url: secondURL).filesetMachOFiles().first)
        #expect(firstKernel.identifier != secondKernel.identifier)
    }

    private static func makeMinimalUUIDlessFileset() -> Data {
        var bytes = [UInt8](repeating: 0, count: 0x8000)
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
        func writeSegment64(named name: String, at offset: Int, virtualMemoryAddress: UInt64, virtualMemorySize: UInt64, fileOffset: UInt64, fileSize: UInt64) {
            write(UInt32(0x19), at: offset)
            write(UInt32(72), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(Int32(5), at: offset + 56)
            write(Int32(5), at: offset + 60)
        }
        writeSegment64(named: "__TEXT", at: 32, virtualMemoryAddress: outerTextAddress, virtualMemorySize: 0x8000, fileOffset: 0, fileSize: 0x8000)
        let entrySize = (32 + kernelBundleIdentifier.utf8.count + 1 + 7) & ~7
        write(UInt32(0x8000_0035), at: 104)
        write(UInt32(entrySize), at: 108)
        write(kernelTextAddress, at: 112)
        write(kernelTextFileOffset, at: 120)
        write(UInt32(32), at: 128)
        writeString(kernelBundleIdentifier, at: 136)
        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0xC000_0002), at: 8)
        write(UInt32(0xC), at: 12)
        write(UInt32(2), at: 16)
        write(UInt32(72 + entrySize), at: 20)

        let childOffset = Int(kernelTextFileOffset)
        writeSegment64(named: "__TEXT", at: childOffset + 32, virtualMemoryAddress: kernelTextAddress, virtualMemorySize: 0x4000, fileOffset: kernelTextFileOffset, fileSize: 0x4000)
        write(UInt32(0xFEED_FACF), at: childOffset)
        write(UInt32(0x0100_000C), at: childOffset + 4)
        write(UInt32(0xC000_0002), at: childOffset + 8)
        write(UInt32(0x2), at: childOffset + 12)
        write(UInt32(1), at: childOffset + 16)
        write(UInt32(72), at: childOffset + 20)
        return Data(bytes)
    }

    @Test func highHalfAddressesAndSymbolsRoundTripThroughSegmentsAndBSS() throws {
        let temporary = try writeTemporaryFileset()
        defer { try? FileManager.default.removeItem(at: temporary.url) }

        let children = try temporary.fileset.filesetMachOFiles()
        let kernel = try #require(children.first)
        let driver = try #require(children.last)

        // stripPointerTags preserves high-half kernel addresses (bit 55 set).
        #expect(kernel.stripPointerTags(of: Self.kernelVirtualTableAddress) == Self.kernelVirtualTableAddress)
        let signedKernelAddress = Self.kernelVirtualTableAddress & 0x00FF_FFFF_FFFF_FFFF
        #expect(kernel.stripPointerTags(of: signedKernelAddress) == Self.kernelVirtualTableAddress)

        // address(forOffset:) maps non-contiguous __TEXT, __DATA_CONST and __DATA BSS tail back to high-half addresses.
        #expect(kernel.address(forOffset: Int(Self.kernelTextFileOffset + 0x10)) == Self.kernelTextAddress + 0x10)
        #expect(kernel.address(forOffset: Int(Self.dataConstFileOffset + 0x10)) == Self.kernelVirtualTableAddress)
        let rawBSSSymbolValue = Int(bitPattern: UInt(Self.kernelMetaClassBSSAddress))
        #expect(kernel.address(forOffset: rawBSSSymbolValue) == Self.kernelMetaClassBSSAddress)

        // A BSS symbol whose naive `dataFileOffset + delta` would overlap __LINKEDIT
        // (`dataFileOffset + dataFileSize == linkEditFileOffset`) still resolves to its
        // exact __DATA BSS virtual address rather than being shadowed by __LINKEDIT.
        let linkEditShadowingBSSAddress = Self.dataAddress + Self.dataFileSize + 0x20
        let rawShadowingBSSValue = Int(bitPattern: UInt(linkEditShadowingBSSAddress))
        let converter = SymbolValueOffsetConverter(for: kernel)
        #expect(converter.offset(forSymbolValue: rawShadowingBSSValue) == rawShadowingBSSValue)
        #expect(kernel.address(forOffset: rawShadowingBSSValue) == linkEditShadowingBSSAddress)
        #expect(kernel.address(forOffset: Int(Self.linkEditFileOffset + 0x20)) == Self.linkEditAddress + 0x20)

        // SymbolValueOffsetConverter maps bit-63 kernel values and keeps out-of-segment constants unchanged.
        let rawVirtualTableSymbolValue = Int(bitPattern: UInt(Self.kernelVirtualTableAddress))
        let absoluteConstantValue = Int(bitPattern: UInt(0x8000_0000_0000_1234))
        #expect(converter.offset(forSymbolValue: rawVirtualTableSymbolValue) == Int(Self.dataConstFileOffset + 0x10))
        #expect(converter.offset(forSymbolValue: rawBSSSymbolValue) == rawBSSSymbolValue)
        #expect(converter.offset(forSymbolValue: absoluteConstantValue) == absoluteConstantValue)

        // SymbolIndexStore indexes high-half C++ symbols in each child without collision.
        let store = SymbolIndexStore(languageRegistry: SymbolLanguageRegistry())
        #expect(store.offset(ofSymbolNamed: "__ZTV8OSObject", in: kernel) == Int(Self.dataConstFileOffset + 0x10))
        #expect(store.offset(ofSymbolNamed: "__ZN8OSObject10gMetaClassE", in: kernel) == rawBSSSymbolValue)
        #expect(store.offset(ofSymbolNamed: "__ZN15SyntheticDriver10gMetaClassE", in: driver) == Int(Self.dataConstFileOffset + 0x4018))
        #expect(store.offset(ofSymbolNamed: "__ZN15SyntheticDriver10gMetaClassE", in: kernel) == nil)
    }

    @Test func filesetChildRebaseDelegationMatchesOuterFixupsWithoutExpandingFullMap() throws {
        let temporary = try writeTemporaryFileset()
        defer { try? FileManager.default.removeItem(at: temporary.url) }

        let children = try temporary.fileset.filesetMachOFiles()
        let kernel = try #require(children.first)
        let driver = try #require(children.last)

        // Child and outer MH_FILESET rebase/bind queries must all stay on single-page paths
        // without materializing `fixupPointersByOffset`.
        #expect(temporary.fileset.resolveRebase(fileOffset: Int(Self.kernelRebaseSlotOffset)) == Self.kernelRebaseTargetOffset)
        #expect(temporary.fileset.cached.resolveRebase(at: Self.kernelRebaseSlotOffset) == Self.kernelRebaseTargetOffset)
        #expect(temporary.fileset.cached.resolveOptionalRebase(at: Self.kernelRebaseSlotOffset) == Self.kernelRebaseTargetOffset)
        #expect(temporary.fileset.resolveBind(fileOffset: Int(Self.kernelRebaseSlotOffset)) == nil)
        #expect(temporary.fileset.resolveSelfBind(fileOffset: Int(Self.kernelRebaseSlotOffset)) == nil)
        #expect(!temporary.fileset.isBind(fileOffset: Int(Self.kernelRebaseSlotOffset)))
        #expect(temporary.fileset.cached.resolveBind(at: Self.kernelRebaseSlotOffset) == nil)

        #expect(kernel.resolveRebase(fileOffset: Int(Self.kernelRebaseSlotOffset)) == Self.kernelRebaseTargetOffset)
        #expect(driver.resolveRebase(fileOffset: Int(Self.driverRebaseSlotOffset)) == Self.driverRebaseTargetOffset)
        #expect(kernel.cached.resolveRebase(at: Self.kernelRebaseSlotOffset) == Self.kernelRebaseTargetOffset)
        #expect(driver.cached.resolveOptionalRebase(at: Self.driverRebaseSlotOffset) == Self.driverRebaseTargetOffset)
        #expect(kernel.resolveRebase(fileOffset: Int(Self.kernelRebaseSlotOffset + 8)) == nil)

        // The target's address counts from the outer file's `__TEXT`, not the
        // child's.
        #expect(kernel.resolveRebasedPointer(fileOffset: Int(Self.kernelRebaseSlotOffset)) == Self.outerTextAddress + Self.kernelRebaseTargetOffset)
        #expect(driver.resolveRebasedPointer(fileOffset: Int(Self.driverRebaseSlotOffset)) == Self.outerTextAddress + Self.driverRebaseTargetOffset)

        // Verify the outer fileset never expanded its full fixup map.
        #expect(!temporary.fileset.cached.storage.hasComputedFixupPointersByOffset)

        // Bit-47 PAC zeroing inside a high-half address with top 16 bits == 0xFFFF is restored.
        #expect(kernel.stripPointerTags(of: 0xFFFF_7E00_0701_0010) == Self.kernelVirtualTableAddress)
    }

    @Test func filesetExportTrieOffsetsConvertThroughChildSegmentMapping() throws {
        // Build a synthetic fileset where `com.apple.kernel` carries LC_DYLD_EXPORTS_TRIE
        // exporting `_kernel_exported_func` at offset 0x100 from __TEXT (vmaddr kernelTextAddress + 0x100 -> fileOffset kernelTextFileOffset + 0x100).
        let outerUUID = UUID()
        var bytes = Array(Self.makeSyntheticFileset(outerUUID: outerUUID, kernelUUID: UUID(), driverUUID: UUID()))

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

        // Minimal export trie at linkEditFileOffset + 0x300:
        // Root node (offset 0): terminalSize=0, childCount=1, edge "_kernel_exported_func\0", childNodeOffset=26 (ULEB)
        // Child node (offset 26): terminalSize=3, flags=0, symbolOffset=0x100 (ULEB: 0x80, 0x02), childCount=0
        let trieOffset = Int(Self.linkEditFileOffset) + 0x300
        let symbolName = "_kernel_exported_func"
        var trieBytes: [UInt8] = [0, 1]
        trieBytes.append(contentsOf: symbolName.utf8)
        trieBytes.append(0)
        let childNodeOffset = trieBytes.count + 1
        trieBytes.append(UInt8(childNodeOffset))
        // Child node: terminalSize = 3 bytes (flags 0x00 + ULEB128 0x100 = [0x80, 0x02]), childCount = 0
        trieBytes.append(contentsOf: [3, 0, 0x80, 0x02, 0])
        for (index, byte) in trieBytes.enumerated() {
            bytes[trieOffset + index] = byte
        }

        // Append LC_DYLD_EXPORTS_TRIE (0x80000033, 16 bytes) to com.apple.kernel's load commands.
        let kernelHeaderOffset = Int(Self.kernelTextFileOffset)
        let existingCommandCount = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: kernelHeaderOffset + 16, as: UInt32.self) }
        let existingSizeOfCommands = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: kernelHeaderOffset + 20, as: UInt32.self) }
        let appendOffset = kernelHeaderOffset + 32 + Int(existingSizeOfCommands)
        write(UInt32(0x8000_0033), at: appendOffset)
        write(UInt32(16), at: appendOffset + 4)
        write(UInt32(trieOffset), at: appendOffset + 8)
        write(UInt32(trieBytes.count), at: appendOffset + 12)
        write(existingCommandCount + 1, at: kernelHeaderOffset + 16)
        write(existingSizeOfCommands + 16, at: kernelHeaderOffset + 20)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilesetExportTrie-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let fileset = try MachOFile(url: url)
        let kernel = try #require(try fileset.filesetMachOFiles().first)
        let store = SymbolIndexStore(languageRegistry: SymbolLanguageRegistry())
        #expect(store.offset(ofSymbolNamed: symbolName, in: kernel) == Int(Self.kernelTextFileOffset + 0x100))
        #expect(store.isExported(name: symbolName, in: kernel) == true)
    }
}
