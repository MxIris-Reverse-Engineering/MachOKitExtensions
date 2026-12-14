import Foundation

/// A `DW_EH_PE_*` pointer encoding, as a common information entry or a
/// language-specific data area spells it in one byte: the low four bits are
/// the value's format, the next three what it is relative to, the high bit
/// whether it is the address of a pointer rather than the pointer.
struct PointerEncoding: Hashable {
    let rawValue: UInt8

    /// `DW_EH_PE_omit`: no value follows.
    static let omitted = PointerEncoding(rawValue: 0xFF)

    private static let absolutePointer: UInt8 = 0x00
    private static let unsignedLEB128: UInt8 = 0x01
    private static let unsigned16: UInt8 = 0x02
    private static let unsigned32: UInt8 = 0x03
    private static let unsigned64: UInt8 = 0x04
    private static let signedLEB128: UInt8 = 0x09
    private static let signed16: UInt8 = 0x0A
    private static let signed32: UInt8 = 0x0B
    private static let signed64: UInt8 = 0x0C

    private static let absoluteApplication: UInt8 = 0x00
    private static let programCounterRelative: UInt8 = 0x10
    private static let functionRelative: UInt8 = 0x40

    var isOmitted: Bool {
        rawValue == Self.omitted.rawValue
    }

    /// Whether the value is the address of a pointer slot (`DW_EH_PE_indirect`).
    var isIndirect: Bool {
        rawValue & 0x80 != 0
    }

    private var format: UInt8 {
        rawValue & 0x0F
    }

    private var application: UInt8 {
        rawValue & 0x70
    }

    /// How many bytes a value takes: `nil` for a LEB128 value, whose length
    /// varies, and for a format this reader does not know.
    var fixedSize: Int? {
        switch format {
        case Self.absolutePointer, Self.unsigned64, Self.signed64: 8
        case Self.unsigned16, Self.signed16: 2
        case Self.unsigned32, Self.signed32: 4
        default: nil
        }
    }

    /// Whether this reader knows the format and how to apply the value.
    var isSupported: Bool {
        isOmitted || (isKnownFormat && [Self.absoluteApplication, Self.programCounterRelative, Self.functionRelative].contains(application))
    }

    private var isKnownFormat: Bool {
        fixedSize != nil || format == Self.unsignedLEB128 || format == Self.signedLEB128
    }

    var isProgramCounterRelative: Bool {
        application == Self.programCounterRelative
    }

    var isFunctionRelative: Bool {
        application == Self.functionRelative
    }

    /// Whether the format is signed: what a 16- or 32-bit value is extended
    /// with.
    fileprivate var isSigned: Bool {
        [Self.signedLEB128, Self.signed16, Self.signed32, Self.signed64].contains(format)
    }

    fileprivate var isUnsignedLEB128: Bool {
        format == Self.unsignedLEB128
    }

    fileprivate var isSignedLEB128: Bool {
        format == Self.signedLEB128
    }
}

/// A pointer read in some `DW_EH_PE_*` encoding.
enum EncodedPointer: Hashable {
    /// The value 0, which every encoding reads as no pointer.
    case null
    /// The pointer itself, an unslid address.
    case direct(UInt64)
    /// The unslid address of the pointer slot that holds the pointer.
    case indirect(slotAddress: UInt64)
}

extension ByteCursor {
    /// The value at the cursor in `encoding`'s format, unapplied — what a
    /// call-site record's offsets and a frame description entry's range
    /// length are.
    mutating func readValue(in encoding: PointerEncoding) throws(UnwindTableError) -> UInt64 {
        guard encoding.isSupported, !encoding.isOmitted else { throw .unsupportedPointerEncoding(encoding.rawValue) }
        let value: UInt64?
        if encoding.isUnsignedLEB128 {
            value = readUnsignedLEB128()
        } else if encoding.isSignedLEB128 {
            value = readSignedLEB128().map { UInt64(bitPattern: $0) }
        } else {
            switch (encoding.fixedSize, encoding.isSigned) {
            case (2, false): value = read(UInt16.self).map { UInt64($0) }
            case (2, true): value = read(Int16.self).map { UInt64(bitPattern: Int64($0)) }
            case (4, false): value = read(UInt32.self).map { UInt64($0) }
            case (4, true): value = read(Int32.self).map { UInt64(bitPattern: Int64($0)) }
            case (8, _): value = read(UInt64.self)
            default: throw .unsupportedPointerEncoding(encoding.rawValue)
            }
        }
        guard let value else { throw .malformedLanguageSpecificDataArea(address: address, reason: "a value runs past the section") }
        return value
    }

    /// The pointer at the cursor in `encoding`: the value applied — added to
    /// its own address when PC-relative, to `functionStart` when
    /// function-relative — and, when indirect, the slot holding it. A value
    /// of 0 is no pointer, whatever the encoding.
    mutating func readPointer(in encoding: PointerEncoding, functionStart: UInt64? = nil) throws(UnwindTableError) -> EncodedPointer {
        let valueAddress = address
        let value = try readValue(in: encoding)
        guard value != 0 else { return .null }
        let pointer: UInt64
        if encoding.isProgramCounterRelative {
            pointer = valueAddress &+ value
        } else if encoding.isFunctionRelative {
            guard let functionStart else { throw .unsupportedPointerEncoding(encoding.rawValue) }
            pointer = functionStart &+ value
        } else {
            pointer = value
        }
        return encoding.isIndirect ? .indirect(slotAddress: pointer) : .direct(pointer)
    }
}
