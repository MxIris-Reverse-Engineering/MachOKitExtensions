import Foundation

/// Why a function's unwind tables could not be read.
@_spi(Internals)
public enum UnwindTableError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The image set holds no image at the index.
    case noImage(at: Int)
    /// The image's `__unwind_info` is not laid out as its header says: a
    /// table lies past the section's end, or the version is not 1.
    case malformedUnwindInfo(reason: String)
    /// The `__eh_frame` entry the function's compact encoding names cannot
    /// be read: it, or its common information entry, runs past the section,
    /// or spells something this reader does not know.
    case malformedFrameDescriptionEntry(offset: Int, reason: String)
    /// The language-specific data area at the address runs past its section
    /// or contradicts itself.
    case malformedLanguageSpecificDataArea(address: UInt64, reason: String)
    /// A pointer is encoded in a way this reader does not apply: a
    /// `DW_EH_PE_*` byte other than absolute, PC-relative and
    /// function-relative values of the standard sizes, or an indirect pointer
    /// where only a direct one is meaningful.
    case unsupportedPointerEncoding(UInt8)

    @_spi(Internals) public var description: String {
        switch self {
        case .noImage(let index):
            "the image set holds no image \(index)"
        case .malformedUnwindInfo(let reason):
            "malformed __unwind_info: \(reason)"
        case .malformedFrameDescriptionEntry(let offset, let reason):
            "malformed __eh_frame entry at offset 0x\(String(offset, radix: 16)): \(reason)"
        case .malformedLanguageSpecificDataArea(let address, let reason):
            "malformed language-specific data area at 0x\(String(address, radix: 16)): \(reason)"
        case .unsupportedPointerEncoding(let encoding):
            "unsupported pointer encoding 0x\(String(encoding, radix: 16))"
        }
    }
}
