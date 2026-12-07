@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import ARM64InstructionDecoding

/// What Capstone computed for one instruction's operands, copied out of the
/// instruction it lent: the values an address operand is read from.
struct CapstoneAddressOperands {
    /// A memory operand: its base and index registers' presence and its
    /// displacement.
    struct Memory {
        let hasBase: Bool
        let hasIndex: Bool
        let displacement: Int64
    }

    let mnemonic: String
    /// The last immediate operand: a branch's or a call's target, the address
    /// `adr` or `adrp` builds — absolute, as Capstone computes it from the
    /// instruction's address.
    let lastImmediate: Int64?
    /// The last memory operand. A literal load's has no base and its
    /// displacement is the absolute address read (`ldr x0, 0x2bc0`).
    let memory: Memory?
    /// A post-indexed access reads at its base, before the displacement is
    /// added.
    let isPostIndex: Bool
    /// An SVE access, whose displacement counts vector lengths (`mul vl`),
    /// not bytes.
    let scalesByVectorLength: Bool
}

/// The address one instruction's operands make, as ``OperandAddressTracking``
/// works it out.
struct TrackedOperandAddress {
    let address: UInt64
    let role: OperandAddress.Role
    /// Whether a string literal lying at the address names it: not for an
    /// address built by subtracting.
    var mayNameAString = true
}

/// Works out, instruction by instruction, the address each one's operands
/// make, with the scanner's register rules (`ReferenceScanner.scanFunction`):
/// the same ``RegisterFile``, the same instructions read by hand to decide
/// what each writes, the caller-saved registers forgotten at a call, state
/// carried to a forward branch's target and met where paths join, and
/// nothing known at a loop's head or after a transfer no branch here
/// targets. What the scan and this tracking agree on is what makes a
/// disassembly's addresses and the scan's references line up.
///
/// The addresses themselves are Capstone's: a branch's target, the address
/// `adr` / `adrp` builds, a literal load's address. A register's built
/// address comes from them.
///
/// `adrp` makes no address operand of its own: the instruction completing
/// it does — `add` builds the whole address (`.materialized`), a load reads
/// at its page plus the displacement (`.load`) — as the scanner records the
/// reference where the address is complete.
///
/// Beyond the loads the scanner reads, any load through a register holding
/// a built address — `ldp`, `ldrb`, a vector `ldr` — reads at that address,
/// and any literal load at its own. A store through such a register writes
/// there (`.store`), by the same rule; it changes no register the tracking
/// follows except a base it writes back, which the scanner's rule for every
/// other instruction forgets (`RegisterFile.forgetRegistersWritten(by:)`).
///
/// An address built by subtracting names no string, by the scanner's rule
/// (`ReferenceScanner`'s `noteAddress`): Swift keeps a large string literal
/// as its address less 32, which may lie in another string, and the `add`
/// before has named the literal already.
struct OperandAddressTracking {
    /// The mnemonics of the loads whose base register plus displacement is
    /// the address read. Prefetches and the atomics that read and write at
    /// once (`ldadd`, `swp`, `cas`) are left out.
    static let loadMnemonics: Set<String> = [
        "ldr", "ldrb", "ldrh", "ldrsb", "ldrsh", "ldrsw",
        "ldur", "ldurb", "ldurh", "ldursb", "ldursh", "ldursw",
        "ldp", "ldpsw", "ldnp",
        "ldraa", "ldrab",
        "ldar", "ldarb", "ldarh", "ldapr", "ldaprb", "ldaprh",
        "ldapur", "ldapurb", "ldapurh", "ldapursb", "ldapursh", "ldapursw",
        "ldxr", "ldxrb", "ldxrh", "ldaxr", "ldaxrb", "ldaxrh", "ldxp", "ldaxp",
    ]

    /// The mnemonics of the stores whose base register plus displacement is
    /// the address written, the counterparts of ``loadMnemonics``.
    static let storeMnemonics: Set<String> = [
        "str", "strb", "strh",
        "stur", "sturb", "sturh",
        "stp", "stnp",
        "stlr", "stlrb", "stlrh",
        "stlur", "stlurb", "stlurh",
        "stxr", "stxrb", "stxrh", "stlxr", "stlxrb", "stlxrh", "stxp", "stlxp",
    ]

    private let registers = RegisterFile()
    private let start: UInt64
    private let end: UInt64

    private var pendingTargets: [UInt64] = []
    private var pendingSnapshots: [RegisterFile.Snapshot] = []
    private var pendingCursor = 0
    private var loopHeaders: [UInt64] = []
    private var loopHeaderCursor = 0
    private var previousInstructionTransfers = false

    /// - Parameters:
    ///   - start: The function's start.
    ///   - words: Every word of the function, data in code included.
    init(start: UInt64, words: [UInt32]) {
        self.start = start
        self.end = start + UInt64(words.count) * 4
        for (wordIndex, word) in words.enumerated() {
            let address = start &+ UInt64(wordIndex * 4)
            guard let target = ARM64InstructionWord.branchTarget(word, at: address) ?? ARM64InstructionWord.conditionalBranchTarget(word, at: address),
                  target >= start, target <= address
            else { continue }
            loopHeaders.append(target)
        }
        loopHeaders.sort()
    }

    /// Steps over the instruction `word` at `address`, and answers the
    /// address its operands make. Called for every word of the function in
    /// order, except those in a data-in-code range, which the scanner steps
    /// over too; `operands` is `nil` for a word Capstone did not decode,
    /// which still writes registers but makes no address.
    mutating func step(word: UInt32, at address: UInt64, operands: CapstoneAddressOperands?) -> TrackedOperandAddress? {
        enter(address, afterTransfer: previousInstructionTransfers)
        previousInstructionTransfers = false

        if ARM64InstructionWord.callTarget(word, at: address) != nil {
            registers.clobberCallerSavedRegisters()
            return operands.flatMap(Self.immediateAddress).map { TrackedOperandAddress(address: $0, role: .callTarget) }
        } else if let target = ARM64InstructionWord.branchTarget(word, at: address) {
            previousInstructionTransfers = true
            if target >= start, target < end, target > address { carry(to: target) }
            return operands.flatMap(Self.immediateAddress).map { TrackedOperandAddress(address: $0, role: .branchTarget) }
        } else if let materialization = ARM64InstructionWord.addressMaterialization(word, at: address) {
            let builtAddress = operands.flatMap(Self.immediateAddress) ?? materialization.address
            registers.setAddress(builtAddress, of: materialization.destination)
            guard operands != nil, !materialization.isPageAddress else { return nil }
            return TrackedOperandAddress(address: builtAddress, role: .materialized)
        } else if let arithmetic = ARM64InstructionWord.addImmediate(word) {
            registers.add(arithmetic.addend, to: arithmetic.source, into: arithmetic.destination)
            guard operands != nil else { return nil }
            return registers.builtAddress(of: arithmetic.destination).map { TrackedOperandAddress(address: $0, role: .materialized, mayNameAString: arithmetic.addend >= 0) }
        } else if let load = ARM64InstructionWord.load(word) {
            // Read before the load overwrites its base, as `ldr x8, [x8]` does.
            let read = memoryAddress(of: word, operands: operands)
            registers.load(into: load.destination, base: load.base, displacement: load.displacement, writesBack: load.writesBack)
            return read
        } else if ARM64InstructionWord.wordLoad(word) != nil || ARM64InstructionWord.wordLoadLiteral(word, at: address) != nil {
            let read = memoryAddress(of: word, operands: operands)
            registers.forgetRegistersWritten(by: word)
            return read
        } else if let literal = ARM64InstructionWord.loadLiteral(word, at: address) {
            registers.load(into: literal.destination, fromSlotAt: literal.slotAddress)
            return memoryAddress(of: word, operands: operands)
        } else if let move = ARM64InstructionWord.moveRegister(word) {
            registers.copy(move.source, to: move.destination)
            return nil
        } else if let wide = ARM64InstructionWord.moveWide(word) {
            registers.moveWide(into: wide.destination, immediate: wide.immediate, shift: wide.shift, keepsOtherBits: wide.keepsOtherBits)
            return nil
        } else if let branch = ARM64InstructionWord.registerBranch(word) {
            if branch.isCall {
                registers.clobberCallerSavedRegisters()
            } else {
                previousInstructionTransfers = true
            }
            return nil
        } else if let target = ARM64InstructionWord.conditionalBranchTarget(word, at: address) {
            if target >= start, target < end, target > address { carry(to: target) }
            return operands.flatMap(Self.immediateAddress).map { TrackedOperandAddress(address: $0, role: .branchTarget) }
        } else if ARM64InstructionWord.isReturn(word) {
            previousInstructionTransfers = true
            return nil
        } else {
            let read = memoryAddress(of: word, operands: operands)
            registers.forgetRegistersWritten(by: word)
            return read
        }
    }

    /// The instruction's last immediate operand, as an address.
    private static func immediateAddress(of operands: CapstoneAddressOperands) -> UInt64? {
        operands.lastImmediate.map { UInt64(bitPattern: $0) }
    }

    /// The address a load reads or a store writes: a literal load's own, or
    /// the base register's built address plus the displacement — the base
    /// alone when post-indexed. Nothing for a base the registers do not know,
    /// for an index register, or for an access counted in vector lengths.
    private func memoryAddress(of word: UInt32, operands: CapstoneAddressOperands?) -> TrackedOperandAddress? {
        guard let operands, let memory = operands.memory else { return nil }
        if !memory.hasBase, !memory.hasIndex {
            return TrackedOperandAddress(address: UInt64(bitPattern: memory.displacement), role: .literalLoad)
        }
        guard memory.hasBase, !memory.hasIndex, !operands.scalesByVectorLength else { return nil }
        let role: OperandAddress.Role
        if Self.loadMnemonics.contains(operands.mnemonic) {
            role = .load
        } else if Self.storeMnemonics.contains(operands.mnemonic) {
            role = .store
        } else {
            return nil
        }
        // Every load with a base register encodes it in bits 5–9.
        let base = Int((word >> 5) & 0x1F)
        guard let baseAddress = registers.builtAddress(of: base) else { return nil }
        let address = operands.isPostIndex ? baseAddress : ARM64InstructionWord.adding(memory.displacement, to: baseAddress)
        return TrackedOperandAddress(address: address, role: role)
    }

    // MARK: - Branches

    /// Carries what the registers hold to a forward branch's target, met
    /// with what other branches carried there (`ReferenceScanner.carry(to:)`).
    private mutating func carry(to target: UInt64) {
        let snapshot = registers.snapshot()
        var lower = pendingCursor
        var upper = pendingTargets.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if pendingTargets[middle] < target { lower = middle + 1 } else { upper = middle }
        }
        if lower < pendingTargets.count, pendingTargets[lower] == target {
            pendingSnapshots[lower].meet(snapshot)
        } else {
            pendingTargets.insert(target, at: lower)
            pendingSnapshots.insert(snapshot, at: lower)
        }
    }

    /// Sets the registers up for the instruction at `instructionAddress`
    /// from the paths reaching it (`ReferenceScanner.enter(_:afterTransfer:)`):
    /// the branches that carried state here, falling through unless the
    /// instruction before was an unconditional transfer — after which,
    /// with no branch here, the caller-saved registers are unknown — and
    /// nothing known about a loop's back edge.
    private mutating func enter(_ instructionAddress: UInt64, afterTransfer: Bool) {
        while pendingCursor < pendingTargets.count, pendingTargets[pendingCursor] < instructionAddress { pendingCursor += 1 }
        if pendingCursor < pendingTargets.count, pendingTargets[pendingCursor] == instructionAddress {
            if afterTransfer {
                registers.restore(pendingSnapshots[pendingCursor])
            } else {
                registers.meet(pendingSnapshots[pendingCursor])
            }
            pendingCursor += 1
        } else if afterTransfer {
            registers.clobberCallerSavedRegisters()
        }
        while loopHeaderCursor < loopHeaders.count, loopHeaders[loopHeaderCursor] < instructionAddress { loopHeaderCursor += 1 }
        if loopHeaderCursor < loopHeaders.count, loopHeaders[loopHeaderCursor] == instructionAddress {
            registers.clobberCallerSavedRegisters()
        }
    }
}
