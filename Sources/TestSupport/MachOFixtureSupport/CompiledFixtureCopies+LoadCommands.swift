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
        try placeDyldInfoStream(stream, at: UInt32(bytes.count), size: UInt32(opcodes.count), in: &bytes)
        bytes.append(contentsOf: opcodes)
    }

    /// Makes the load command say that `stream` lies at `offset`, whether or
    /// not the file reaches that far.
    package static func placeDyldInfoStream(_ stream: DyldInfoStream, at offset: UInt32, size: UInt32, in bytes: inout Data) throws {
        let dyldInformation: Set<UInt32> = [0x22, 0x8000_0022]
        guard let commandOffset = loadCommands(in: bytes).first(where: { dyldInformation.contains($0.command) })?.offset else {
            throw Failure(description: "no LC_DYLD_INFO load command")
        }
        write(offset, at: commandOffset + stream.rawValue, in: &bytes)
        write(size, at: commandOffset + stream.rawValue + 4, in: &bytes)
    }

    /// Appends `trie` to the file and makes it its export trie.
    /// `__LINKEDIT` grows to hold it: a trie outside is read as none.
    package static func replaceExportTrie(with trie: [UInt8], in bytes: inout Data) throws {
        // Where each command keeps the trie's file offset; its size follows.
        let offsetFieldByCommand: [UInt32: Int] = [0x8000_0033: 8, 0x22: 40, 0x8000_0022: 40]
        guard let (field, commandOffset) = loadCommands(in: bytes).lazy.compactMap({ command in offsetFieldByCommand[command.command].map { ($0, command.offset) } }).first else {
            throw Failure(description: "no export trie")
        }
        write(UInt32(bytes.count), at: commandOffset + field, in: &bytes)
        write(UInt32(trie.count), at: commandOffset + field + 4, in: &bytes)
        bytes.append(contentsOf: trie)
        let linkEditCommand = try segmentCommandOffset(named: "__LINKEDIT", in: bytes)
        let linkEditFileOffset = bytes[linkEditCommand + 40 ..< linkEditCommand + 48].withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        let linkEditSize = UInt64(bytes.count) - linkEditFileOffset
        write((linkEditSize + 0x3FFF) & ~0x3FFF, at: linkEditCommand + 32, in: &bytes)
        write(linkEditSize, at: linkEditCommand + 48, in: &bytes)
    }

    /// An export trie of one symbol, whose node holds `terminal`: its flags
    /// and what they call for.
    package static func exportTrie(exporting name: String, terminal: [UInt8]) -> [UInt8] {
        let edge = [0, 1] + Array(name.utf8) + [0]
        return edge + [UInt8(edge.count + 1)] + unsignedLEB128(UInt64(terminal.count)) + terminal + [0]
    }

    /// Adds `commands` after the file's load commands; the library has to be
    /// linked with a header pad that has room for them.
    package static func appendLoadCommands(_ commands: [[UInt8]], in bytes: inout Data) {
        func loadUInt32(at offset: Int) -> UInt32 {
            bytes[offset ..< offset + 4].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        }
        let commandCount = loadUInt32(at: 16)
        let commandsSize = loadUInt32(at: 20)
        let addedBytes = commands.flatMap { $0 }
        let end = 32 + Int(commandsSize)
        bytes.replaceSubrange(end ..< end + addedBytes.count, with: addedBytes)
        write(commandCount + UInt32(commands.count), at: 16, in: &bytes)
        write(commandsSize + UInt32(addedBytes.count), at: 20, in: &bytes)
    }

    /// A universal file whose only slice is the thin file at `library`, so
    /// that the slice does not start where the file does.
    package static func universalFile(ofSlice library: URL) throws -> URL {
        let slice = try Data(contentsOf: library)
        let sliceStart = 0x4000
        var bytes = Data(count: sliceStart)
        // fat_header and one fat_arch, big-endian; the CPU is the slice's.
        let cpu = slice[4 ..< 12].withUnsafeBytes { ($0.loadUnaligned(as: UInt32.self), $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        for (index, field) in [0xCAFE_BABE, 1, cpu.0, cpu.1, UInt32(sliceStart), UInt32(slice.count), 14].enumerated() {
            withUnsafeBytes(of: field.bigEndian) { bytes.replaceSubrange(index * 4 ..< index * 4 + 4, with: $0) }
        }
        bytes.append(slice)
        let file = try FixtureTemporaryDirectory.makeDirectory(named: "UniversalFixture").appendingPathComponent(library.lastPathComponent)
        try bytes.write(to: file)
        return file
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
