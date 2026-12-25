import Foundation

/// Where to patch a compiled library, for a test that turns it into a
/// malformed one. Every `bytes` here is a thin 64-bit Mach-O file.
extension CompiledFixtureCopies {
    /// A stream of the `LC_DYLD_INFO(_ONLY)` command, by where the command
    /// keeps the stream's file offset; its size follows.
    package enum DyldInfoStream: Int, Sendable {
        case rebase = 8
        case bind = 16
    }

    /// The file offset of the load command of the segment `name`.
    package static func segmentCommandOffset(named name: String, in bytes: Data) throws -> Int {
        let segmentCommand: UInt32 = 0x19
        for (command, commandOffset) in loadCommands(in: bytes) where command == segmentCommand {
            let nameBytes = bytes[commandOffset + 8 ..< commandOffset + 24].prefix { $0 != 0 }
            if String(decoding: nameBytes, as: UTF8.self) == name {
                return commandOffset
            }
        }
        throw Failure(description: "no segment \(name)")
    }

    /// The position of the segment `name` among the segments, which is how a
    /// fixup opcode names it.
    package static func segmentIndex(named name: String, in bytes: Data) throws -> UInt8 {
        let commandOffset = try segmentCommandOffset(named: name, in: bytes)
        return UInt8(loadCommands(in: bytes).filter { $0.command == 0x19 && $0.offset < commandOffset }.count)
    }

    /// Appends `opcodes` to the file and makes them its `stream`.
    package static func replaceDyldInfoStream(_ stream: DyldInfoStream, with opcodes: [UInt8], in bytes: inout Data) throws {
        let dyldInformation: Set<UInt32> = [0x22, 0x8000_0022]
        guard let commandOffset = loadCommands(in: bytes).first(where: { dyldInformation.contains($0.command) })?.offset else {
            throw Failure(description: "no LC_DYLD_INFO load command")
        }
        write(UInt32(bytes.count), at: commandOffset + stream.rawValue, in: &bytes)
        write(UInt32(opcodes.count), at: commandOffset + stream.rawValue + 4, in: &bytes)
        bytes.append(contentsOf: opcodes)
    }

    /// `value` as fixup opcodes spell a number.
    package static func unsignedLEB128(_ value: UInt64) -> [UInt8] {
        var encoded: [UInt8] = []
        var remaining = value
        repeat {
            let lowBits = UInt8(remaining & 0x7F)
            remaining >>= 7
            encoded.append(remaining == 0 ? lowBits : lowBits | 0x80)
        } while remaining != 0
        return encoded
    }

    private static func loadCommands(in bytes: Data) -> [(command: UInt32, offset: Int)] {
        func loadUInt32(at offset: Int) -> UInt32 {
            bytes[offset ..< offset + 4].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        }
        var commands: [(command: UInt32, offset: Int)] = []
        var commandOffset = 32
        for _ in 0 ..< Int(loadUInt32(at: 16)) {
            commands.append((loadUInt32(at: commandOffset), commandOffset))
            commandOffset += Int(loadUInt32(at: commandOffset + 4))
        }
        return commands
    }
}
