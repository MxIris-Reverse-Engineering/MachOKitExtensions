import Foundation
import Testing
import MachOKit
@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import MachODisassembly
@_spi(Internals) import ARM64InstructionDecoding

/// Each instruction carries the address its operands make — a branch's or a
/// call's target, the address `adr` or an `adrp` and its completing `add`
/// build, the address a load reads — and where that address lies, tracked
/// with the scanner's own register rules.
@Suite(.enabled(if: OperandAddressFixture.isSupported, "the fixture is arm64 assembly"))
struct OperandAddressTrackingTests {
    private struct DisassembledFixtureFunction {
        let machO: MachOFile
        let table: ImageFunctionTable
        let start: UInt64
        let instructions: [DecodedInstruction]

        func instruction(at offset: UInt64) throws -> DecodedInstruction {
            try #require(instructions.first { $0.address == start + offset })
        }

        func address(ofSymbolNamed name: String) throws -> UInt64 {
            try DisassemblyFixture.address(ofSymbolNamed: name, in: machO)
        }

        func range(ofSection sectionName: String, inSegment segmentName: String) throws -> Range<UInt64> {
            try OperandAddressFixture.range(ofSection: sectionName, inSegment: segmentName, of: machO)
        }
    }

    private static func disassemble(_ name: String, slotSectionNames: Set<String> = []) throws -> DisassembledFixtureFunction {
        let (machO, images, table) = try OperandAddressFixture.imagesAndTable()
        let start = try DisassemblyFixture.address(ofSymbolNamed: name, in: machO)
        let instructions = try FunctionDisassembler(images: images, slotSectionNames: slotSectionNames).instructions(ofFunctionAt: start, in: table)
        return DisassembledFixtureFunction(machO: machO, table: table, start: start, instructions: instructions)
    }

    // MARK: - adrp completed

    /// `adrp` carries nothing; the `add` completing it carries the whole
    /// address, materialized.
    @Test func adrpCompletedByAddIsMaterialized() throws {
        let function = try Self.disassemble("_buildsString")
        let pageInstruction = try function.instruction(at: 0)
        let completingInstruction = try function.instruction(at: 4)
        let strings = try function.range(ofSection: "__cstring", inSegment: "__TEXT")

        #expect(pageInstruction.mnemonic == "adrp")
        #expect(pageInstruction.operandAddress == nil)
        let operandAddress = try #require(completingInstruction.operandAddress)
        #expect(operandAddress.role == .materialized)
        #expect(operandAddress.address == strings.lowerBound)
        #expect(try function.instruction(at: 8).operandAddress == nil, "ret makes no address")
    }

    /// `adr` builds the whole address in one instruction, which carries it,
    /// materialized.
    @Test func adrIsMaterialized() throws {
        let function = try Self.disassemble("_buildsAddressWithAdr")
        let addressInstruction = try function.instruction(at: 0)

        #expect(addressInstruction.mnemonic == "adr")
        let operandAddress = try #require(addressInstruction.operandAddress)
        #expect(operandAddress.role == .materialized)
        #expect(operandAddress.address == function.start + 8)
    }

    /// A load through the page `adrp` built reads the slot at the page plus
    /// the displacement; through an address `add` completed, `ldrsw` and
    /// `ldp` read at that address plus theirs.
    @Test func adrpCompletedByLoadIsALoadFromTheSlot() throws {
        let slotFunction = try Self.disassemble("_loadsGlobalOffsetTableSlot")
        let globalOffsetTable = try slotFunction.range(ofSection: "__got", inSegment: "__DATA_CONST")
        #expect(try slotFunction.instruction(at: 0).operandAddress == nil)
        let slotLoad = try #require(try slotFunction.instruction(at: 4).operandAddress)
        #expect(slotLoad.role == .load)
        #expect(slotLoad.address == globalOffsetTable.lowerBound)

        let variableFunction = try Self.disassemble("_loadsVariables")
        let variable = try variableFunction.address(ofSymbolNamed: "_variable")
        let pair = try variableFunction.address(ofSymbolNamed: "_pair")
        let variableLoad = try #require(try variableFunction.instruction(at: 4).operandAddress)
        #expect(variableLoad.role == .load)
        #expect(variableLoad.address == variable)
        let pairAddress = try #require(try variableFunction.instruction(at: 12).operandAddress)
        #expect(pairAddress.role == .materialized)
        #expect(pairAddress.address == pair)
        let wordLoad = try variableFunction.instruction(at: 16)
        #expect(wordLoad.mnemonic == "ldrsw")
        #expect(wordLoad.operandAddress?.role == .load)
        #expect(wordLoad.operandAddress?.address == pair + 4)
        let pairLoad = try variableFunction.instruction(at: 20)
        #expect(pairLoad.mnemonic == "ldp")
        #expect(pairLoad.operandAddress?.role == .load)
        #expect(pairLoad.operandAddress?.address == pair + 16)
    }

    /// A store through a register holding a known address carries the
    /// address it writes; a post-indexed one writes at its base and writes
    /// the base back, which forgets it.
    @Test func storesThroughAKnownAddressCarryIt() throws {
        let function = try Self.disassemble("_storesVariables")
        let variable = try function.address(ofSymbolNamed: "_variable")
        let pair = try function.address(ofSymbolNamed: "_pair")

        #expect(try function.instruction(at: 0).operandAddress == nil)
        let variableStore = try function.instruction(at: 4)
        #expect(variableStore.mnemonic == "str")
        let variableAddress = try #require(variableStore.operandAddress)
        #expect(variableAddress.role == .store)
        #expect(variableAddress.address == variable)
        guard case .data(let variableSymbol) = variableAddress.place.content else {
            Issue.record("a stored variable lies in no data: \(variableAddress.place.content)")
            return
        }
        #expect(variableSymbol?.name == "_variable")
        #expect(variableSymbol?.offset == 0)
        #expect(variableAddress.place.sectionName == "__data")

        #expect(try function.instruction(at: 12).operandAddress?.role == .materialized)
        let pairStore = try function.instruction(at: 16)
        #expect(pairStore.mnemonic == "stp")
        let pairAddress = try #require(pairStore.operandAddress)
        #expect(pairAddress.role == .store)
        #expect(pairAddress.address == pair + 16)
        guard case .data(let pairSymbol) = pairAddress.place.content else {
            Issue.record("a stored pair lies in no data: \(pairAddress.place.content)")
            return
        }
        #expect(pairSymbol?.name == "_pair")
        #expect(pairSymbol?.offset == 16)

        let postIndexedStore = try function.instruction(at: 20)
        #expect(postIndexedStore.operandAddress?.role == .store)
        #expect(postIndexedStore.operandAddress?.address == pair)
        let storeAfterWriteBack = try function.instruction(at: 24)
        #expect(storeAfterWriteBack.mnemonic == "str")
        #expect(storeAfterWriteBack.operandAddress == nil)
    }

    /// A literal load carries the address it reads, as Capstone computed it
    /// and as the hand decoder the scanner uses reads it.
    @Test func literalLoadsCarryTheirAddress() throws {
        let function = try Self.disassemble("_loadsLiterals")
        let doublewordAddress = (function.start + 12 + 7) & ~UInt64(7)
        let doublewordLoad = try function.instruction(at: 0)
        let wordLoad = try function.instruction(at: 4)

        #expect(doublewordLoad.operandAddress?.role == .literalLoad)
        #expect(doublewordLoad.operandAddress?.address == doublewordAddress)
        #expect(doublewordLoad.operandAddress?.address == ARM64InstructionWord.loadLiteral(doublewordLoad.word, at: doublewordLoad.address)?.slotAddress)
        #expect(wordLoad.operandAddress?.role == .literalLoad)
        #expect(wordLoad.operandAddress?.address == doublewordAddress + 8)
        #expect(wordLoad.operandAddress?.address == ARM64InstructionWord.wordLoadLiteral(wordLoad.word, at: wordLoad.address)?.slotAddress)
    }

    /// A literal `prfm` reads no register, and is no load the scanner
    /// follows; it still carries the address it prefetches.
    @Test func literalPrefetchesCarryTheirAddress() throws {
        let function = try Self.disassemble("_prefetchesLiteral")
        let prefetch = try function.instruction(at: 0)

        #expect(prefetch.mnemonic == "prfm")
        let operandAddress = try #require(prefetch.operandAddress)
        #expect(operandAddress.role == .literalLoad)
        #expect(operandAddress.address == (function.start + 8 + 7) & ~UInt64(7))
    }

    /// Every branch and call carries Capstone's target: the same address the
    /// hand decoder computes, a call's role `.callTarget`, every other's
    /// `.branchTarget`.
    @Test func callsAndBranchesCarryCapstonesTarget() throws {
        let function = try Self.disassemble("_callsAndBranches")
        let callee = try function.address(ofSymbolNamed: "_callee")
        let joinAddress = function.start + 20
        let expected: [(mnemonic: String, role: OperandAddress.Role, address: UInt64?)] = [
            ("cbz", .branchTarget, joinAddress),
            ("tbnz", .branchTarget, joinAddress),
            ("b.eq", .branchTarget, joinAddress),
            ("bl", .callTarget, callee),
            // `malloc`'s stub, checked below.
            ("bl", .callTarget, nil),
            ("b", .branchTarget, callee),
        ]
        try #require(function.instructions.count == expected.count)
        for (instruction, expectation) in zip(function.instructions, expected) {
            #expect(instruction.mnemonic == expectation.mnemonic)
            let operandAddress = try #require(instruction.operandAddress, "\(instruction.mnemonic) at 0x\(String(instruction.address, radix: 16))")
            #expect(operandAddress.role == expectation.role)
            if let address = expectation.address { #expect(operandAddress.address == address) }
            let handDecodedTarget = ARM64InstructionWord.callTarget(instruction.word, at: instruction.address)
                ?? ARM64InstructionWord.branchTarget(instruction.word, at: instruction.address)
                ?? ARM64InstructionWord.conditionalBranchTarget(instruction.word, at: instruction.address)
            #expect(operandAddress.address == handDecodedTarget)
        }
        let stubCall = try #require(function.instructions[4].operandAddress)
        #expect(function.table.symbolStubRanges.contains { $0.contains(stubCall.address) })
    }

    /// A call forgets the caller-saved registers: the page built into `x8`
    /// before it completes to nothing after it, the one in `x19` to the
    /// address.
    @Test func callsClobberCallerSavedRegisters() throws {
        let function = try Self.disassemble("_callsClobber")
        let strings = try function.range(ofSection: "__cstring", inSegment: "__TEXT")
        let callerSavedCompletion = try function.instruction(at: 12)
        let calleeSavedCompletion = try function.instruction(at: 16)

        #expect(callerSavedCompletion.mnemonic == "add")
        #expect(callerSavedCompletion.operandAddress == nil)
        #expect(calleeSavedCompletion.operandAddress?.role == .materialized)
        #expect(calleeSavedCompletion.operandAddress?.address == strings.lowerBound)
    }

    /// After an unconditional transfer, an instruction no branch of the
    /// function lands on is reached from elsewhere: the caller-saved
    /// registers are unknown there, the callee-saved ones kept.
    @Test func anInstructionAfterATransferForgetsCallerSavedRegisters() throws {
        let function = try Self.disassemble("_forgetsAfterTransfer")
        let strings = try function.range(ofSection: "__cstring", inSegment: "__TEXT")
        let callerSavedCompletion = try function.instruction(at: 12)
        let calleeSavedCompletion = try function.instruction(at: 16)

        #expect(try function.instruction(at: 8).mnemonic == "b")
        #expect(callerSavedCompletion.mnemonic == "add")
        #expect(callerSavedCompletion.operandAddress == nil)
        #expect(calleeSavedCompletion.operandAddress?.role == .materialized)
        #expect(calleeSavedCompletion.operandAddress?.address == strings.lowerBound)
    }

    /// Where paths meet, a register keeps its address only when every path
    /// put the same one there; a loop's head knows nothing of its back edge.
    @Test func aMergePointKeepsOnlyWhatEveryPathAgreesOn() throws {
        let disagreeing = try Self.disassemble("_mergesDisagreeingPaths")
        let disagreeingLoad = try disagreeing.instruction(at: 28)
        #expect(disagreeingLoad.mnemonic == "ldr")
        #expect(disagreeingLoad.operandAddress == nil)

        let agreeing = try Self.disassemble("_mergesAgreeingPaths")
        let variable = try agreeing.address(ofSymbolNamed: "_variable")
        let agreeingLoad = try agreeing.instruction(at: 16)
        #expect(agreeingLoad.mnemonic == "ldr")
        #expect(agreeingLoad.operandAddress?.role == .load)
        #expect(agreeingLoad.operandAddress?.address == variable)

        let loop = try Self.disassemble("_loadsInALoop")
        let loopLoad = try loop.instruction(at: 8)
        #expect(loopLoad.mnemonic == "ldr")
        #expect(loopLoad.operandAddress == nil)
    }

    // MARK: - Places

    /// Every address carries where it lies: a function, a stub and where it
    /// leads, a slot, a string, data with its nearest symbol.
    @Test func everyAddressHasAPlace() throws {
        let calls = try Self.disassemble("_callsAndBranches")
        let callee = try calls.address(ofSymbolNamed: "_callee")
        guard case .function(let calleeIndex) = try #require(calls.instructions[3].operandAddress).place.content else {
            Issue.record("a call to callee lies in no function")
            return
        }
        #expect(calls.table.starts[calleeIndex] == callee)
        guard case .function(let joinIndex) = try #require(calls.instructions[0].operandAddress).place.content else {
            Issue.record("a branch inside the function lies in no function")
            return
        }
        #expect(calls.table.starts[joinIndex] == calls.start)
        let stubCall = try #require(calls.instructions[4].operandAddress)
        guard case .trampoline(let hops, let stubTarget) = stubCall.place.content else {
            Issue.record("a call to malloc's stub lies in no stub: \(stubCall.place.content)")
            return
        }
        #expect(hops == [stubCall.address])
        // The fixture is read alone: the stub's slot binds to a libSystem
        // nobody loaded, so the stub leads to the name it imports.
        guard case .importedSymbol(let importedName) = stubTarget else {
            Issue.record("malloc's stub leads elsewhere: \(stubTarget)")
            return
        }
        #expect(String(cString: importedName) == "_malloc")

        let slotLoad = try #require(try Self.disassemble("_loadsGlobalOffsetTableSlot").instruction(at: 4).operandAddress)
        guard case .slot = slotLoad.place.content else {
            Issue.record("a load from the GOT lies in no slot: \(slotLoad.place.content)")
            return
        }
        #expect(slotLoad.place.sectionName == "__got")

        let string = try #require(try Self.disassemble("_buildsString").instruction(at: 4).operandAddress)
        guard case .string(.cString(let characters)) = string.place.content else {
            Issue.record("a C string's address lies in no string: \(string.place.content)")
            return
        }
        #expect(characters == OperandAddressFixture.greeting)

        let variableLoad = try #require(try Self.disassemble("_loadsVariables").instruction(at: 4).operandAddress)
        guard case .data(let nearestSymbol) = variableLoad.place.content else {
            Issue.record("a variable lies in no data: \(variableLoad.place.content)")
            return
        }
        #expect(nearestSymbol?.name == "_variable")
        #expect(nearestSymbol?.offset == 0)
        #expect(variableLoad.place.imageIndex == 0)
        #expect(variableLoad.place.sectionName == "__data")
    }

    /// An address built by subtracting names no string, by the scanner's
    /// rule: Swift keeps a large string literal as its address less 32,
    /// which may lie in another string, and the `add` before has named the
    /// literal. Nor does the symbol opening the string section name it. A
    /// string starting at that same address, built with `add`, is still
    /// named — whichever of the two the function reaches first.
    @Test func aSubtractedAddressNamesNoString() throws {
        let function = try Self.disassemble("_buildsSwiftStringObject")
        let literal = try #require(try function.instruction(at: 4).operandAddress)
        let stringBelow = try #require(try function.instruction(at: 16).operandAddress)
        try #require(stringBelow.address == literal.address - 32, "the fixture lays the 32-byte string right below the literal")

        guard case .string(.cString(let literalCharacters)) = literal.place.content else {
            Issue.record("the literal's address lies in no string: \(literal.place.content)")
            return
        }
        #expect(literalCharacters == OperandAddressFixture.swiftLiteral)

        for offset: UInt64 in [8, 20] {
            let stringObject = try #require(try function.instruction(at: offset).operandAddress)
            #expect(stringObject.role == .materialized)
            #expect(stringObject.address == stringBelow.address)
            guard case .data(nearestSymbol: .none) = stringObject.place.content else {
                Issue.record("the address subtracted at +\(offset) reads as \(stringObject.place.content)")
                continue
            }
        }

        guard case .string(.cString(let characters)) = stringBelow.place.content else {
            Issue.record("the string below the literal, built with add, reads as \(stringBelow.place.content)")
            return
        }
        #expect(characters == OperandAddressFixture.stringBelowSwiftLiteral)
    }

    /// A section the core does not know holds slots reads as data, and as
    /// slots once a language layer names it.
    @Test func aLanguageLayersSlotSectionsReadAsSlots() throws {
        let unnamed = try #require(try Self.disassemble("_loadsReferenceSlot").instruction(at: 4).operandAddress)
        #expect(unnamed.role == .load)
        guard case .data = unnamed.place.content else {
            Issue.record("a slot of a section nobody named reads as \(unnamed.place.content)")
            return
        }

        let named = try #require(try Self.disassemble("_loadsReferenceSlot", slotSectionNames: ["__ref_slots"]).instruction(at: 4).operandAddress)
        #expect(named.address == unnamed.address)
        guard case .slot = named.place.content else {
            Issue.record("a slot of a named section reads as \(named.place.content)")
            return
        }
        #expect(named.place.sectionName == "__ref_slots")
    }

    /// Standalone files each keep their own unslid addresses: an address
    /// one file's code makes and no segment of that file holds is no
    /// address of another file that happens to hold the same unslid one. It
    /// was looked up in the whole set, as a cache image's call into another
    /// image is, and read as the other file's data.
    @Test func anAddressPastAStandaloneFileIsReadInNoOtherFile() throws {
        let (pastTheImage, _, images, table) = try OverlappingFilesFixture.imagesAndTable()
        let start = try DisassemblyFixture.address(ofSymbolNamed: "_branchesPastTheImage", in: pastTheImage)
        let target = start + OverlappingFilesFixture.branchDistance
        try #require(images.place(ofUnslid: target, inImageAt: 1).imageIndex == 1)
        guard case .data = images.place(ofUnslid: target, inImageAt: 1).content else {
            Issue.record("the other library does not hold the branch's target, so the test proves nothing")
            return
        }

        let instructions = try FunctionDisassembler(images: images).instructions(ofFunctionAt: start, in: table)
        let branch = try #require(instructions.first)
        #expect(branch.mnemonic == "b")
        let operandAddress = try #require(branch.operandAddress)
        #expect(operandAddress.address == target)
        #expect(operandAddress.place.imageIndex != 1, "read in the other file: \(operandAddress.place.content)")
        guard case .unmapped = operandAddress.place.content else {
            Issue.record("a target past its own file reads as \(operandAddress.place.content)")
            return
        }
    }
}
