import Foundation

/// Reads the bytes of one section, little-endian, from a position on — the
/// way the unwind tables are laid out. Every read checks the section's end
/// and answers `nil` past it, never reading outside `bytes`.
struct ByteCursor {
    /// The section's bytes.
    let bytes: UnsafeRawBufferPointer
    /// The unslid address of `bytes`' first byte.
    let baseAddress: UInt64
    /// Where the next read starts, from `bytes`' first byte.
    var position: Int

    init(bytes: UnsafeRawBufferPointer, baseAddress: UInt64, position: Int = 0) {
        self.bytes = bytes
        self.baseAddress = baseAddress
        self.position = position
    }

    /// The unslid address of the next byte read.
    var address: UInt64 {
        baseAddress &+ UInt64(position)
    }

    /// `position` advanced by an `offset` a table spells, or `nil` when the
    /// sum leaves the integers a position can be — the table is malformed.
    static func position(_ position: Int, advancedBy offset: UInt64) -> Int? {
        guard offset <= UInt64(Int.max) else { return nil }
        let (sum, overflows) = position.addingReportingOverflow(Int(offset))
        return overflows ? nil : sum
    }

    /// `position` moved by a signed `offset`, or `nil` when the result
    /// overflows.
    static func position(_ position: Int, movedBy offset: Int64) -> Int? {
        let (sum, overflows) = position.addingReportingOverflow(Int(offset))
        return overflows ? nil : sum
    }

    /// A cursor over the same bytes at `position`.
    func moved(to position: Int) -> ByteCursor {
        ByteCursor(bytes: bytes, baseAddress: baseAddress, position: position)
    }

    /// Whether `count` bytes from `position` on lie in the section.
    func contains(_ count: Int, at position: Int) -> Bool {
        position >= 0 && count >= 0 && position <= bytes.count && count <= bytes.count - position
    }

    /// The fixed-size value at `position`, without moving.
    func value<Value: FixedWidthInteger>(of type: Value.Type, at position: Int) -> Value? {
        guard contains(MemoryLayout<Value>.size, at: position) else { return nil }
        return Value(littleEndian: bytes.loadUnaligned(fromByteOffset: position, as: Value.self))
    }

    mutating func read<Value: FixedWidthInteger>(_ type: Value.Type) -> Value? {
        guard let value = value(of: type, at: position) else { return nil }
        position += MemoryLayout<Value>.size
        return value
    }

    /// An unsigned LEB128 value; `nil` past the end or past 64 bits.
    mutating func readUnsignedLEB128() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var readPosition = position
        while true {
            guard let byte = value(of: UInt8.self, at: readPosition), shift < 64 else { return nil }
            readPosition += 1
            result |= UInt64(byte & 0x7F) << shift
            shift += 7
            if byte & 0x80 == 0 { break }
        }
        position = readPosition
        return result
    }

    /// A signed LEB128 value; `nil` past the end or past 64 bits.
    mutating func readSignedLEB128() -> Int64? {
        var result: Int64 = 0
        var shift: Int64 = 0
        var byte: UInt8 = 0
        var readPosition = position
        repeat {
            guard let readByte = value(of: UInt8.self, at: readPosition), shift < 64 else { return nil }
            byte = readByte
            readPosition += 1
            result |= Int64(byte & 0x7F) << shift
            shift += 7
        } while byte & 0x80 != 0
        if shift < 64, byte & 0x40 != 0 {
            result |= Int64(bitPattern: UInt64.max << UInt64(shift))
        }
        position = readPosition
        return result
    }

    /// The NUL-terminated string from `position` on, the terminator
    /// skipped; `nil` when the section ends first.
    mutating func readNullTerminatedString() -> String? {
        var end = position
        while true {
            guard let byte = value(of: UInt8.self, at: end) else { return nil }
            if byte == 0 { break }
            end += 1
        }
        let string = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[position ..< end]), as: UTF8.self)
        position = end + 1
        return string
    }
}
