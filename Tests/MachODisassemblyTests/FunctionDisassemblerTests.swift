import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import MachODisassembly

/// `FunctionDisassembler` decodes one function: every word once, in order,
/// with `.long` for data and for what Capstone cannot decode.
@Suite(.enabled(if: DisassemblyFixture.isSupported, "the fixture is linked for arm64"))
struct FunctionDisassemblerTests {
    private static func instructions(ofFunctionNamed name: String) throws -> [DecodedInstruction] {
        let (machO, images, table) = try DisassemblyFixture.imagesAndTable()
        let start = try DisassemblyFixture.address(ofSymbolNamed: name, in: machO)
        return try FunctionDisassembler(images: images).instructions(ofFunctionAt: start, in: table)
    }

    /// A compiled function decodes word for word as `otool -tv` reads it:
    /// the same addresses and the same mnemonics, and no word is data.
    @Test func decodesEveryInstructionOfAFixtureFunction() throws {
        let (machO, images, table) = try DisassemblyFixture.imagesAndTable()
        let start = try DisassemblyFixture.address(ofSymbolNamed: "_compiledFunction", in: machO)
        let instructions = try FunctionDisassembler(images: images).instructions(ofFunctionAt: start, in: table)
        let functionIndex = try #require(table.functionIndex(containing: start))
        let end = table.end(ofFunctionAt: functionIndex)

        #expect(instructions.map(\.address) == Array(stride(from: start, to: end, by: 4)))
        #expect(instructions.allSatisfy { !$0.isData })
        #expect(instructions.contains { $0.mnemonic == "bl" }, "the function calls compiledCallee")

        let otoolInstructions = try OtoolListing.instructions(ofFunctionNamed: "_compiledFunction", inFileAt: DisassemblyFixture.libraryURL())
        try #require(!otoolInstructions.isEmpty)
        #expect(instructions.map(\.address) == otoolInstructions.map(\.address))
        #expect(instructions.map(\.mnemonic) == otoolInstructions.map(\.mnemonic))
    }

    /// A word of a data-in-code range is printed as `.long` and never handed
    /// to Capstone, though both such words of the fixture encode
    /// instructions; decoding resumes right after the range.
    @Test func dataInCodeWordsPrintAsLong() throws {
        let (machO, images, table) = try DisassemblyFixture.imagesAndTable()
        let start = try DisassemblyFixture.address(ofSymbolNamed: "_withDataInCode", in: machO)
        try #require(table.isInDataInCode(start + 8), "the linker kept no data-in-code range")
        let instructions = try FunctionDisassembler(images: images).instructions(ofFunctionAt: start, in: table)

        try #require(instructions.map(\.mnemonic) == ["mov", "b", ".long", ".long", "ret"])
        #expect(instructions.map(\.isData) == [false, false, true, true, false])
        #expect(instructions[2].word == 0xD65F_03C0)
        #expect(instructions[2].operandText == "0xd65f03c0")
        #expect(instructions[3].operandText == "0xaa0103e0")
        #expect(instructions.map(\.address) == Array(stride(from: start, to: start + 20, by: 4)))
    }

    /// A word Capstone cannot decode is printed as `.long`, and the words
    /// after it still decode.
    @Test func undecodableWordsPrintAsLongAndDecodingContinues() throws {
        let instructions = try Self.instructions(ofFunctionNamed: "_withUndecodableWord")

        try #require(instructions.map(\.mnemonic) == ["mov", ".long", "add", "ret"])
        #expect(instructions.map(\.isData) == [false, true, false, false])
        #expect(instructions[1].word == 0xFFFF_FFFF)
        #expect(instructions[1].operandText == "0xffffffff")
        #expect(instructions[2].operandText == "x0, x0, #3")
    }

    /// Apple's AMX instructions decode, and do not stop decoding.
    @Test func appleProprietaryInstructionsDecode() throws {
        let instructions = try Self.instructions(ofFunctionNamed: "_withAppleProprietaryInstructions")

        try #require(instructions.map(\.mnemonic) == ["ldx", "set", "mov", "ret"])
        #expect(instructions[0].operandText == "x0")
        #expect(instructions.allSatisfy { !$0.isData })
    }

    /// A start the symbol table puts below `__text` — an executable's
    /// `__mh_execute_header`, filed under `__text` at the Mach header — is a
    /// start of the table like any other, and the scanner reads it: it
    /// decodes, from the header up to the next start. It was refused as no
    /// function start, the lookup asking first that the address lie in
    /// `__text`.
    @Test func aStartBelowTextDecodes() throws {
        let (_, images, table) = try DisassemblyFixture.imagesAndTable(ofFileAt: DisassemblyFixture.executableURL())
        let headerAddress = table.headerAddress
        try #require(headerAddress < table.textStart)
        let headerIndex = try #require(table.starts.firstIndex(of: headerAddress), "the table holds no start at the Mach header")
        let end = table.end(ofFunctionAt: headerIndex)

        let instructions = try FunctionDisassembler(images: images).instructions(ofFunctionAt: headerAddress, in: table)

        #expect(instructions.map(\.address) == Array(stride(from: headerAddress, to: end, by: 4)))
        #expect(instructions.first?.word == 0xFEED_FACF, "the first word is the Mach header's magic")
    }

    /// A start the symbol table puts past `__text`'s end, the table's last,
    /// has no extent — the table ends its last function at `__text`'s end —
    /// and decodes to nothing, as the scanner reads nothing there.
    @Test func aLastStartPastTextDecodesToNothing() throws {
        let executable = try DisassemblyFixture.executableURL()
        let textEnd = try DisassemblyFixture.imagesAndTable(ofFileAt: executable).table.textEnd
        let movedStart = textEnd + 0x10
        let copy = try CompiledFixtureCopies.patchedCopy(of: executable) { bytes, file in
            try Self.moveSymbol(named: "_main", to: movedStart, in: &bytes, file: file)
        }
        let (_, images, table) = try DisassemblyFixture.imagesAndTable(ofFileAt: copy)
        try #require(table.starts.last == movedStart, "the moved symbol is not the table's last start")

        #expect(try FunctionDisassembler(images: images).instructions(ofFunctionAt: movedStart, in: table).isEmpty)
    }

    /// Rewrites the value of the symbol `name` of the thin file `bytes`.
    private static func moveSymbol(named name: String, to address: UInt64, in bytes: inout Data, file: MachOFile) throws {
        let symbolTable = try #require(file.loadCommands.info(of: LoadCommand.symtab))
        let symbolOffset = Int(symbolTable.layout.symoff)
        let stringOffset = Int(symbolTable.layout.stroff)
        for index in 0 ..< Int(symbolTable.layout.nsyms) {
            let entryOffset = symbolOffset + index * MemoryLayout<nlist_64>.size
            let nameIndex = bytes[entryOffset ..< entryOffset + 4].withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            let nameStart = stringOffset + nameIndex
            let nameEnd = bytes[nameStart...].firstIndex(of: 0) ?? nameStart
            guard String(decoding: bytes[nameStart ..< nameEnd], as: UTF8.self) == name else { continue }
            CompiledFixtureCopies.write(address, at: entryOffset + 8, in: &bytes)
            return
        }
        throw CompiledFixtureCopies.Failure(description: "no \(name) symbol")
    }

    /// A table of another image set is refused: the places of its operand
    /// addresses would be read from whatever image the disassembler's own set
    /// holds at the table's index. Two sets read from the same file hold the
    /// same image, and one's table decodes through the other.
    @Test func aTableOfAnotherImageSetIsRefused() throws {
        let (machO, libraryImages, libraryTable) = try DisassemblyFixture.imagesAndTable()
        let (_, executableImages, _) = try DisassemblyFixture.imagesAndTable(ofFileAt: DisassemblyFixture.executableURL())
        let start = try DisassemblyFixture.address(ofSymbolNamed: "_compiledFunction", in: machO)

        #expect(throws: FunctionDisassemblyError.functionTableOfAnotherImageSet(imageIndex: 0)) {
            try FunctionDisassembler(images: executableImages).instructions(ofFunctionAt: start, in: libraryTable)
        }

        let (_, sameFileImages, _) = try DisassemblyFixture.imagesAndTable()
        let throughSameFile = try FunctionDisassembler(images: sameFileImages).instructions(ofFunctionAt: start, in: libraryTable)
        let throughOwnSet = try FunctionDisassembler(images: libraryImages).instructions(ofFunctionAt: start, in: libraryTable)
        #expect(throughSameFile.map(\.mnemonic) == throughOwnSet.map(\.mnemonic))
        #expect(throughSameFile.map { $0.operandAddress?.address } == throughOwnSet.map { $0.operandAddress?.address })
    }

    /// An address where no function starts is refused, even inside one.
    @Test func anAddressThatStartsNoFunctionIsRefused() throws {
        let (machO, images, table) = try DisassemblyFixture.imagesAndTable()
        let start = try DisassemblyFixture.address(ofSymbolNamed: "_withUndecodableWord", in: machO)
        #expect(throws: FunctionDisassemblyError.noFunctionStart(at: start + 4)) {
            try FunctionDisassembler(images: images).instructions(ofFunctionAt: start + 4, in: table)
        }
    }
}
