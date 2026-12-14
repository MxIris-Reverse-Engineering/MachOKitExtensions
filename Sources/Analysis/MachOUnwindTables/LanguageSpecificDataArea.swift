import Foundation

/// A function's language-specific data area (LSDA): the table, in the
/// Itanium C++ ABI's `.gcc_except_table` format, of which ranges of its
/// instructions land at which landing pad when an exception unwinds through
/// them, and what each landing pad does with it.
///
/// The layout: a header — how landing-pad offsets are based (LPStart), how
/// type-table entries are encoded and where the type table ends (TType), how
/// call-site records are encoded and how long their table is — then the
/// call-site table, the action table right after it, and the type table,
/// whose entries are counted back from its end.
@_spi(Internals)
public struct LanguageSpecificDataArea: Sendable, Hashable {
    /// The unslid address of the data area.
    @_spi(Internals) public let address: UInt64
    /// Every call-site record, in table order, with or without a landing
    /// pad.
    @_spi(Internals) public let callSites: [CallSite]

    @_spi(Internals) public init(address: UInt64, callSites: [CallSite]) {
        self.address = address
        self.callSites = callSites
    }

    /// The data area in `bytes`, which start at `address` and run to the end
    /// of the section holding it, for the function starting at
    /// `functionStart`.
    @_spi(Internals) public init(parsing bytes: UnsafeRawBufferPointer, at address: UInt64, functionStart: UInt64) throws(UnwindTableError) {
        try self.init(cursor: ByteCursor(bytes: bytes, baseAddress: address), functionStart: functionStart)
    }

    /// The data area at `cursor`'s position.
    init(cursor dataAreaCursor: ByteCursor, functionStart: UInt64) throws(UnwindTableError) {
        let address = dataAreaCursor.address
        var cursor = dataAreaCursor
        func malformed(_ reason: String) -> UnwindTableError {
            .malformedLanguageSpecificDataArea(address: address, reason: reason)
        }

        guard let landingPadStartEncodingByte = cursor.read(UInt8.self) else { throw malformed("the header runs past the section") }
        let landingPadStartEncoding = PointerEncoding(rawValue: landingPadStartEncodingByte)
        var landingPadStart = functionStart
        if !landingPadStartEncoding.isOmitted {
            switch try cursor.readPointer(in: landingPadStartEncoding, functionStart: functionStart) {
            case .direct(let pointer): landingPadStart = pointer
            case .null: landingPadStart = 0
            case .indirect: throw .unsupportedPointerEncoding(landingPadStartEncodingByte)
            }
        }

        guard let typeTableEncodingByte = cursor.read(UInt8.self) else { throw malformed("the header runs past the section") }
        let typeTableEncoding = PointerEncoding(rawValue: typeTableEncodingByte)
        var typeTableEnd: Int?
        if !typeTableEncoding.isOmitted {
            guard let typeTableOffset = cursor.readUnsignedLEB128() else { throw malformed("the header runs past the section") }
            guard let end = ByteCursor.position(cursor.position, advancedBy: typeTableOffset) else { throw malformed("the type table ends past the address space") }
            typeTableEnd = end
        }

        guard let callSiteEncodingByte = cursor.read(UInt8.self),
              let callSiteTableLength = cursor.readUnsignedLEB128()
        else { throw malformed("the header runs past the section") }
        let callSiteEncoding = PointerEncoding(rawValue: callSiteEncodingByte)
        guard let callSiteTableEnd = ByteCursor.position(cursor.position, advancedBy: callSiteTableLength),
              cursor.contains(callSiteTableEnd - cursor.position, at: cursor.position)
        else {
            throw malformed("the call-site table runs past the section")
        }
        let actionTableStart = callSiteTableEnd

        var callSites: [CallSite] = []
        while cursor.position < callSiteTableEnd {
            let rangeOffset = try cursor.readValue(in: callSiteEncoding)
            let rangeLength = try cursor.readValue(in: callSiteEncoding)
            let landingPadOffset = try cursor.readValue(in: callSiteEncoding)
            guard let action = cursor.readUnsignedLEB128() else { throw malformed("a call-site record runs past the section") }
            guard cursor.position <= callSiteTableEnd else { throw malformed("a call-site record runs past the call-site table") }
            let actions = try Self.actions(
                startingAt: action,
                actionTableStart: actionTableStart,
                typeTableEnd: typeTableEnd,
                typeTableEncoding: typeTableEncoding,
                in: dataAreaCursor,
                functionStart: functionStart,
                malformed: malformed
            )
            let (rangeStart, startOverflows) = functionStart.addingReportingOverflow(rangeOffset)
            let (rangeEnd, endOverflows) = rangeStart.addingReportingOverflow(rangeLength)
            guard !startOverflows, !endOverflows else { throw malformed("a call-site range runs past the address space") }
            callSites.append(CallSite(
                addresses: rangeStart ..< rangeEnd,
                landingPad: landingPadOffset == 0 ? nil : landingPadStart &+ landingPadOffset,
                actions: actions
            ))
        }
        self.init(address: address, callSites: callSites)
    }

    /// The most actions a chain may hold before it is taken for a cycle.
    private static let maximumActionCount = 256

    /// The action chain a call-site record's action field starts: 0 is no
    /// action, any other value is one more than the offset of the first
    /// record into the action table. Each record is a type filter and the
    /// offset, from that field, of the next record — 0 ends the chain.
    private static func actions(
        startingAt action: UInt64,
        actionTableStart: Int,
        typeTableEnd: Int?,
        typeTableEncoding: PointerEncoding,
        in cursor: ByteCursor,
        functionStart: UInt64,
        malformed: (String) -> UnwindTableError
    ) throws(UnwindTableError) -> [CallSiteAction] {
        guard action != 0 else { return [] }
        guard let firstRecord = ByteCursor.position(actionTableStart, advancedBy: action - 1) else { throw malformed("an action past the address space") }
        var actions: [CallSiteAction] = []
        var recordCursor = cursor.moved(to: firstRecord)
        while true {
            guard actions.count < maximumActionCount else { throw malformed("an action chain of more than \(maximumActionCount) records") }
            guard let typeFilter = recordCursor.readSignedLEB128() else { throw malformed("an action record runs past the section") }
            let nextFieldPosition = recordCursor.position
            guard let nextOffset = recordCursor.readSignedLEB128() else { throw malformed("an action record runs past the section") }
            if typeFilter > 0 {
                actions.append(.catchType(try typeTableEntry(at: Int(typeFilter), typeTableEnd: typeTableEnd, encoding: typeTableEncoding, in: cursor, functionStart: functionStart, malformed: malformed)))
            } else if typeFilter == 0 {
                actions.append(.cleanup)
            } else {
                actions.append(.exceptionSpecification(filter: Int(typeFilter)))
            }
            guard nextOffset != 0 else { break }
            guard let nextRecord = ByteCursor.position(nextFieldPosition, movedBy: nextOffset) else { throw malformed("an action record past the address space") }
            recordCursor = cursor.moved(to: nextRecord)
        }
        return actions
    }

    /// The type-table entry a positive type filter names: entries are
    /// counted back from the table's end, the first just before it.
    private static func typeTableEntry(
        at typeFilter: Int,
        typeTableEnd: Int?,
        encoding: PointerEncoding,
        in cursor: ByteCursor,
        functionStart: UInt64,
        malformed: (String) -> UnwindTableError
    ) throws(UnwindTableError) -> TypeTableEntry? {
        guard let typeTableEnd else { throw malformed("a type filter with no type table") }
        guard let entrySize = encoding.fixedSize else { throw .unsupportedPointerEncoding(encoding.rawValue) }
        let (entriesSize, sizeOverflows) = typeFilter.multipliedReportingOverflow(by: entrySize)
        let (entryPosition, positionOverflows) = typeTableEnd.subtractingReportingOverflow(entriesSize)
        guard !sizeOverflows, !positionOverflows else { throw malformed("type-table entry \(typeFilter) lies past the address space") }
        var entryCursor = cursor.moved(to: entryPosition)
        guard entryCursor.contains(entrySize, at: entryCursor.position) else { throw malformed("type-table entry \(typeFilter) lies outside the section") }
        switch try entryCursor.readPointer(in: encoding, functionStart: functionStart) {
        case .null: return nil
        case .direct(let address): return .direct(address: address)
        case .indirect(let slotAddress): return .indirect(slotAddress: slotAddress)
        }
    }
}

/// One call-site record of a language-specific data area: a range of a
/// function's instructions and where an exception thrown within it lands.
@_spi(Internals)
public struct CallSite: Sendable, Hashable {
    /// The unslid addresses of the instructions the record covers.
    @_spi(Internals) public let addresses: Range<UInt64>
    /// The unslid address of the landing pad; `nil` when exceptions pass
    /// through the range untouched.
    @_spi(Internals) public let landingPad: UInt64?
    /// What the landing pad does, in the order the personality routine
    /// tries it; empty when the record names no action — a cleanup.
    @_spi(Internals) public let actions: [CallSiteAction]

    @_spi(Internals) public init(addresses: Range<UInt64>, landingPad: UInt64?, actions: [CallSiteAction]) {
        self.addresses = addresses
        self.landingPad = landingPad
        self.actions = actions
    }
}

/// One record of an action chain.
@_spi(Internals)
public enum CallSiteAction: Sendable, Hashable {
    /// Type filter 0: a cleanup, after which unwinding resumes.
    case cleanup
    /// A positive type filter: a catch of the type the entry names; `nil`
    /// for a null entry, which catches every exception.
    case catchType(TypeTableEntry?)
    /// A negative type filter: an exception specification, which lets
    /// through only the types it lists.
    case exceptionSpecification(filter: Int)
}

/// What a type-table entry gives: the address of a type's runtime
/// information, or of the pointer slot holding it.
@_spi(Internals)
public enum TypeTableEntry: Sendable, Hashable {
    case direct(address: UInt64)
    case indirect(slotAddress: UInt64)
}
