import Foundation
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
    /// The function table is not one of the disassembler's image set: the
    /// set holds no image at the table's index, or another image than the
    /// table's.
    case functionTableOfAnotherImageSet(imageIndex: Int)

    @_spi(Internals) public var description: String {
        switch self {
        case .noFunctionStart(let address):
            "no function starts at 0x\(String(address, radix: 16))"
        case .unreadableInstructions(let functionStart):
            "the instructions of the function at 0x\(String(functionStart, radix: 16)) cannot be read"
        case .decoderUnavailable(let reason):
            "Capstone cannot decode AArch64: \(reason)"
        case .functionTableOfAnotherImageSet(let imageIndex):
            "the function table of image \(imageIndex) is not of the disassembler's image set"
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
/// An instruction whose operands make an address carries it
/// (``DecodedInstruction/operandAddress``): a branch's or a call's target, the
/// address `adr` or an `adrp` and its completing `add` build, the address a
/// load reads — worked out with the cross-reference scanner's register rules
/// (`OperandAddressTracking`) — and what lies there, as
/// `CodeImageSet.place(ofUnslid:inImageAt:slotSectionNames:mayNameAString:)`
/// tells it; an address built by subtracting names no string there.
///
/// A function runs from its start to the table's next start, so the padding
/// between two functions is printed at the end of the first.
@_spi(Internals)
public struct FunctionDisassembler: Sendable {
    @_spi(Internals) public let images: CodeImageSet

    /// The sections, besides the GOT and the lazy pointers, whose words are
    /// pointer slots: what a language layer reads as slots
    /// (`__objc_selrefs`, `__objc_classrefs` …). An address in one of them
    /// lies on a `.slot`; in any other data section, on `.data`.
    @_spi(Internals) public let slotSectionNames: Set<String>

    @_spi(Internals) public init(images: CodeImageSet, slotSectionNames: Set<String> = []) {
        self.images = images
        self.slotSectionNames = slotSectionNames
    }

    /// The instructions of the function that starts at `start`, through the
    /// table's end of that function.
    ///
    /// - Parameters:
    ///   - start: The unslid address of a function start of `table`.
    ///   - table: The function table of the image holding the function,
    ///     made by `images` or by an image set holding the same image at the
    ///     same index: what its operand addresses lie on is read from
    ///     `images` at `table.imageIndex`. Any other table is refused
    ///     (``FunctionDisassemblyError/functionTableOfAnotherImageSet(imageIndex:)``),
    ///     its image told from the set's by path, header address and slide.
    @_spi(Internals) public func instructions(
        ofFunctionAt start: UInt64,
        in table: ImageFunctionTable
    ) throws -> [DecodedInstruction] {
        guard Self.holds(table.image, at: table.imageIndex, in: images) else {
            throw FunctionDisassemblyError.functionTableOfAnotherImageSet(imageIndex: table.imageIndex)
        }
        // Looked up among the starts themselves, not by the function
        // containing the address: the symbol table may put a start outside
        // `__text` (`__mh_execute_header`, at the Mach header), which the
        // scanner reads all the same.
        guard let functionIndex = Self.index(ofStart: start, in: table.starts) else {
            throw FunctionDisassemblyError.noFunctionStart(at: start)
        }
        // A last start past `__text`'s end has no extent, as the scanner
        // reads it.
        let end = table.end(ofFunctionAt: functionIndex)
        guard end > start else { return [] }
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
        // What Capstone computed for each instruction's operands, by the
        // instruction's index; `nil` for data.
        var operandsOfInstructions: [CapstoneAddressOperands?] = []
        instructions.reserveCapacity(wordCount)
        operandsOfInstructions.reserveCapacity(wordCount)
        func appendData(at address: UInt64, word: UInt32) {
            instructions.append(.data(at: address, word: word))
            operandsOfInstructions.append(nil)
        }
        var wordIndex = 0
        while wordIndex < wordCount {
            let address = start + UInt64(wordIndex) * 4
            if table.isInDataInCode(address) {
                appendData(at: address, word: words[wordIndex])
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
                    appendData(at: instructionAddress, word: word)
                } else {
                    instructions.append(DecodedInstruction(
                        address: instructionAddress,
                        word: word,
                        mnemonic: instruction.mnemonic,
                        operandText: instruction.operandsText,
                        isData: false,
                        operandAddress: nil
                    ))
                    operandsOfInstructions.append(Self.addressOperands(of: instruction))
                }
            }
            // Capstone skips what it cannot decode four bytes at a time, so the
            // pass covers the run; should it ever stop short, the rest is data.
            let decodedEnd = instructions.last.map { Int(($0.address - start) / 4) + 1 } ?? wordIndex
            for remainingIndex in max(decodedEnd, wordIndex) ..< runEnd {
                appendData(at: start + UInt64(remainingIndex) * 4, word: words[remainingIndex])
            }
            wordIndex = runEnd
        }

        // Every word once, in order: the words of data-in-code ranges are
        // stepped over, as the scanner steps over them.
        var tracking = OperandAddressTracking(start: start, words: words)
        // Kept apart by whether a string may name the place: an address
        // built by subtracting may be one an `add` builds too, where a
        // string starts.
        var places: [PlaceQuery: AddressPlace] = [:]
        for instructionIndex in instructions.indices {
            let instruction = instructions[instructionIndex]
            if table.isInDataInCode(instruction.address) { continue }
            guard let operandAddress = tracking.step(word: instruction.word, at: instruction.address, operands: operandsOfInstructions[instructionIndex]) else { continue }
            let query = PlaceQuery(address: operandAddress.address, mayNameAString: operandAddress.mayNameAString)
            let operandPlace = places[query] ?? self.place(of: query, from: table)
            places[query] = operandPlace
            instructions[instructionIndex] = DecodedInstruction(
                address: instruction.address,
                word: instruction.word,
                mnemonic: instruction.mnemonic,
                operandText: instruction.operandText,
                isData: instruction.isData,
                operandAddress: OperandAddress(address: operandAddress.address, role: operandAddress.role, place: operandPlace)
            )
        }
        return instructions
    }

    /// What lies at the unslid `address` an instruction of `table`'s image
    /// makes: read in that image first, and — for an image of a dyld shared
    /// cache only — wherever the set maps it when the image does not, as a
    /// cache image's call into another image or onto a trampoline between
    /// images. The images of a cache share one unslid address space; every
    /// other image keeps its own — standalone files, and an image loaded
    /// outside the cache — so an address no segment of such an image holds
    /// is no other image's, though another may hold the same unslid one.
    private func place(of query: PlaceQuery, from table: ImageFunctionTable) -> AddressPlace {
        let placeInImage = images.place(ofUnslid: query.address, inImageAt: table.imageIndex, slotSectionNames: slotSectionNames, mayNameAString: query.mayNameAString)
        guard case .unmapped = placeInImage.content, table.image.isInSharedCache else { return placeInImage }
        return images.place(ofUnslid: query.address, slotSectionNames: slotSectionNames, mayNameAString: query.mayNameAString)
    }

    /// An address whose place is asked, and whether a string lying there may
    /// name it (``TrackedOperandAddress/mayNameAString``).
    private struct PlaceQuery: Hashable {
        let address: UInt64
        let mayNameAString: Bool
    }

    /// Whether `images` holds `image` at `imageIndex`. A `CodeImage` has no
    /// identity of its own; the path, the header address and the slide tell
    /// apart the images of one set, and an image from those of another.
    private static func holds(_ image: CodeImage, at imageIndex: Int, in images: CodeImageSet) -> Bool {
        guard images.images.indices.contains(imageIndex) else { return false }
        let imageOfSet = images.images[imageIndex]
        return imageOfSet.path == image.path && imageOfSet.headerAddress == image.headerAddress && imageOfSet.slide == image.slide
    }

    /// The index of `start` in the sorted `starts`, when it is one of them.
    private static func index(ofStart start: UInt64, in starts: [UInt64]) -> Int? {
        var lower = 0
        var upper = starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if starts[middle] < start { lower = middle + 1 } else { upper = middle }
        }
        return lower < starts.count && starts[lower] == start ? lower : nil
    }

    /// The values of `instruction`'s operands an address is read from.
    private static func addressOperands(of instruction: borrowing InstructionView<AArch64>) -> CapstoneAddressOperands {
        let operands = instruction.operands
        let memory = operands.last { $0.memory != nil }?.memory
        return CapstoneAddressOperands(
            mnemonic: instruction.mnemonic,
            lastImmediate: operands.last { $0.immediateValue != nil }?.immediateValue,
            memory: memory.map { CapstoneAddressOperands.Memory(hasBase: $0.base != .invalid, hasIndex: $0.index != nil, displacement: $0.displacement) },
            isPostIndex: instruction.writesBackBaseRegister && instruction.isPostIndex,
            scalesByVectorLength: instruction.operandsText.contains("mul vl")
        )
    }
}
