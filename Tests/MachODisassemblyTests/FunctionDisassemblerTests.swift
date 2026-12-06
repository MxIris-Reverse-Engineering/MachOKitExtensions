import Foundation
import Testing
import MachOKit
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
        #expect(instructions.allSatisfy { !$0.isData && $0.operandAddress == nil })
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

    /// An address where no function starts is refused, even inside one.
    @Test func anAddressThatStartsNoFunctionIsRefused() throws {
        let (machO, images, table) = try DisassemblyFixture.imagesAndTable()
        let start = try DisassemblyFixture.address(ofSymbolNamed: "_withUndecodableWord", in: machO)
        #expect(throws: FunctionDisassemblyError.noFunctionStart(at: start + 4)) {
            try FunctionDisassembler(images: images).instructions(ofFunctionAt: start + 4, in: table)
        }
    }
}
