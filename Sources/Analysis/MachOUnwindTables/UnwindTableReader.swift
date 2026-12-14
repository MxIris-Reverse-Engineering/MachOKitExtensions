import Foundation
import MachOKit
@_spi(Internals) import MachOCodeReferences

/// Where a function's language-specific data area lies, and which table
/// said so.
@_spi(Internals)
public struct LanguageSpecificDataAreaLocation: Sendable, Hashable {
    /// The table that names a function's language-specific data area.
    @_spi(Internals)
    public enum Source: Sendable, Hashable {
        /// The LSDA index of `__unwind_info`.
        case compactUnwind
        /// The frame description entry in `__eh_frame` the function's compact
        /// encoding names: a function unwound through DWARF.
        case frameDescriptionEntry
    }

    /// The unslid address of the language-specific data area.
    @_spi(Internals) public let address: UInt64
    @_spi(Internals) public let source: Source

    @_spi(Internals) public init(address: UInt64, source: Source) {
        self.address = address
        self.source = source
    }
}

/// Reads the unwind tables of an image set's images: where a function's
/// language-specific data area (LSDA) lies — the table of the exception
/// ranges its landing pads catch — and what it says.
///
/// A function's LSDA is named where the unwinder reads it: for a function
/// unwound through DWARF, whose compact encoding in `__TEXT,__unwind_info`
/// names its frame description entry in `__TEXT,__eh_frame`, by that entry;
/// for any other whose encoding carries `UNWIND_HAS_LSDA`, by the LSDA index
/// of `__unwind_info`, keyed by the function's start. An image linked without `__unwind_info` describes its
/// frames in `__eh_frame` alone, whose entries are then searched for the
/// function's. Knows no language: what a type-table entry names is the
/// caller's to say.
///
/// Nothing is cached: every call finds the image's sections and searches
/// their tables in place, which takes a few binary searches.
@_spi(Internals)
public struct UnwindTableReader: Sendable {
    @_spi(Internals) public let images: CodeImageSet

    @_spi(Internals) public init(images: CodeImageSet) {
        self.images = images
    }

    /// Where the language-specific data area of the function starting at
    /// `address` lies; `nil` when no table names an LSDA for a function
    /// starting there.
    ///
    /// - Parameters:
    ///   - address: The unslid address of the function's first instruction.
    ///   - imageIndex: The index in ``images`` of the image holding it.
    @_spi(Internals) public func languageSpecificDataAreaLocation(ofFunctionAt address: UInt64, inImageAt imageIndex: Int) throws(UnwindTableError) -> LanguageSpecificDataAreaLocation? {
        guard images.images.indices.contains(imageIndex) else { throw .noImage(at: imageIndex) }
        let image = images.images[imageIndex]
        guard address >= image.headerAddress, address - image.headerAddress <= UInt64(UInt32.max) else { return nil }
        let functionOffset = UInt32(address - image.headerAddress)
        guard let unwindInfo = sectionCursor(named: "__unwind_info", in: image) else {
            // Linked without compact unwind: every frame is described in
            // `__eh_frame`, which the unwinder then searches entry by entry.
            guard let exceptionFrameSection = sectionCursor(named: "__eh_frame", in: image) else { return nil }
            let frameDescriptionEntries = FrameDescriptionEntryReader(section: exceptionFrameSection)
            guard let entryOffset = try frameDescriptionEntries.entryOffset(ofFunctionAt: address),
                  let dataAreaAddress = try frameDescriptionEntries.languageSpecificDataAreaAddress(ofEntryAt: entryOffset, functionStart: address)
            else { return nil }
            return LanguageSpecificDataAreaLocation(address: dataAreaAddress, source: .frameDescriptionEntry)
        }
        let table = try CompactUnwindTable(bytes: unwindInfo.bytes, sectionAddress: unwindInfo.baseAddress)
        // A function compact unwind cannot describe has an encoding that
        // names its frame description entry, and the unwinder takes the
        // pointer from there — the linker lists such a function in the LSDA
        // index too, but that is not what unwinding reads.
        guard let entry = try table.entry(containingFunctionOffset: functionOffset) else { return nil }
        if let frameDescriptionEntryOffset = entry.encoding.frameDescriptionEntryOffset {
            guard let exceptionFrameSection = sectionCursor(named: "__eh_frame", in: image) else {
                throw .malformedUnwindInfo(reason: "a DWARF-mode encoding in an image without __eh_frame")
            }
            let frameDescriptionEntries = FrameDescriptionEntryReader(section: exceptionFrameSection)
            guard let dataAreaAddress = try frameDescriptionEntries.languageSpecificDataAreaAddress(ofEntryAt: frameDescriptionEntryOffset, functionStart: address) else { return nil }
            return LanguageSpecificDataAreaLocation(address: dataAreaAddress, source: .frameDescriptionEntry)
        }
        // The unwinder reads the LSDA index only for an encoding carrying
        // `UNWIND_HAS_LSDA` (libunwind's `getInfoFromCompactEncodingSection`).
        guard entry.encoding.hasLanguageSpecificDataArea,
              let dataAreaOffset = table.languageSpecificDataAreaOffset(ofFunctionAtOffset: functionOffset)
        else { return nil }
        return LanguageSpecificDataAreaLocation(address: image.unslidAddress(atHeaderOffset: Int(dataAreaOffset)), source: .compactUnwind)
    }

    /// The language-specific data area of the function starting at
    /// `address`, parsed; `nil` when the function has none
    /// (``languageSpecificDataAreaLocation(ofFunctionAt:inImageAt:)``).
    /// Throws when the area runs past its section, contradicts itself or
    /// encodes a pointer this reader does not apply.
    @_spi(Internals) public func languageSpecificDataArea(ofFunctionAt address: UInt64, inImageAt imageIndex: Int) throws(UnwindTableError) -> LanguageSpecificDataArea? {
        guard let location = try languageSpecificDataAreaLocation(ofFunctionAt: address, inImageAt: imageIndex) else { return nil }
        guard let cursor = sectionCursor(containing: location.address, in: images.images[imageIndex]) else {
            throw .malformedLanguageSpecificDataArea(address: location.address, reason: "no readable section of the image holds it")
        }
        return try LanguageSpecificDataArea(cursor: cursor, functionStart: address)
    }

    // MARK: - Sections

    /// A cursor over the `__TEXT` section `sectionName` of `image`; `nil`
    /// when the image has none or its bytes cannot be read.
    func sectionCursor(named sectionName: String, in image: CodeImage) -> ByteCursor? {
        guard let section = image.reader.sections64.first(where: { $0.segmentName == "__TEXT" && $0.sectionName == sectionName }) else { return nil }
        return cursor(over: section, in: image)
    }

    /// A cursor over the section of `image` holding `address`, positioned at
    /// it; `nil` when no section holds it or its bytes cannot be read.
    func sectionCursor(containing address: UInt64, in image: CodeImage) -> ByteCursor? {
        guard let section = image.reader.sections64.first(where: { address >= UInt64($0.address) && address - UInt64($0.address) < UInt64($0.size) }),
              let cursor = cursor(over: section, in: image)
        else { return nil }
        return cursor.moved(to: Int(address - UInt64(section.address)))
    }

    private func cursor(over section: Section64, in image: CodeImage) -> ByteCursor? {
        guard section.size > 0 else { return nil }
        let sectionAddress = UInt64(section.address)
        let runtimeAddress = image.runtimeAddress(ofUnslid: sectionAddress)
        guard images.isMapped(runtimeAddress: runtimeAddress, length: UInt(section.size)),
              let bytes = images.memory.bytes(at: runtimeAddress, length: section.size)
        else { return nil }
        return ByteCursor(bytes: bytes, baseAddress: sectionAddress)
    }
}
