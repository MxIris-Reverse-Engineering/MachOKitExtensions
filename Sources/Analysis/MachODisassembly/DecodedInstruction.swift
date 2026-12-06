@_spi(Internals) import MachOCodeReferences

/// One decoded instruction of a function, or one word of it that is no
/// instruction.
///
/// Neither this nor ``OperandAddress`` is `Hashable`: the place an address
/// lies in (`AddressPlace`) carries tuples and resolved call targets that are
/// not.
@_spi(Internals)
public struct DecodedInstruction: Sendable {
    /// The unslid address of the instruction.
    @_spi(Internals) public let address: UInt64

    /// The instruction's 32-bit word.
    @_spi(Internals) public let word: UInt32

    /// Capstone's mnemonic, or `.long` for a word in a data-in-code range or
    /// one Capstone cannot decode.
    @_spi(Internals) public let mnemonic: String

    /// Capstone's operand text, unchanged; for a `.long`, the word as eight
    /// hexadecimal digits, `0x00201220`, the way `otool` prints a word it
    /// cannot decode.
    @_spi(Internals) public let operandText: String

    /// Whether the word is printed as data: it lies in a data-in-code range,
    /// or Capstone cannot decode it, or decodes it to an instruction the
    /// architecture forbids.
    @_spi(Internals) public let isData: Bool

    /// The address the instruction's operands make, and where it lies; `nil`
    /// for an instruction that makes none.
    @_spi(Internals) public let operandAddress: OperandAddress?

    @_spi(Internals) public init(address: UInt64, word: UInt32, mnemonic: String, operandText: String, isData: Bool, operandAddress: OperandAddress?) {
        self.address = address
        self.word = word
        self.mnemonic = mnemonic
        self.operandText = operandText
        self.isData = isData
        self.operandAddress = operandAddress
    }

    /// The mnemonic a word printed as data carries.
    @_spi(Internals) public static let dataMnemonic = ".long"

    /// A word printed as data.
    static func data(at address: UInt64, word: UInt32) -> DecodedInstruction {
        DecodedInstruction(
            address: address,
            word: word,
            mnemonic: dataMnemonic,
            operandText: "0x" + hexadecimalDigits(of: word),
            isData: true,
            operandAddress: nil
        )
    }

    /// `word` as eight lowercase hexadecimal digits.
    private static func hexadecimalDigits(of word: UInt32) -> String {
        let digits = String(word, radix: 16)
        return String(repeating: "0", count: 8 - digits.count) + digits
    }
}

/// An address an instruction's operands make: the target of a branch or a
/// call, an address `adr` or `adrp` and its completing instruction build, or
/// the address a load reads from or a store writes to.
@_spi(Internals)
public struct OperandAddress: Sendable {
    @_spi(Internals) public enum Role: Sendable, Hashable {
        /// `b`, `b.cond`, `cbz`, `cbnz`, `tbz`, `tbnz`.
        case branchTarget
        /// `bl`.
        case callTarget
        /// `adr`, or `adrp` completed by `add`.
        case materialized
        /// A load from an address `adrp` built: the slot or variable read.
        case load
        /// `ldr` (literal).
        case literalLoad
        /// A write to memory through a base register holding a known
        /// address — `str*`, `stur*`, `stp`, `stnp`, and the release and
        /// exclusive stores — the variable written: the base's address plus
        /// the displacement, the base's alone when post-indexed. Never with
        /// an index register, never an SVE store.
        case store
    }

    /// The unslid address.
    @_spi(Internals) public let address: UInt64
    @_spi(Internals) public let role: Role
    /// What lies at `address`.
    @_spi(Internals) public let place: AddressPlace

    @_spi(Internals) public init(address: UInt64, role: Role, place: AddressPlace) {
        self.address = address
        self.role = role
        self.place = place
    }
}
