/// Code the linker or the dyld cache builder put between a call and its
/// callee, recognized by its shape.
///
/// Four shapes exist:
///
/// - **A stub that loads its target from a GOT slot.** A standalone binary's
///   `__stubs` entry is `adrp x16, page` / `ldr x16, [x16, #offset]` /
///   `br x16` — or `nop` / `ldr x16, <slot>` / `br x16` where ld64 found the
///   slot within a megabyte, a shape MachOKit's stub reader reads no slot
///   from; an arm64e `__auth_stubs` entry, and the stubs a dyld cache shares
///   between all of its images (macOS 27, iOS 27), are `adrp x17, page` /
///   `add x17, x17, #offset` / `ldr x16, [x17]` / `braa x16, x17`.
/// - **A stub island**, which computes its target outright and loads
///   nothing: `adrp x16, page` / `add x16, x16, #offset` / `br x16`. The cache
///   builder places these between images when a `bl` cannot reach across the
///   cache's subcaches; islands may chain.
/// - **A far jump**, an island whose target lies more than the 4 GB away an
///   `adrp` reaches (device caches of iOS 27): `adr x16, near` /
///   `mov x17, #distance` / `add x16, x16, x17, lsl #21` / `br x16`, with
///   `sub` toward a lower address. The distance counts units of 2 MB.
/// - **An Objective-C selector stub shared by the whole cache** (macOS 27,
///   iOS 27): `adrp x1, page` / `add x1, x1, #offset` / `b <objc_msgSend>`.
///   `x1` receives the selector string itself, so the stub names the message.
///   A cache carries one such stub per selector per subcache, so the selector
///   string's address — not the stub's — identifies the message.
///
/// The image's own `__objc_stubs` entries (`adrp x1` / `ldr x1, [x1, #selref]`
/// / `adrp x16` / `ldr x16, [x16, #objc_msgSend]` / `br x16`) are read through
/// MachOKit's `objcStubs(in:)`, not here.
@_spi(Internals) public enum ARM64Trampoline: Equatable, Sendable {
    /// The trampoline loads its target from the slot at `slotAddress`.
    case slotLoad(slotAddress: UInt64)
    /// The trampoline jumps to `target`, which it computes without a load.
    case computed(target: UInt64)
    /// A shared selector stub: the selector string lies at
    /// `selectorAddress`, and the stub branches to `messageSendAddress`.
    case selectorStub(selectorAddress: UInt64, messageSendAddress: UInt64)

    /// How many instruction words the longest shape occupies.
    @_spi(Internals) public static let maximumInstructionCount = 4

    /// Recognizes the trampoline whose first instructions are `words`,
    /// located at `address`. `words` may hold more instructions than the
    /// shape needs.
    @_spi(Internals) public init?(words: some Collection<UInt32>, at address: UInt64) {
        let instructions = Array(words.prefix(Self.maximumInstructionCount))
        if instructions.count >= 3,
           let page = ARM64InstructionWord.addressMaterialization(instructions[0], at: address), page.destination == 1,
           let offset = ARM64InstructionWord.addImmediate(instructions[1]), offset.destination == 1, offset.source == 1,
           let messageSendAddress = ARM64InstructionWord.branchTarget(instructions[2], at: address &+ 8) {
            self = .selectorStub(
                selectorAddress: ARM64InstructionWord.adding(offset.addend, to: page.address),
                messageSendAddress: messageSendAddress
            )
            return
        }

        // A GOT stub or an island: address arithmetic, then a load or a jump
        // through the register the arithmetic produced. A load counts only
        // when the very next instruction jumps through what it loaded: a
        // function that starts by loading a global — a Swift field offset —
        // begins the same way and then uses the value.
        //
        // A far jump's distance is kept apart from the addresses: a number is
        // neither a place to jump to nor one to load from. One left over is
        // no distance: the code sets an argument on its way, and is a
        // function of its own rather than a trampoline. So does code that
        // leaves an address in an argument register it does not jump through:
        // `return handler.function(&handler)`.
        var registerValues: [Int: UInt64] = [:]
        var distances: [Int: UInt64] = [:]
        var loadedSlot: (register: Int, slotAddress: UInt64)?
        for (index, word) in instructions.enumerated() {
            let instructionAddress = address &+ UInt64(index * 4)
            if let loadedSlot {
                guard let branch = ARM64InstructionWord.registerBranch(word), !branch.isCall, branch.target == loadedSlot.register, distances.isEmpty,
                      !Self.setsArgument(registerValues, jumpingThrough: branch.target) else { return nil }
                self = .slotLoad(slotAddress: loadedSlot.slotAddress)
                return
            }
            if let materialization = ARM64InstructionWord.addressMaterialization(word, at: instructionAddress) {
                registerValues[materialization.destination] = materialization.address
                distances[materialization.destination] = nil
            } else if let arithmetic = ARM64InstructionWord.addImmediate(word) {
                guard let source = registerValues[arithmetic.source] else { return nil }
                registerValues[arithmetic.destination] = ARM64InstructionWord.adding(arithmetic.addend, to: source)
                distances[arithmetic.destination] = nil
            } else if let load = ARM64InstructionWord.load(word) {
                guard !load.writesBack, let base = registerValues[load.base] else { return nil }
                loadedSlot = (load.destination, ARM64InstructionWord.adding(load.displacement, to: base))
            } else if let literal = ARM64InstructionWord.loadLiteral(word, at: instructionAddress) {
                loadedSlot = (literal.destination, literal.slotAddress)
            } else if let branch = ARM64InstructionWord.registerBranch(word), !branch.isCall {
                guard let target = registerValues[branch.target], distances.isEmpty,
                      !Self.setsArgument(registerValues, jumpingThrough: branch.target) else { return nil }
                self = .computed(target: target)
                return
            } else if let distance = ARM64InstructionWord.moveWide(word), !distance.keepsOtherBits {
                registerValues[distance.destination] = nil
                distances[distance.destination] = UInt64(distance.immediate) << UInt64(distance.shift)
            } else if let arithmetic = Self.shiftedRegisterArithmetic(word) {
                guard let source = registerValues[arithmetic.source], let distance = distances.removeValue(forKey: arithmetic.distance) else { return nil }
                let shiftedDistance = distance << arithmetic.shift
                registerValues[arithmetic.destination] = arithmetic.subtracts ? source &- shiftedDistance : source &+ shiftedDistance
                distances[arithmetic.destination] = nil
            } else if word != ARM64InstructionWord.noOperation {
                return nil
            }
        }
        return nil
    }

    /// Whether an argument register, `x0` to `x7`, other than the one the
    /// code jumps through is left holding an address the code made.
    private static func setsArgument(_ registerValues: [Int: UInt64], jumpingThrough register: Int) -> Bool {
        registerValues.keys.contains { $0 <= 7 && $0 != register }
    }

    /// `add xd, xn, xm{, lsl #shift}` and `sub xd, xn, xm{, lsl #shift}` on
    /// 64-bit registers.
    private static func shiftedRegisterArithmetic(_ word: UInt32) -> (destination: Int, source: Int, distance: Int, shift: UInt64, subtracts: Bool)? {
        let opcode = word & 0xFFE0_0000
        guard opcode == 0x8B00_0000 || opcode == 0xCB00_0000 else { return nil }
        return (Int(word & 0x1F), Int((word >> 5) & 0x1F), Int((word >> 16) & 0x1F), UInt64((word >> 10) & 0x3F), opcode == 0xCB00_0000)
    }

    /// Reads the trampoline at `pointer`, the location in memory of the
    /// code whose address is `address`.
    @_spi(Internals) public init?(readingAt pointer: UnsafeRawPointer, address: UInt64) {
        var words: [UInt32] = []
        words.reserveCapacity(Self.maximumInstructionCount)
        for index in 0 ..< Self.maximumInstructionCount {
            words.append(UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)))
        }
        self.init(words: words, at: address)
    }
}
