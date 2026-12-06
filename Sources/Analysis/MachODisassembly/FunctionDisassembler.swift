@_spi(Internals) import MachOCodeReferences
internal import Capstone

/// Why a function could not be disassembled.
@_spi(Internals)
public enum FunctionDisassemblyError: Error, Sendable, Hashable, CustomStringConvertible {
    /// No function of the table starts at the address.
    case noFunctionStart(at: UInt64)
    /// The function's instructions are not mapped in the image's memory.
    case unreadableInstructions(functionStart: UInt64)
    /// Capstone refused to create an AArch64 engine: it was built without the
    /// AARCH64 backend, or rejected the options.
    case decoderUnavailable(reason: String)

    @_spi(Internals) public var description: String {
        switch self {
        case .noFunctionStart(let address):
            "no function starts at 0x\(String(address, radix: 16))"
        case .unreadableInstructions(let functionStart):
            "the instructions of the function at 0x\(String(functionStart, radix: 16)) cannot be read"
        case .decoderUnavailable(let reason):
            "Capstone cannot decode AArch64: \(reason)"
        }
    }
}

/// Decodes one function's machine code with Capstone.
///
/// Every word of the function becomes one ``DecodedInstruction``, in address
/// order: Capstone's mnemonic and operand text for an instruction, `.long`
/// for a word of a data-in-code range — never handed to Capstone — and for a
/// word Capstone cannot decode, after which decoding goes on. Apple's
/// proprietary instructions (AMX) decode: the engine runs in Capstone's
/// `appleProprietary` mode, without which decoding would stop at the first of
/// them.
///
/// A function runs from its start to the table's next start, so the padding
/// between two functions is printed at the end of the first.
@_spi(Internals)
public struct FunctionDisassembler: Sendable {
    @_spi(Internals) public let images: CodeImageSet

    @_spi(Internals) public init(images: CodeImageSet) {
        self.images = images
    }

    /// The instructions of the function that starts at `start`, through the
    /// table's end of that function.
    ///
    /// - Parameters:
    ///   - start: The unslid address of a function start of `table`.
    ///   - table: The function table of the image holding the function.
    @_spi(Internals) public func instructions(
        ofFunctionAt start: UInt64,
        in table: ImageFunctionTable
    ) throws -> [DecodedInstruction] {
        guard let functionIndex = table.functionIndex(containing: start), table.starts[functionIndex] == start else {
            throw FunctionDisassemblyError.noFunctionStart(at: start)
        }
        let end = table.end(ofFunctionAt: functionIndex)
        let wordCount = Int((end - start) / 4)
        guard wordCount > 0 else { return [] }
        guard let instructionPointer = table.instructionPointer(at: start, count: wordCount) else {
            throw FunctionDisassemblyError.unreadableInstructions(functionStart: start)
        }
        // Copied at once: the bytes are the image's, read through the table.
        let bytes = [UInt8](UnsafeRawBufferPointer(start: instructionPointer, count: wordCount * 4))
        let words = (0 ..< wordCount).map { wordIndex in
            let offset = wordIndex * 4
            return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }

        let disassembler: Disassembler<AArch64>
        do {
            disassembler = try Disassembler<AArch64>(mode: .appleProprietary, skipData: SkipData())
        } catch {
            throw FunctionDisassemblyError.decoderUnavailable(reason: String(describing: error))
        }

        var instructions: [DecodedInstruction] = []
        instructions.reserveCapacity(wordCount)
        var wordIndex = 0
        while wordIndex < wordCount {
            let address = start + UInt64(wordIndex) * 4
            if table.isInDataInCode(address) {
                instructions.append(.data(at: address, word: words[wordIndex]))
                wordIndex += 1
                continue
            }
            // A run of words outside every data-in-code range, decoded in one pass.
            var runEnd = wordIndex + 1
            while runEnd < wordCount, !table.isInDataInCode(start + UInt64(runEnd) * 4) {
                runEnd += 1
            }
            let runBytes = Array(bytes[(wordIndex * 4) ..< (runEnd * 4)])
            disassembler.forEachInstruction(in: runBytes, address: address) { instruction in
                let instructionAddress = instruction.address
                let word = words[Int((instructionAddress - start) / 4)]
                if instruction.isData || instruction.isIllegal {
                    instructions.append(.data(at: instructionAddress, word: word))
                } else {
                    instructions.append(DecodedInstruction(
                        address: instructionAddress,
                        word: word,
                        mnemonic: instruction.mnemonic,
                        operandText: instruction.operandsText,
                        isData: false,
                        operandAddress: nil
                    ))
                }
            }
            // Capstone skips what it cannot decode four bytes at a time, so the
            // pass covers the run; should it ever stop short, the rest is data.
            let decodedEnd = instructions.last.map { Int(($0.address - start) / 4) + 1 } ?? wordIndex
            for remainingIndex in max(decodedEnd, wordIndex) ..< runEnd {
                instructions.append(.data(at: start + UInt64(remainingIndex) * 4, word: words[remainingIndex]))
            }
            wordIndex = runEnd
        }
        return instructions
    }
}
