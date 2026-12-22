import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOReading
import MachOFixtureSupport

/// Synthetic Mach-O tests covering:
/// 1. `MachOContext.advanceAddress(_:by:)` cross-segment translation across
///    zerofill BSS gaps (64-bit, 32-bit, fat slice, high-half addresses,
///    forward/backward directions, direct & indirect chained-fixup pointers,
///    and `MachOReaderWrapper` transparency).
/// 2. Unchanged direct arithmetic for same-segment offsets, zerofill/unmapped
///    fallbacks, overflowing deltas, `MachOImage`, fileset children, and dyld
///    shared cache images.
/// 3. `MachORepresentableWithCache.stripPointerTags(of:)` generalized
///    `highHalfCanonicalMask` (22-bit, macOS 17-bit, iOS 25-bit, 16/24-bit,
///    mixed segment ordering, and low-half userland).
@Suite("Cross-segment relative pointer resolution and high-half canonical mask")
struct CrossSegmentRelativePointerTests {
    // MARK: - Synthetic 64-bit Layout Constants

    private static let defaultTextVirtualAddress: UInt64 = 0x0000_0000_07FF_C000
    private static let textSize: UInt64 = 0x4000

    private static let dataFileOffset: UInt64 = 0x4000
    private static let dataFileSize: UInt64 = 0x4000
    private static let dataBSSGap: UInt64 = 0x4000
    private static let dataVirtualMemorySize: UInt64 = dataFileSize + dataBSSGap

    private static let pdataFileOffset: UInt64 = 0x8000
    private static let pdataSize: UInt64 = 0x4000

    private static let linkEditFileOffset: UInt64 = 0xC000
    private static let linkEditSize: UInt64 = 0x2000
    private static let fixupsPayloadOffset: UInt64 = 0xC400
    private static let fixupsPayloadSize: UInt64 = 0x100

    private static let textSameSegmentPointerOffset = 0x1000
    private static let textSameSegmentTargetOffset = 0x1040
    private static let textDirectPDATAPointerOffset = 0x1100
    private static let textDirectPDATAStringPointerOffset = 0x1104
    private static let textIndirectRebasePointerOffset = 0x1110
    private static let textIndirectBindPointerOffset = 0x1114
    private static let textIndirectPlainAddressPointerOffset = 0x1118
    private static let textRebasedTargetStringOffset = 0x1200
    private static let textPlainIndirectTargetOffset = 0x1240

    private static let dataValueOffset = 0x4080

    private static let pdataDirectValueOffset = 0x8120
    private static let pdataDirectStringOffset = 0x8140
    private static let pdataRebaseSlotOffset = 0x8200
    private static let pdataBindSlotOffset = 0x8208
    private static let pdataPlainAddressSlotOffset = 0x8220

    private static let linkEditDecoyValueOffset = 0xC120
    private static let linkEditDecoyStringOffset = 0xC140

    private static let expectedTextValue: UInt32 = 0x1122_3344
    private static let expectedDataValue: UInt32 = 0x3344_5566
    private static let expectedPDATAValue: UInt32 = 0xCAFE_BABE
    private static let expectedPlainIndirectValue: UInt32 = 0x5566_7788
    private static let decoyLinkEditValue: UInt32 = 0xDEAD_BEEF
    private static let expectedPDATAString = "pdata_string_target"
    private static let decoyLinkEditString = "linkedit_decoy"
    private static let expectedRebasedString = "rebased_indirect_target"
    private static let expectedBoundSymbolName = "_external_pdata_symbol"

    // MARK: - Byte-Level Fixture Builders

    private static func writeLittleEndian<IntegerValue: FixedWidthInteger>(
        _ value: IntegerValue,
        to bytes: inout [UInt8],
        at offset: Int
    ) {
        withUnsafeBytes(of: value.littleEndian) { rawBytes in
            for (index, byte) in rawBytes.enumerated() {
                bytes[offset + index] = byte
            }
        }
    }

    private static func writeNullTerminatedString(
        _ string: String,
        to bytes: inout [UInt8],
        at offset: Int
    ) {
        for (index, byte) in string.utf8.enumerated() {
            bytes[offset + index] = byte
        }
        bytes[offset + string.utf8.count] = 0
    }

    private static func writeFixedName(
        _ name: String,
        to bytes: inout [UInt8],
        at offset: Int
    ) {
        for (index, byte) in name.utf8.prefix(16).enumerated() {
            bytes[offset + index] = byte
        }
    }

    @discardableResult
    private static func writeSegment64(
        named name: String,
        to bytes: inout [UInt8],
        at offset: Int,
        virtualMemoryAddress: UInt64,
        virtualMemorySize: UInt64,
        fileOffset: UInt64,
        fileSize: UInt64,
        protection: Int32
    ) -> Int {
        let commandSize = 72
        writeLittleEndian(UInt32(0x19), to: &bytes, at: offset + 0) // LC_SEGMENT_64
        writeLittleEndian(UInt32(commandSize), to: &bytes, at: offset + 4)
        writeFixedName(name, to: &bytes, at: offset + 8)
        writeLittleEndian(virtualMemoryAddress, to: &bytes, at: offset + 24)
        writeLittleEndian(virtualMemorySize, to: &bytes, at: offset + 32)
        writeLittleEndian(fileOffset, to: &bytes, at: offset + 40)
        writeLittleEndian(fileSize, to: &bytes, at: offset + 48)
        writeLittleEndian(protection, to: &bytes, at: offset + 56)
        writeLittleEndian(protection, to: &bytes, at: offset + 60)
        writeLittleEndian(UInt32(0), to: &bytes, at: offset + 64)
        writeLittleEndian(UInt32(0), to: &bytes, at: offset + 68)
        return commandSize
    }

    @discardableResult
    private static func writeSegment32(
        named name: String,
        to bytes: inout [UInt8],
        at offset: Int,
        virtualMemoryAddress: UInt32,
        virtualMemorySize: UInt32,
        fileOffset: UInt32,
        fileSize: UInt32,
        protection: Int32
    ) -> Int {
        let commandSize = 56
        writeLittleEndian(UInt32(0x1), to: &bytes, at: offset + 0) // LC_SEGMENT
        writeLittleEndian(UInt32(commandSize), to: &bytes, at: offset + 4)
        writeFixedName(name, to: &bytes, at: offset + 8)
        writeLittleEndian(virtualMemoryAddress, to: &bytes, at: offset + 24)
        writeLittleEndian(virtualMemorySize, to: &bytes, at: offset + 28)
        writeLittleEndian(fileOffset, to: &bytes, at: offset + 32)
        writeLittleEndian(fileSize, to: &bytes, at: offset + 36)
        writeLittleEndian(protection, to: &bytes, at: offset + 40)
        writeLittleEndian(protection, to: &bytes, at: offset + 44)
        writeLittleEndian(UInt32(0), to: &bytes, at: offset + 48)
        writeLittleEndian(UInt32(0), to: &bytes, at: offset + 52)
        return commandSize
    }

    private static func makeArm64eUserland24RebaseWord(target: UInt64, next: UInt64) -> UInt64 {
        (target & 0x7FF_FFFF_FFFF) | ((next & 0x7FF) << 51)
    }

    private static func makeArm64eUserland24BindWord(ordinal: UInt64, next: UInt64) -> UInt64 {
        (ordinal & 0xFF_FFFF) | ((next & 0x7FF) << 51) | (UInt64(1) << 62)
    }

    private static func makeThreeSegment64BitFixture(
        textVirtualAddress: UInt64 = defaultTextVirtualAddress,
        dataVirtualAddressOverride: UInt64? = nil,
        headerFileType: UInt32 = 2, // MH_EXECUTE
        includePageZero: Bool = true,
        includePureZerofillBSSSegment: Bool = false,
        includeChainedFixups: Bool = true
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: Int(linkEditFileOffset + linkEditSize))

        let dataVirtualAddress = dataVirtualAddressOverride ?? (textVirtualAddress &+ textSize)
        let pureZerofillSize: UInt64 = includePureZerofillBSSSegment ? 0x4000 : 0
        let pdataVirtualAddress = dataVirtualAddress &+ dataVirtualMemorySize &+ pureZerofillSize
        let linkEditVirtualAddress = pdataVirtualAddress &+ pdataSize

        var commandCursor = 32
        var segmentCount = 0
        var commandCount: UInt32 = 0

        if includePageZero {
            commandCursor += writeSegment64(
                named: "__PAGEZERO",
                to: &bytes,
                at: commandCursor,
                virtualMemoryAddress: 0,
                virtualMemorySize: textVirtualAddress,
                fileOffset: 0,
                fileSize: 0,
                protection: 0
            )
            segmentCount += 1
            commandCount += 1
        }

        commandCursor += writeSegment64(
            named: "__TEXT",
            to: &bytes,
            at: commandCursor,
            virtualMemoryAddress: textVirtualAddress,
            virtualMemorySize: textSize,
            fileOffset: 0,
            fileSize: textSize,
            protection: 5
        )
        segmentCount += 1
        commandCount += 1

        commandCursor += writeSegment64(
            named: "__DATA",
            to: &bytes,
            at: commandCursor,
            virtualMemoryAddress: dataVirtualAddress,
            virtualMemorySize: dataVirtualMemorySize,
            fileOffset: dataFileOffset,
            fileSize: dataFileSize,
            protection: 3
        )
        segmentCount += 1
        commandCount += 1

        if includePureZerofillBSSSegment {
            commandCursor += writeSegment64(
                named: "__BSS",
                to: &bytes,
                at: commandCursor,
                virtualMemoryAddress: dataVirtualAddress &+ dataVirtualMemorySize,
                virtualMemorySize: pureZerofillSize,
                fileOffset: 0,
                fileSize: 0,
                protection: 3
            )
            segmentCount += 1
            commandCount += 1
        }

        let pdataSegmentIndex = segmentCount
        commandCursor += writeSegment64(
            named: "__PDATA",
            to: &bytes,
            at: commandCursor,
            virtualMemoryAddress: pdataVirtualAddress,
            virtualMemorySize: pdataSize,
            fileOffset: pdataFileOffset,
            fileSize: pdataSize,
            protection: 3
        )
        segmentCount += 1
        commandCount += 1

        commandCursor += writeSegment64(
            named: "__LINKEDIT",
            to: &bytes,
            at: commandCursor,
            virtualMemoryAddress: linkEditVirtualAddress,
            virtualMemorySize: linkEditSize,
            fileOffset: linkEditFileOffset,
            fileSize: linkEditSize,
            protection: 1
        )
        segmentCount += 1
        commandCount += 1

        if includeChainedFixups {
            writeLittleEndian(UInt32(0x8000_0034), to: &bytes, at: commandCursor + 0) // LC_DYLD_CHAINED_FIXUPS
            writeLittleEndian(UInt32(16), to: &bytes, at: commandCursor + 4)
            writeLittleEndian(UInt32(fixupsPayloadOffset), to: &bytes, at: commandCursor + 8)
            writeLittleEndian(UInt32(fixupsPayloadSize), to: &bytes, at: commandCursor + 12)
            commandCursor += 16
            commandCount += 1
        }

        // mach_header_64
        writeLittleEndian(UInt32(0xFEED_FACF), to: &bytes, at: 0) // MH_MAGIC_64
        writeLittleEndian(Int32(0x0100_000C), to: &bytes, at: 4) // CPU_TYPE_ARM64
        writeLittleEndian(Int32(0x0000_0002), to: &bytes, at: 8) // CPU_SUBTYPE_ARM64E
        writeLittleEndian(headerFileType, to: &bytes, at: 12)
        writeLittleEndian(commandCount, to: &bytes, at: 16)
        writeLittleEndian(UInt32(commandCursor - 32), to: &bytes, at: 20)
        writeLittleEndian(UInt32(0), to: &bytes, at: 24)
        writeLittleEndian(UInt32(0), to: &bytes, at: 28)

        // Signed 32-bit relative pointer fields in __TEXT
        let sameSegmentDelta = Int32(textSameSegmentTargetOffset - textSameSegmentPointerOffset)
        writeLittleEndian(sameSegmentDelta, to: &bytes, at: textSameSegmentPointerOffset)

        let pdataVirtualDeltaFromText = Int64(bitPattern: pdataVirtualAddress &- textVirtualAddress)
        if let directValueDelta = Int32(
            exactly: pdataVirtualDeltaFromText + Int64(pdataDirectValueOffset - Int(pdataFileOffset)) - Int64(textDirectPDATAPointerOffset)
        ) {
            writeLittleEndian(directValueDelta, to: &bytes, at: textDirectPDATAPointerOffset)
        }

        if let directStringDelta = Int32(
            exactly: pdataVirtualDeltaFromText + Int64(pdataDirectStringOffset - Int(pdataFileOffset)) - Int64(textDirectPDATAStringPointerOffset)
        ) {
            writeLittleEndian(directStringDelta, to: &bytes, at: textDirectPDATAStringPointerOffset)
        }

        if let indirectRebaseDelta = Int32(
            exactly: pdataVirtualDeltaFromText + Int64(pdataRebaseSlotOffset - Int(pdataFileOffset)) - Int64(textIndirectRebasePointerOffset)
        ) {
            writeLittleEndian(indirectRebaseDelta, to: &bytes, at: textIndirectRebasePointerOffset)
        }

        if let indirectBindDelta = Int32(
            exactly: pdataVirtualDeltaFromText + Int64(pdataBindSlotOffset - Int(pdataFileOffset)) - Int64(textIndirectBindPointerOffset)
        ) {
            writeLittleEndian(indirectBindDelta, to: &bytes, at: textIndirectBindPointerOffset)
        }

        if let indirectPlainDelta = Int32(
            exactly: pdataVirtualDeltaFromText + Int64(pdataPlainAddressSlotOffset - Int(pdataFileOffset)) - Int64(textIndirectPlainAddressPointerOffset)
        ) {
            writeLittleEndian(indirectPlainDelta, to: &bytes, at: textIndirectPlainAddressPointerOffset)
        }

        // Payloads in __TEXT, __DATA, __PDATA, and decoys in __LINKEDIT
        writeLittleEndian(expectedTextValue, to: &bytes, at: textSameSegmentTargetOffset)
        writeNullTerminatedString(expectedRebasedString, to: &bytes, at: textRebasedTargetStringOffset)
        writeLittleEndian(expectedPlainIndirectValue, to: &bytes, at: textPlainIndirectTargetOffset)

        writeLittleEndian(expectedDataValue, to: &bytes, at: dataValueOffset)

        writeLittleEndian(expectedPDATAValue, to: &bytes, at: pdataDirectValueOffset)
        writeNullTerminatedString(expectedPDATAString, to: &bytes, at: pdataDirectStringOffset)
        writeLittleEndian(
            makeArm64eUserland24RebaseWord(target: UInt64(textRebasedTargetStringOffset), next: 1),
            to: &bytes,
            at: pdataRebaseSlotOffset
        )
        writeLittleEndian(
            makeArm64eUserland24BindWord(ordinal: 0, next: 0),
            to: &bytes,
            at: pdataBindSlotOffset
        )
        writeLittleEndian(
            textVirtualAddress &+ UInt64(textPlainIndirectTargetOffset),
            to: &bytes,
            at: pdataPlainAddressSlotOffset
        )

        writeLittleEndian(decoyLinkEditValue, to: &bytes, at: linkEditDecoyValueOffset)
        writeNullTerminatedString(decoyLinkEditString, to: &bytes, at: linkEditDecoyStringOffset)

        if includeChainedFixups {
            let fixupsStart = Int(fixupsPayloadOffset)
            let startsInImageOffset = 32
            let segmentStartsRelativeOffset = (4 + segmentCount * 4 + 7) & ~7
            let segmentStartsOffset = startsInImageOffset + segmentStartsRelativeOffset
            let importsOffset = 96
            let symbolsOffset = 128

            // dyld_chained_fixups_header
            writeLittleEndian(UInt32(0), to: &bytes, at: fixupsStart + 0)
            writeLittleEndian(UInt32(startsInImageOffset), to: &bytes, at: fixupsStart + 4)
            writeLittleEndian(UInt32(importsOffset), to: &bytes, at: fixupsStart + 8)
            writeLittleEndian(UInt32(symbolsOffset), to: &bytes, at: fixupsStart + 12)
            writeLittleEndian(UInt32(1), to: &bytes, at: fixupsStart + 16)
            writeLittleEndian(UInt32(1), to: &bytes, at: fixupsStart + 20) // DYLD_CHAINED_IMPORT
            writeLittleEndian(UInt32(0), to: &bytes, at: fixupsStart + 24)

            // dyld_chained_starts_in_image
            writeLittleEndian(UInt32(segmentCount), to: &bytes, at: fixupsStart + startsInImageOffset)
            for segmentIndex in 0 ..< segmentCount {
                let entryOffset: UInt32 = segmentIndex == pdataSegmentIndex ? UInt32(segmentStartsRelativeOffset) : 0
                writeLittleEndian(entryOffset, to: &bytes, at: fixupsStart + startsInImageOffset + 4 + segmentIndex * 4)
            }

            // dyld_chained_starts_in_segment for __PDATA
            writeLittleEndian(UInt32(24), to: &bytes, at: fixupsStart + segmentStartsOffset + 0)
            writeLittleEndian(UInt16(0x4000), to: &bytes, at: fixupsStart + segmentStartsOffset + 4)
            writeLittleEndian(UInt16(12), to: &bytes, at: fixupsStart + segmentStartsOffset + 6) // DYLD_CHAINED_PTR_ARM64E_USERLAND24
            writeLittleEndian(pdataVirtualAddress &- textVirtualAddress, to: &bytes, at: fixupsStart + segmentStartsOffset + 8)
            writeLittleEndian(UInt32(0), to: &bytes, at: fixupsStart + segmentStartsOffset + 16)
            writeLittleEndian(UInt16(1), to: &bytes, at: fixupsStart + segmentStartsOffset + 20)
            writeLittleEndian(UInt16(pdataRebaseSlotOffset - Int(pdataFileOffset)), to: &bytes, at: fixupsStart + segmentStartsOffset + 22)

            // dyld_chained_import: lib_ordinal = 1, weak_import = 0, name_offset = 1
            let importWord: UInt32 = UInt32(1) | (UInt32(1) << 9)
            writeLittleEndian(importWord, to: &bytes, at: fixupsStart + importsOffset)

            // Symbol string table (leading NUL at symbolsOffset)
            writeNullTerminatedString(expectedBoundSymbolName, to: &bytes, at: fixupsStart + symbolsOffset + 1)
        }

        return Data(bytes)
    }

    private static func makeThreeSegment32BitFixture() -> Data {
        let totalSize = 0xC000
        var bytes = [UInt8](repeating: 0, count: totalSize)

        var commandCursor = 28
        commandCursor += writeSegment32(
            named: "__PAGEZERO",
            to: &bytes,
            at: commandCursor,
            virtualMemoryAddress: 0,
            virtualMemorySize: 0x4000,
            fileOffset: 0,
            fileSize: 0,
            protection: 0
        )
        commandCursor += writeSegment32(
            named: "__TEXT",
            to: &bytes,
            at: commandCursor,
            virtualMemoryAddress: 0x4000,
            virtualMemorySize: 0x4000,
            fileOffset: 0,
            fileSize: 0x4000,
            protection: 5
        )
        commandCursor += writeSegment32(
            named: "__DATA",
            to: &bytes,
            at: commandCursor,
            virtualMemoryAddress: 0x8000,
            virtualMemorySize: 0x8000, // 0x4000 file + 0x4000 zerofill BSS
            fileOffset: 0x4000,
            fileSize: 0x4000,
            protection: 3
        )
        commandCursor += writeSegment32(
            named: "__PDATA",
            to: &bytes,
            at: commandCursor,
            virtualMemoryAddress: 0x10000,
            virtualMemorySize: 0x4000,
            fileOffset: 0x8000,
            fileSize: 0x4000,
            protection: 3
        )

        // mach_header (32-bit)
        writeLittleEndian(UInt32(0xFEED_FACE), to: &bytes, at: 0) // MH_MAGIC
        writeLittleEndian(Int32(12), to: &bytes, at: 4) // CPU_TYPE_ARM
        writeLittleEndian(Int32(0), to: &bytes, at: 8)
        writeLittleEndian(UInt32(2), to: &bytes, at: 12) // MH_EXECUTE
        writeLittleEndian(UInt32(4), to: &bytes, at: 16)
        writeLittleEndian(UInt32(commandCursor - 28), to: &bytes, at: 20)
        writeLittleEndian(UInt32(0), to: &bytes, at: 24)

        writeLittleEndian(expectedTextValue, to: &bytes, at: 0x1040)
        writeLittleEndian(expectedPDATAValue, to: &bytes, at: 0x8120)

        return Data(bytes)
    }

    private static func makeFilesetWithChildBSSFixture() -> Data {
        let outerTextAddress: UInt64 = 0xFFFF_FE00_0700_0000
        let childFileOffset: UInt64 = 0x4000
        let childTextAddress: UInt64 = outerTextAddress &+ childFileOffset
        let childDataAddress: UInt64 = childTextAddress &+ 0x4000
        let childPDATAAddress: UInt64 = childDataAddress &+ 0x8000 // 0x4000 BSS gap
        let childIdentifier = "com.example.synthetic.bsschild"

        var bytes = [UInt8](repeating: 0, count: 0x10000)

        var outerCursor = 32
        outerCursor += writeSegment64(
            named: "__TEXT",
            to: &bytes,
            at: outerCursor,
            virtualMemoryAddress: outerTextAddress,
            virtualMemorySize: 0x10000,
            fileOffset: 0,
            fileSize: 0x10000,
            protection: 5
        )
        let entryCommandSize = (32 + childIdentifier.utf8.count + 1 + 7) & ~7
        writeLittleEndian(UInt32(0x8000_0035), to: &bytes, at: outerCursor + 0) // LC_FILESET_ENTRY
        writeLittleEndian(UInt32(entryCommandSize), to: &bytes, at: outerCursor + 4)
        writeLittleEndian(childTextAddress, to: &bytes, at: outerCursor + 8)
        writeLittleEndian(childFileOffset, to: &bytes, at: outerCursor + 16)
        writeLittleEndian(UInt32(32), to: &bytes, at: outerCursor + 24)
        writeNullTerminatedString(childIdentifier, to: &bytes, at: outerCursor + 32)
        outerCursor += entryCommandSize

        writeLittleEndian(UInt32(0xFEED_FACF), to: &bytes, at: 0)
        writeLittleEndian(Int32(0x0100_000C), to: &bytes, at: 4)
        writeLittleEndian(Int32(0x0000_0002), to: &bytes, at: 8)
        writeLittleEndian(UInt32(12), to: &bytes, at: 12) // MH_FILESET
        writeLittleEndian(UInt32(2), to: &bytes, at: 16)
        writeLittleEndian(UInt32(outerCursor - 32), to: &bytes, at: 20)

        // Embedded child at 0x4000 with __DATA BSS gap before __PDATA
        let childStart = Int(childFileOffset)
        var childCursor = childStart + 32
        childCursor += writeSegment64(
            named: "__TEXT",
            to: &bytes,
            at: childCursor,
            virtualMemoryAddress: childTextAddress,
            virtualMemorySize: 0x4000,
            fileOffset: 0x4000,
            fileSize: 0x4000,
            protection: 5
        )
        childCursor += writeSegment64(
            named: "__DATA",
            to: &bytes,
            at: childCursor,
            virtualMemoryAddress: childDataAddress,
            virtualMemorySize: 0x8000,
            fileOffset: 0x8000,
            fileSize: 0x4000,
            protection: 3
        )
        childCursor += writeSegment64(
            named: "__PDATA",
            to: &bytes,
            at: childCursor,
            virtualMemoryAddress: childPDATAAddress,
            virtualMemorySize: 0x4000,
            fileOffset: 0xC000,
            fileSize: 0x4000,
            protection: 3
        )

        writeLittleEndian(UInt32(0xFEED_FACF), to: &bytes, at: childStart + 0)
        writeLittleEndian(Int32(0x0100_000C), to: &bytes, at: childStart + 4)
        writeLittleEndian(Int32(0x0000_0002), to: &bytes, at: childStart + 8)
        writeLittleEndian(UInt32(2), to: &bytes, at: childStart + 12) // MH_EXECUTE
        writeLittleEndian(UInt32(3), to: &bytes, at: childStart + 16)
        writeLittleEndian(UInt32(childCursor - (childStart + 32)), to: &bytes, at: childStart + 20)

        return Data(bytes)
    }

    private func withTemporaryMachOFile(
        data: Data,
        headerStartOffset: Int = 0,
        body: (MachOFile) throws -> Void
    ) throws {
        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrossSegmentRelativePointerTests-\(UUID().uuidString)")
        try data.write(to: temporaryURL)
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        let machOFile = try MachOFile(url: temporaryURL, headerStartOffset: headerStartOffset)
        try body(machOFile)
    }

    private func withMachOImage(
        from data: Data,
        body: (MachOImage) throws -> Void
    ) throws {
        try data.withUnsafeBytes { rawBuffer in
            let baseAddress = try #require(rawBuffer.baseAddress)
            let machOImage = MachOImage(ptr: baseAddress.assumingMemoryBound(to: mach_header.self))
            try body(machOImage)
        }
    }

    // MARK: - Cross-Segment Direct & Indirect Relative Pointer Tests

    @Test("Same-segment fast path preserves direct offset arithmetic")
    func sameSegmentFastPathPreservesDirectArithmetic() throws {
        let data = Self.makeThreeSegment64BitFixture()
        try withTemporaryMachOFile(data: data) { machOFile in
            let context = machOFile.context
            let relativeOffset: Int32 = try context.readElement(at: Self.textSameSegmentPointerOffset)
            #expect(relativeOffset == 0x40)

            let forwardOffset = context.advanceAddress(Self.textSameSegmentPointerOffset, by: Int(relativeOffset))
            #expect(forwardOffset == Self.textSameSegmentTargetOffset)
            let value: UInt32 = try context.readElement(at: forwardOffset)
            #expect(value == Self.expectedTextValue)

            let zeroOffset = context.advanceAddress(Self.textSameSegmentTargetOffset, by: 0)
            #expect(zeroOffset == Self.textSameSegmentTargetOffset)

            let backwardOffset = context.advanceAddress(Self.textSameSegmentTargetOffset, by: -0x40)
            #expect(backwardOffset == Self.textSameSegmentPointerOffset)
        }
    }

    @Test("Forward cross-BSS direct relative pointers land in __PDATA instead of __LINKEDIT")
    func forwardCrossBSSDirectRelativePointersResolveIntoPDATA() throws {
        let data = Self.makeThreeSegment64BitFixture()
        try withTemporaryMachOFile(data: data) { machOFile in
            let context = machOFile.context

            // Verify the naive offset + delta would hit the decoy in __LINKEDIT.
            let valueDelta: Int32 = try context.readElement(at: Self.textDirectPDATAPointerOffset)
            #expect(valueDelta == 0xB020)
            #expect(Self.textDirectPDATAPointerOffset + Int(valueDelta) == Self.linkEditDecoyValueOffset)
            let decoyValue: UInt32 = try context.readElement(at: Self.linkEditDecoyValueOffset)
            #expect(decoyValue == Self.decoyLinkEditValue)

            let resolvedValueOffset = context.advanceAddress(Self.textDirectPDATAPointerOffset, by: Int(valueDelta))
            #expect(resolvedValueOffset == Self.pdataDirectValueOffset)
            let resolvedValue: UInt32 = try context.readElement(at: resolvedValueOffset)
            #expect(resolvedValue == Self.expectedPDATAValue)

            let stringDelta: Int32 = try context.readElement(at: Self.textDirectPDATAStringPointerOffset)
            #expect(stringDelta == 0xB03C)
            #expect(Self.textDirectPDATAStringPointerOffset + Int(stringDelta) == Self.linkEditDecoyStringOffset)

            let resolvedStringOffset = context.advanceAddress(Self.textDirectPDATAStringPointerOffset, by: Int(stringDelta))
            #expect(resolvedStringOffset == Self.pdataDirectStringOffset)
            #expect(try context.readString(at: resolvedStringOffset) == Self.expectedPDATAString)

            // Forward from __DATA across its own BSS tail into __PDATA
            let dataToPDATADelta = 0x80A0
            #expect(Self.dataValueOffset + dataToPDATADelta == Self.linkEditDecoyValueOffset)
            let resolvedFromDataOffset = context.advanceAddress(Self.dataValueOffset, by: dataToPDATADelta)
            #expect(resolvedFromDataOffset == Self.pdataDirectValueOffset)
            let valueFromData: UInt32 = try context.readElement(at: resolvedFromDataOffset)
            #expect(valueFromData == Self.expectedPDATAValue)
        }
    }

    @Test("Forward cross-BSS indirect pointers resolve chained fixups and raw addresses in __PDATA")
    func forwardCrossBSSIndirectPointersResolveSlotsInPDATA() throws {
        let data = Self.makeThreeSegment64BitFixture()
        try withTemporaryMachOFile(data: data) { machOFile in
            let context = machOFile.context
            let resolver = try #require(context.bindRebaseResolver)

            // 1. Indirect rebased chained-fixup slot in __PDATA -> __TEXT string
            let rebasePointerDelta: Int32 = try context.readElement(at: Self.textIndirectRebasePointerOffset)
            #expect(rebasePointerDelta == 0xB0F0)
            let rebaseSlotOffset = context.advanceAddress(Self.textIndirectRebasePointerOffset, by: Int(rebasePointerDelta))
            #expect(rebaseSlotOffset == Self.pdataRebaseSlotOffset)

            let rebasedTarget = try #require(resolver.resolveRebase(fileOffset: rebaseSlotOffset))
            #expect(rebasedTarget == UInt64(Self.textRebasedTargetStringOffset))
            let rebasedAddress = context.addressFromVirtualAddress(rebasedTarget)
            #expect(rebasedAddress == Self.textRebasedTargetStringOffset)
            #expect(try context.readString(at: rebasedAddress) == Self.expectedRebasedString)

            // 2. Indirect bound chained-fixup slot in __PDATA -> imported symbol name
            let bindPointerDelta: Int32 = try context.readElement(at: Self.textIndirectBindPointerOffset)
            #expect(bindPointerDelta == 0xB0F4)
            let bindSlotOffset = context.advanceAddress(Self.textIndirectBindPointerOffset, by: Int(bindPointerDelta))
            #expect(bindSlotOffset == Self.pdataBindSlotOffset)
            #expect(resolver.resolveBind(fileOffset: bindSlotOffset) == Self.expectedBoundSymbolName)

            // 3. Indirect plain virtual-address slot in __PDATA -> __TEXT value
            let plainPointerDelta: Int32 = try context.readElement(at: Self.textIndirectPlainAddressPointerOffset)
            #expect(plainPointerDelta == 0xB108)
            let plainSlotOffset = context.advanceAddress(Self.textIndirectPlainAddressPointerOffset, by: Int(plainPointerDelta))
            #expect(plainSlotOffset == Self.pdataPlainAddressSlotOffset)
            let storedVirtualAddress: UInt64 = try context.readElement(at: plainSlotOffset)
            let targetOffset = context.addressFromVirtualAddress(storedVirtualAddress)
            #expect(targetOffset == Self.textPlainIndirectTargetOffset)
            let resolvedValue: UInt32 = try context.readElement(at: targetOffset)
            #expect(resolvedValue == Self.expectedPlainIndirectValue)
        }
    }

    @Test("Backward cross-BSS relative offsets from __PDATA resolve into __TEXT and __DATA")
    func backwardCrossBSSRelativeOffsetsResolveIntoTextAndData() throws {
        let data = Self.makeThreeSegment64BitFixture()
        try withTemporaryMachOFile(data: data) { machOFile in
            let context = machOFile.context

            // __PDATA (0x8120, vm 0x0800_8120) -> __TEXT (0x1040, vm 0x07FF_D040)
            let pdataToTextDelta = -0xB0E0
            #expect(Self.pdataDirectValueOffset + pdataToTextDelta == -0x2FC0)
            let textTargetOffset = context.advanceAddress(Self.pdataDirectValueOffset, by: pdataToTextDelta)
            #expect(textTargetOffset == Self.textSameSegmentTargetOffset)
            let textValue: UInt32 = try context.readElement(at: textTargetOffset)
            #expect(textValue == Self.expectedTextValue)

            // __PDATA (0x8120, vm 0x0800_8120) -> __DATA (0x4080, vm 0x0800_0080)
            let pdataToDataDelta = -0x80A0
            #expect(Self.pdataDirectValueOffset + pdataToDataDelta == 0x80)
            let dataTargetOffset = context.advanceAddress(Self.pdataDirectValueOffset, by: pdataToDataDelta)
            #expect(dataTargetOffset == Self.dataValueOffset)
            let dataValue: UInt32 = try context.readElement(at: dataTargetOffset)
            #expect(dataValue == Self.expectedDataValue)
        }
    }

    @Test("Pure zerofill segments are skipped and zerofill, unmapped, or overflowing targets fall back safely")
    func zerofillUnmappedAndOverflowingTargetsFallBackSafely() throws {
        let data = Self.makeThreeSegment64BitFixture(includePureZerofillBSSSegment: true)
        try withTemporaryMachOFile(data: data) { machOFile in
            let context = machOFile.context

            // Crosses both __DATA's 0x4000 BSS tail and the dedicated 0x4000 __BSS segment (total 0x8000 gap).
            let crossDoubleGapDelta: Int32 = try context.readElement(at: Self.textDirectPDATAPointerOffset)
            #expect(crossDoubleGapDelta == 0xF020)
            let resolvedPDATAOffset = context.advanceAddress(Self.textDirectPDATAPointerOffset, by: Int(crossDoubleGapDelta))
            #expect(resolvedPDATAOffset == Self.pdataDirectValueOffset)
            let resolvedValue: UInt32 = try context.readElement(at: resolvedPDATAOffset)
            #expect(resolvedValue == Self.expectedPDATAValue)

            // Target inside __DATA's zerofill BSS tail (vm = 0x0800_4100, offsetInTarget = 0x4100 >= fileSize 0x4000)
            let intoDataBSSDelta = 0x7000
            #expect(
                context.advanceAddress(Self.textDirectPDATAPointerOffset, by: intoDataBSSDelta)
                    == Self.textDirectPDATAPointerOffset + intoDataBSSDelta
            )

            // Target inside the dedicated pure-zerofill __BSS segment (vm = 0x0800_8200)
            let intoPureBSSDelta = 0xB100
            #expect(
                context.advanceAddress(Self.textDirectPDATAPointerOffset, by: intoPureBSSDelta)
                    == Self.textDirectPDATAPointerOffset + intoPureBSSDelta
            )

            // Target inside __PAGEZERO (vm = 0x1000, skipped because fileSize == 0)
            let intoPageZeroDelta = -0x07FF_C000
            #expect(
                context.advanceAddress(Self.textSameSegmentPointerOffset, by: intoPageZeroDelta)
                    == Self.textSameSegmentPointerOffset + intoPageZeroDelta
            )

            // Target past all mapped segments
            let unmappedDelta = 0x53000
            #expect(
                context.advanceAddress(Self.textSameSegmentPointerOffset, by: unmappedDelta)
                    == Self.textSameSegmentPointerOffset + unmappedDelta
            )

            // Source offset outside all segments
            #expect(context.advanceAddress(-16, by: 0x40) == 0x30)
            #expect(context.advanceAddress(0xF000, by: 0x40) == 0xF040)

            // Extreme signed deltas must not trap on overflow or underflow
            #expect(
                context.advanceAddress(Self.textSameSegmentPointerOffset, by: Int.max)
                    == Self.textSameSegmentPointerOffset &+ Int.max
            )
            #expect(
                context.advanceAddress(Self.textSameSegmentPointerOffset, by: Int.min)
                    == Self.textSameSegmentPointerOffset &+ Int.min
            )
        }
    }

    @Test("Fat slice with non-zero headerStartOffset keeps header-relative cross-BSS translation")
    func fatSlicePreservesHeaderRelativeCrossBSSTranslation() throws {
        let sliceData = Self.makeThreeSegment64BitFixture()
        let sliceStartOffset = 0x4000
        var containerData = Data(count: sliceStartOffset)
        containerData.append(sliceData)

        try withTemporaryMachOFile(data: containerData, headerStartOffset: sliceStartOffset) { slicedFile in
            #expect(slicedFile.headerStartOffset == sliceStartOffset)
            let context = slicedFile.context

            let forwardOffset = context.advanceAddress(Self.textDirectPDATAPointerOffset, by: 0xB020)
            #expect(forwardOffset == Self.pdataDirectValueOffset)
            let forwardValue: UInt32 = try context.readElement(at: forwardOffset)
            #expect(forwardValue == Self.expectedPDATAValue)

            let backwardOffset = context.advanceAddress(Self.pdataDirectValueOffset, by: -0xB0E0)
            #expect(backwardOffset == Self.textSameSegmentTargetOffset)
            let backwardValue: UInt32 = try context.readElement(at: backwardOffset)
            #expect(backwardValue == Self.expectedTextValue)
        }
    }

    @Test("32-bit Mach-O segments translate cross-BSS relative offsets")
    func thirtyTwoBitSegmentsTranslateCrossBSSOffsets() throws {
        let data32 = Self.makeThreeSegment32BitFixture()
        try withTemporaryMachOFile(data: data32) { machOFile32 in
            #expect(!machOFile32.is64Bit)
            let context = machOFile32.context

            // __TEXT (file 0x1100, vm 0x5100) -> __PDATA (file 0x8120, vm 0x10120)
            let forwardOffset = context.advanceAddress(0x1100, by: 0xB020)
            #expect(forwardOffset == 0x8120)
            let pdataValue: UInt32 = try context.readElement(at: forwardOffset)
            #expect(pdataValue == Self.expectedPDATAValue)

            // __PDATA (file 0x8120, vm 0x10120) -> __TEXT (file 0x1040, vm 0x5040)
            let backwardOffset = context.advanceAddress(0x8120, by: -0xB0E0)
            #expect(backwardOffset == 0x1040)
            let textValue: UInt32 = try context.readElement(at: backwardOffset)
            #expect(textValue == Self.expectedTextValue)
        }
    }

    @Test("High-half 64-bit virtual addresses translate forward and backward without signed overflow")
    func highHalfVirtualAddressesTranslateWithoutOverflow() throws {
        let data = Self.makeThreeSegment64BitFixture(
            textVirtualAddress: 0xFFFF_FC00_0000_0000,
            headerFileType: 5, // MH_PRELOAD
            includePageZero: false,
            includeChainedFixups: false
        )
        try withTemporaryMachOFile(data: data) { machOFile in
            let context = machOFile.context

            let forwardOffset = context.advanceAddress(Self.textDirectPDATAPointerOffset, by: 0xB020)
            #expect(forwardOffset == Self.pdataDirectValueOffset)
            let forwardValue: UInt32 = try context.readElement(at: forwardOffset)
            #expect(forwardValue == Self.expectedPDATAValue)

            let backwardOffset = context.advanceAddress(Self.pdataDirectValueOffset, by: -0xB0E0)
            #expect(backwardOffset == Self.textSameSegmentTargetOffset)
            let backwardValue: UInt32 = try context.readElement(at: backwardOffset)
            #expect(backwardValue == Self.expectedTextValue)
        }
    }

    @Test("MachOReaderWrapper over a MachOFile sees through to cross-BSS translation")
    func readerWrapperTranslatesCrossBSSOffsetsThroughUnderlyingFile() throws {
        let data = Self.makeThreeSegment64BitFixture()
        try withTemporaryMachOFile(data: data) { machOFile in
            let wrappedFile = ReadableMachOFileWrapper(machOFile)
            let wrappedContext = wrappedFile.context

            let resolvedOffset = wrappedContext.advanceAddress(Self.textDirectPDATAPointerOffset, by: 0xB020)
            #expect(resolvedOffset == Self.pdataDirectValueOffset)
            let value: UInt32 = try wrappedContext.readElement(at: resolvedOffset)
            #expect(value == Self.expectedPDATAValue)

            let resolver = try #require(wrappedContext.bindRebaseResolver)
            let bindSlotOffset = wrappedContext.advanceAddress(Self.textIndirectBindPointerOffset, by: 0xB0F4)
            #expect(bindSlotOffset == Self.pdataBindSlotOffset)
            #expect(resolver.resolveBind(fileOffset: bindSlotOffset) == Self.expectedBoundSymbolName)
        }
    }

    @Test("MachOImage and fileset child keep direct offset + delta semantics")
    func machOImageAndFilesetChildKeepDirectOffsetArithmetic() throws {
        // 1. In-memory MachOImage uses virtual offsets directly.
        let standaloneData = Self.makeThreeSegment64BitFixture()
        try withMachOImage(from: standaloneData) { machOImage in
            let imageContext = machOImage.context
            #expect(
                imageContext.advanceAddress(Self.textDirectPDATAPointerOffset, by: 0xB020)
                    == Self.textDirectPDATAPointerOffset + 0xB020
            )
            #expect(
                imageContext.advanceAddress(Self.pdataDirectValueOffset, by: -0xB0E0)
                    == Self.pdataDirectValueOffset - 0xB0E0
            )
        }

        // 2. Embedded MH_FILESET child keeps direct offset + delta.
        let filesetData = Self.makeFilesetWithChildBSSFixture()
        try withTemporaryMachOFile(data: filesetData) { filesetFile in
            let childFiles = try filesetFile.filesetMachOFiles()
            let childFile = try #require(childFiles.first)
            #expect(childFile.isLoadedFromFileset)

            let childContext = childFile.context
            let childTextOffset = 0x5100
            let crossBSSDelta = 0xB020
            #expect(childContext.advanceAddress(childTextOffset, by: crossBSSDelta) == childTextOffset + crossBSSDelta)
        }
    }

    #if canImport(Darwin)
    @Test(
        "Dyld shared cache images keep direct offset + delta semantics",
        .enabled(if: FullDyldCache.cachedHost != nil)
    )
    func dyldSharedCacheImageKeepsDirectOffsetArithmetic() throws {
        let hostCache = try #require(FullDyldCache.cachedHost)
        let foundation = try #require(hostCache.machOFile(by: .name("Foundation")))
        #expect(foundation.isLoadedFromDyldCache)

        let context = foundation.context
        let startOffset = foundation.startOffset
        for delta in [-0x40_0000, -0x1000, 0, 0x1000, 0x40_0000] {
            #expect(context.advanceAddress(startOffset, by: delta) == startOffset + delta)
        }
    }
    #endif

    // MARK: - MachORepresentableWithCache.highHalfCanonicalMask Alignment Tests

    private func verify22BitHighHalfStripping<MachO: MachORepresentableWithCache>(
        in machO: MachO,
        textAddress: UInt64,
        dataSlotAddress: UInt64
    ) {
        // Signed arm64e kernel pointers (bit 55 == 1) with zero/mixed bits in 42...46
        // must restore bits 42...63 while preserving bits 0...41.
        #expect(machO.stripPointerTags(of: 0xA280_0000_0000_4000) == textAddress)
        #expect(machO.stripPointerTags(of: 0xFFFF_8000_0000_4000) == textAddress)
        #expect(machO.stripPointerTags(of: 0xFFFF_A400_0000_4000) == textAddress)
        #expect(machO.stripPointerTags(of: 0xFFFF_8000_0000_8010) == dataSlotAddress)

        // Bits 40 and 41 are part of the 42-bit VA and must stay intact.
        #expect(machO.stripPointerTags(of: 0x9380_0112_3456_7890) == 0xFFFF_FD12_3456_7890)
        #expect(machO.stripPointerTags(of: 0xA280_0212_3456_7890) == 0xFFFF_FE12_3456_7890)

        // Already-canonical high-half and low-half (bit 55 == 0) pointers stay unchanged.
        #expect(machO.stripPointerTags(of: textAddress) == textAddress)
        #expect(machO.stripPointerTags(of: 0x0000_0001_0000_4000) == 0x0000_0001_0000_4000)
    }

    @Test("MachORepresentableWithCache strips 22-bit high-half PAC bits without shadowing MachOKit")
    func highHalf22BitCanonicalMaskWorksThroughMachORepresentableWithCache() throws {
        let textAddress: UInt64 = 0xFFFF_FC00_0000_4000
        let dataSlotAddress: UInt64 = 0xFFFF_FC00_0000_8010
        let preloadData = Self.makeThreeSegment64BitFixture(
            textVirtualAddress: textAddress,
            headerFileType: 5, // MH_PRELOAD
            includePageZero: false,
            includeChainedFixups: false
        )

        try withTemporaryMachOFile(data: preloadData) { preloadFile in
            verify22BitHighHalfStripping(in: preloadFile, textAddress: textAddress, dataSlotAddress: dataSlotAddress)
            verify22BitHighHalfStripping(
                in: ForwardingReader<MachOFile, DeclaredWrapper>(preloadFile),
                textAddress: textAddress,
                dataSlotAddress: dataSlotAddress
            )
            // Unmapped resolveOffset fallback goes through MachORepresentableWithCache.stripPointerTags(of:)
            let unmappedSignedAddress: UInt64 = 0xA280_0000_0020_0000
            #expect(preloadFile.resolveOffset(at: unmappedSignedAddress) == Int(bitPattern: UInt(0xFFFF_FC00_0020_0000)))
        }

        try withMachOImage(from: preloadData) { preloadImage in
            verify22BitHighHalfStripping(in: preloadImage, textAddress: textAddress, dataSlotAddress: dataSlotAddress)
        }

        // Mixed-order segments: __TEXT at 0xFFFF_FE00_..., __DATA at 0xFFFF_FC00_...
        // Lowest high-half segment must still govern the 22-bit mask.
        let mixedData = Self.makeThreeSegment64BitFixture(
            textVirtualAddress: 0xFFFF_FE00_0000_0000,
            dataVirtualAddressOverride: 0xFFFF_FC00_0000_0000,
            headerFileType: 5, // MH_PRELOAD
            includePageZero: false,
            includeChainedFixups: false
        )
        try withTemporaryMachOFile(data: mixedData) { mixedFile in
            #expect(mixedFile.stripPointerTags(of: 0xA280_0000_0000_0000) == 0xFFFF_FC00_0000_0000)
        }
        try withMachOImage(from: mixedData) { mixedImage in
            #expect(mixedImage.stripPointerTags(of: 0xA280_0000_0000_0000) == 0xFFFF_FC00_0000_0000)
        }
    }

    @Test("MachORepresentableWithCache preserves macOS 17-bit, iOS 25-bit, 16/24-bit, and userland stripping")
    func highHalfCanonicalMaskPreservesMacOS17BitIOS25BitOtherWidthsAndUserland() throws {
        // 1. macOS arm64e kernel (0xFFFF_FE00_... -> 23 leading ones, preserved as 17-bit 0xFFFF_8000_0000_0000)
        let macOSTextAddress: UInt64 = 0xFFFF_FE00_0700_4000
        let macOSData = Self.makeThreeSegment64BitFixture(
            textVirtualAddress: macOSTextAddress,
            includePageZero: false,
            includeChainedFixups: false
        )
        try withTemporaryMachOFile(data: macOSData) { macOSFile in
            #expect(macOSFile.stripPointerTags(of: 0xA280_7E00_0700_4000) == macOSTextAddress)
            #expect(macOSFile.stripPointerTags(of: 0xFFFF_8000_1234_5678) == 0xFFFF_8000_1234_5678)
            #expect(macOSFile.stripPointerTags(of: 0xA280_0000_1234_5678) == 0xFFFF_8000_1234_5678)
        }

        // 2. iOS arm64e kernel (0xFFFF_FFF0_... -> >= 25 leading ones, clamped to 25-bit 0xFFFF_FF80_0000_0000)
        let iosTextAddress: UInt64 = 0xFFFF_FFF0_0700_4000
        let iosData = Self.makeThreeSegment64BitFixture(
            textVirtualAddress: iosTextAddress,
            includePageZero: false,
            includeChainedFixups: false
        )
        try withTemporaryMachOFile(data: iosData) { iosFile in
            #expect(iosFile.stripPointerTags(of: 0xA280_0070_0700_4000) == iosTextAddress)
            #expect(iosFile.stripPointerTags(of: 0xFFFF_FF80_1234_5678) == 0xFFFF_FF80_1234_5678)
            #expect(iosFile.stripPointerTags(of: 0xA280_0000_1234_5678) == 0xFFFF_FF80_1234_5678)
        }

        // 3. 16-bit (48-bit VA) and 24-bit (40-bit VA) high-half prefixes
        let fortyEightBitData = Self.makeThreeSegment64BitFixture(
            textVirtualAddress: 0xFFFF_0000_0000_4000,
            includePageZero: false,
            includeChainedFixups: false
        )
        try withTemporaryMachOFile(data: fortyEightBitData) { fortyEightBitFile in
            #expect(fortyEightBitFile.stripPointerTags(of: 0xA280_0000_0000_4000) == 0xFFFF_0000_0000_4000)
        }

        let fortyBitData = Self.makeThreeSegment64BitFixture(
            textVirtualAddress: 0xFFFF_FF00_0000_4000,
            includePageZero: false,
            includeChainedFixups: false
        )
        try withTemporaryMachOFile(data: fortyBitData) { fortyBitFile in
            #expect(fortyBitFile.stripPointerTags(of: 0xA280_0000_0000_4000) == 0xFFFF_FF00_0000_4000)
            #expect(fortyBitFile.stripPointerTags(of: 0xA280_0080_0000_4000) == 0xFFFF_FF80_0000_4000)
        }

        // 4. Low-half userland binary keeps masking off high PAC bits
        let userlandData = Self.makeThreeSegment64BitFixture(includeChainedFixups: false)
        try withTemporaryMachOFile(data: userlandData) { userlandFile in
            #expect(userlandFile.stripPointerTags(of: 0xA280_0000_07FF_C000) == Self.defaultTextVirtualAddress)
            #expect(userlandFile.stripPointerTags(of: 0x8000_0001_0000_4000) == 0x0000_0001_0000_4000)
        }
    }
}

// MARK: - Readable MachOReaderWrapper Test Helper

/// Minimal `MachOReaderWrapper & Readable` wrapper around `MachOFile` used to
/// verify that `MachOContext.advanceAddress(_:by:)` reaches the underlying file
/// via `asMachOFile`.
private struct ReadableMachOFileWrapper: MachOReaderWrapper, Readable {
    typealias Base = MachOFile
    typealias LoadCommands = MachOFile.LoadCommands
    typealias Symbol = MachOFile.Symbol
    typealias Symbols64 = MachOFile.Symbols64
    typealias Symbols = MachOFile.Symbols
    typealias IndirectSymbols = MachOFile.IndirectSymbols
    typealias CFStrings32 = MachOFile.CFStrings32
    typealias CFStrings64 = MachOFile.CFStrings64
    typealias RebaseOperations = MachOFile.RebaseOperations
    typealias BindOperations = MachOFile.BindOperations
    typealias ExportTrie = MachOFile.ExportTrie
    typealias Strings = MachOFile.Strings
    typealias UTF16Strings = MachOFile.UTF16Strings
    typealias FunctionStarts = MachOFile.FunctionStarts
    typealias DataInCode = MachOFile.DataInCode
    typealias DyldChainedFixups = MachOFile.DyldChainedFixups
    typealias ExternalRelocations = MachOFile.ExternalRelocations
    typealias CodeSign = MachOFile.CodeSign
    typealias Cache = MachOFile.Cache
    typealias Identifier = MachOFile.Identifier

    let base: MachOFile

    init(_ base: MachOFile) {
        self.base = base
    }

    var is64Bit: Bool { base.is64Bit }
    var headerSize: Int { base.headerSize }
    var header: MachHeader { base.header }
    var loadCommands: LoadCommands { base.loadCommands }
    var endian: Endian { base.endian }
    var rpaths: [String] { base.rpaths }
    var dependencies: [DependedDylib] { base.dependencies }
    var segments: [any SegmentCommandProtocol] { base.segments }
    var segments64: AnySequence<SegmentCommand64> { base.segments64 }
    var segments32: AnySequence<SegmentCommand> { base.segments32 }
    var preferredLoadAddress: UInt64? { base.preferredLoadAddress }
    var sections: [any SectionProtocol] { base.sections }
    var sections64: [Section64] { base.sections64 }
    var sections32: [Section] { base.sections32 }
    var symbols: AnyRandomAccessCollection<Symbol> { base.symbols }
    var symbols64: Symbols64? { base.symbols64 }
    var symbols32: Symbols? { base.symbols32 }
    var indirectSymbols: IndirectSymbols? { base.indirectSymbols }
    var symbolStrings: Strings? { base.symbolStrings }
    var cStrings: Strings? { base.cStrings }
    var allCStringTables: [Strings] { base.allCStringTables }
    var allCStrings: [String] { base.allCStrings }
    var uStrings: UTF16Strings? { base.uStrings }
    var cfStrings: [any CFStringProtocol]? { base.cfStrings }
    var cfStrings64: CFStrings64? { base.cfStrings64 }
    var cfStrings32: CFStrings32? { base.cfStrings32 }
    var embeddedInfoPlist: [String: Any]? { base.embeddedInfoPlist }
    var rebaseOperations: RebaseOperations? { base.rebaseOperations }
    var bindOperations: BindOperations? { base.bindOperations }
    var weakBindOperations: BindOperations? { base.weakBindOperations }
    var lazyBindOperations: BindOperations? { base.lazyBindOperations }
    var exportTrie: ExportTrie? { base.exportTrie }
    var exportedSymbols: [ExportedSymbol] { base.exportedSymbols }
    var bindingSymbols: [BindingSymbol] { base.bindingSymbols }
    var weakBindingSymbols: [BindingSymbol] { base.weakBindingSymbols }
    var lazyBindingSymbols: [BindingSymbol] { base.lazyBindingSymbols }
    var rebases: [Rebase] { base.rebases }
    var functionStarts: FunctionStarts? { base.functionStarts }
    var dataInCode: DataInCode? { base.dataInCode }
    var dyldChainedFixups: DyldChainedFixups? { base.dyldChainedFixups }
    var externalRelocations: ExternalRelocations? { base.externalRelocations }
    var classicBindingSymbols: [ClassicBindingSymbol]? { base.classicBindingSymbols }
    var classicLazyBindingSymbols: [ClassicBindingSymbol]? { base.classicLazyBindingSymbols }
    var codeSign: CodeSign? { base.codeSign }
    var expectedMachOFileSize: Int? { base.expectedMachOFileSize }

    func closestSymbol(at offset: Int, inSection sectionNumber: Int, isGlobalOnly: Bool) -> Symbol? {
        base.closestSymbol(at: offset, inSection: sectionNumber, isGlobalOnly: isGlobalOnly)
    }

    func closestSymbols(at offset: Int, inSection sectionNumber: Int, isGlobalOnly: Bool) -> [Symbol] {
        base.closestSymbols(at: offset, inSection: sectionNumber, isGlobalOnly: isGlobalOnly)
    }

    func symbol(for offset: Int, inSection sectionNumber: Int, isGlobalOnly: Bool) -> Symbol? {
        base.symbol(for: offset, inSection: sectionNumber, isGlobalOnly: isGlobalOnly)
    }

    func symbols(for offset: Int, inSection sectionNumber: Int, isGlobalOnly: Bool) -> [Symbol] {
        base.symbols(for: offset, inSection: sectionNumber, isGlobalOnly: isGlobalOnly)
    }

    func symbols(named name: String, mangled: Bool) -> [Symbol] {
        base.symbols(named: name, mangled: mangled)
    }

    func symbol(named name: String, mangled: Bool, inSection sectionNumber: Int, isGlobalOnly: Bool) -> Symbol? {
        base.symbol(named: name, mangled: mangled, inSection: sectionNumber, isGlobalOnly: isGlobalOnly)
    }

    func contains(unslidAddress address: UInt64) -> Bool {
        base.contains(unslidAddress: address)
    }

    func stripPointerTags(of rawVMAddr: UInt64) -> UInt64 {
        base.stripPointerTags(of: rawVMAddr)
    }

    var imagePath: String { base.imagePath }
    var identifier: Identifier { base.identifier }
    var cache: Cache? { base.cache }
    var startOffset: Int { base.startOffset }

    func resolveOffset(at address: UInt64) -> Int {
        base.resolveOffset(at: address)
    }

    func readElement<Element>(offset: Int) throws -> Element {
        try base.readElement(offset: offset)
    }

    func readWrapperElement<Element: LocatableLayoutWrapper>(offset: Int) throws -> Element {
        try base.readWrapperElement(offset: offset)
    }

    func readElements<Element>(offset: Int, numberOfElements: Int) throws -> [Element] {
        try base.readElements(offset: offset, numberOfElements: numberOfElements)
    }

    func readWrapperElements<Element: LocatableLayoutWrapper>(offset: Int, numberOfElements: Int) throws -> [Element] {
        try base.readWrapperElements(offset: offset, numberOfElements: numberOfElements)
    }

    func readString(offset: Int) throws -> String {
        try base.readString(offset: offset)
    }
}
