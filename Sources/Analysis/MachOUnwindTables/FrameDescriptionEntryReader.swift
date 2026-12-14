import Foundation

/// Reads the language-specific data area pointer out of an image's
/// `__TEXT,__eh_frame`: the DWARF call frame information of the functions
/// whose frames compact unwind cannot describe, whose compact encoding then
/// only names their frame description entry (FDE).
///
/// An FDE points back at its common information entry (CIE), whose
/// augmentation string says what the FDE's augmentation data holds: `z` that
/// a length precedes it, `P` that the CIE carries a personality routine, `L`
/// that each FDE carries an LSDA pointer and how it is encoded, `R` how the
/// FDE's own addresses are encoded. `S` (a signal frame), `B` (return
/// addresses signed with the B key) and `G` (a memory-tagged frame) carry no
/// data, and a letter no unwinder knows is passed over as carrying none, as
/// libunwind's `CFI_Parser::parseCIE` passes it over.
struct FrameDescriptionEntryReader {
    /// What a CIE says about the FDEs that point at it.
    private struct CommonInformationEntry {
        var hasAugmentationData = false
        var addressEncoding = PointerEncoding(rawValue: 0)
        var languageSpecificDataAreaEncoding = PointerEncoding.omitted
    }

    private static let extendedLengthMarker: UInt32 = 0xFFFF_FFFF

    /// A cursor at the start of `__eh_frame`.
    let section: ByteCursor

    /// The unslid address of the LSDA the FDE at `offset` gives the function
    /// starting at `functionStart`; `nil` when its CIE spells no LSDA pointer,
    /// the FDE's pointer is null, or the FDE covers a function starting
    /// elsewhere.
    func languageSpecificDataAreaAddress(ofEntryAt offset: Int, functionStart: UInt64) throws(UnwindTableError) -> UInt64? {
        do {
            return try readLanguageSpecificDataAreaAddress(ofEntryAt: offset, functionStart: functionStart)
        } catch .malformedLanguageSpecificDataArea(_, let reason) {
            throw .malformedFrameDescriptionEntry(offset: offset, reason: reason)
        }
    }

    private func readLanguageSpecificDataAreaAddress(ofEntryAt offset: Int, functionStart: UInt64) throws(UnwindTableError) -> UInt64? {
        var cursor = section.moved(to: offset)
        guard try readLength(&cursor, entryOffset: offset) != nil else {
            throw .malformedFrameDescriptionEntry(offset: offset, reason: "a terminator, not an entry")
        }
        let pointerFieldPosition = cursor.position
        guard let commonInformationEntryPointer = cursor.read(UInt32.self) else {
            throw .malformedFrameDescriptionEntry(offset: offset, reason: "the entry runs past the section")
        }
        guard commonInformationEntryPointer != 0 else {
            throw .malformedFrameDescriptionEntry(offset: offset, reason: "a common information entry, not a frame description entry")
        }
        let commonInformationEntry = try readCommonInformationEntry(at: pointerFieldPosition - Int(commonInformationEntryPointer), describing: offset)

        guard case .direct(let rangeStart) = try cursor.readPointer(in: commonInformationEntry.addressEncoding) else {
            throw .malformedFrameDescriptionEntry(offset: offset, reason: "the entry covers no address")
        }
        // The range length is a value in the same format, never applied.
        _ = try cursor.readValue(in: PointerEncoding(rawValue: commonInformationEntry.addressEncoding.rawValue & 0x0F))
        guard rangeStart == functionStart else { return nil }
        guard commonInformationEntry.hasAugmentationData else { return nil }
        guard cursor.readUnsignedLEB128() != nil else {
            throw .malformedFrameDescriptionEntry(offset: offset, reason: "the augmentation data runs past the section")
        }
        guard !commonInformationEntry.languageSpecificDataAreaEncoding.isOmitted else { return nil }
        switch try cursor.readPointer(in: commonInformationEntry.languageSpecificDataAreaEncoding, functionStart: functionStart) {
        case .null:
            return nil
        case .direct(let address):
            return address
        case .indirect:
            throw .unsupportedPointerEncoding(commonInformationEntry.languageSpecificDataAreaEncoding.rawValue)
        }
    }

    /// The offset of the frame description entry whose range starts at
    /// `functionStart`, found by walking every entry of the section; `nil`
    /// when none does. What an image without `__unwind_info` is searched
    /// with, as the unwinder searches it.
    func entryOffset(ofFunctionAt functionStart: UInt64) throws(UnwindTableError) -> Int? {
        var offset = 0
        var commonInformationEntries: [Int: CommonInformationEntry] = [:]
        while section.contains(4, at: offset) {
            var cursor = section.moved(to: offset)
            guard let length = try readLength(&cursor, entryOffset: offset) else { return nil }
            guard let nextOffset = ByteCursor.position(cursor.position, advancedBy: length), nextOffset > offset, section.contains(0, at: nextOffset) else {
                throw .malformedFrameDescriptionEntry(offset: offset, reason: "the entry runs past the section")
            }
            let pointerFieldPosition = cursor.position
            guard let commonInformationEntryPointer = cursor.read(UInt32.self) else {
                throw .malformedFrameDescriptionEntry(offset: offset, reason: "the entry runs past the section")
            }
            if commonInformationEntryPointer != 0 {
                let commonInformationEntryPosition = pointerFieldPosition - Int(commonInformationEntryPointer)
                let commonInformationEntry: CommonInformationEntry
                if let known = commonInformationEntries[commonInformationEntryPosition] {
                    commonInformationEntry = known
                } else {
                    commonInformationEntry = try readCommonInformationEntry(at: commonInformationEntryPosition, describing: offset)
                    commonInformationEntries[commonInformationEntryPosition] = commonInformationEntry
                }
                if case .direct(let rangeStart) = try readPointer(at: &cursor, in: commonInformationEntry.addressEncoding, entryOffset: offset), rangeStart == functionStart {
                    return offset
                }
            }
            offset = nextOffset
        }
        return nil
    }

    /// A pointer of an entry, a value that runs past the section reported as
    /// the entry's.
    private func readPointer(at cursor: inout ByteCursor, in encoding: PointerEncoding, entryOffset: Int) throws(UnwindTableError) -> EncodedPointer {
        do {
            return try cursor.readPointer(in: encoding)
        } catch .malformedLanguageSpecificDataArea(_, let reason) {
            throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: reason)
        }
    }

    /// The length field at the cursor, the 64-bit form included; `nil` for a
    /// terminator (length 0).
    private func readLength(_ cursor: inout ByteCursor, entryOffset: Int) throws(UnwindTableError) -> UInt64? {
        guard let length = cursor.read(UInt32.self) else {
            throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "the entry runs past the section")
        }
        if length == 0 { return nil }
        guard length == Self.extendedLengthMarker else { return UInt64(length) }
        guard let extendedLength = cursor.read(UInt64.self) else {
            throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "the entry runs past the section")
        }
        return extendedLength
    }

    private func readCommonInformationEntry(at position: Int, describing entryOffset: Int) throws(UnwindTableError) -> CommonInformationEntry {
        var cursor = section.moved(to: position)
        guard try readLength(&cursor, entryOffset: entryOffset) != nil,
              let identifier = cursor.read(UInt32.self), identifier == 0,
              let version = cursor.read(UInt8.self),
              let augmentation = cursor.readNullTerminatedString(),
              cursor.readUnsignedLEB128() != nil,  // code alignment factor
              cursor.readSignedLEB128() != nil  // data alignment factor
        else {
            throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "its common information entry at offset 0x\(String(position, radix: 16)) cannot be read")
        }
        // The return address register is a byte in version 1, a LEB128 value
        // after.
        let returnAddressRegister: UInt64? = version == 1 ? cursor.read(UInt8.self).map { UInt64($0) } : cursor.readUnsignedLEB128()
        guard returnAddressRegister != nil else {
            throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "its common information entry runs past the section")
        }

        var entry = CommonInformationEntry()
        guard augmentation.first == "z" else {
            guard augmentation.isEmpty else {
                throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "augmentation \"\(augmentation)\" without a length")
            }
            return entry
        }
        entry.hasAugmentationData = true
        guard cursor.readUnsignedLEB128() != nil else {
            throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "its common information entry runs past the section")
        }
        for letter in augmentation.dropFirst() {
            switch letter {
            case "P":
                guard let encoding = cursor.read(UInt8.self) else {
                    throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "its common information entry runs past the section")
                }
                // The personality routine's pointer: read past, not used.
                _ = try cursor.readPointer(in: PointerEncoding(rawValue: encoding))
            case "L":
                guard let encoding = cursor.read(UInt8.self) else {
                    throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "its common information entry runs past the section")
                }
                entry.languageSpecificDataAreaEncoding = PointerEncoding(rawValue: encoding)
            case "R":
                guard let encoding = cursor.read(UInt8.self) else {
                    throw .malformedFrameDescriptionEntry(offset: entryOffset, reason: "its common information entry runs past the section")
                }
                entry.addressEncoding = PointerEncoding(rawValue: encoding)
            default:
                // `S`, `B`, `G`, and any letter no unwinder knows: no data.
                continue
            }
        }
        return entry
    }
}
