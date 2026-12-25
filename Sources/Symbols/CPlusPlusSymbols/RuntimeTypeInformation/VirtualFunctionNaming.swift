/// What identifies a slot's implementation, so that a derived class's slot
/// can be compared with its base's across images.
struct ImplementationIdentity: Hashable, Sendable {
    enum Location: Hashable, Sendable {
        /// A function of a standalone file, by the file's path and offset.
        case local(imagePath: String, offset: Int)
        /// A function at an unslid address of a dyld shared cache, or at an
        /// address of this process.
        case absolute(UInt64)
        case pureVirtual
        case deletedVirtual
    }

    let location: Location?

    /// The implementation's mangled name, when it has one.
    let mangledName: String?

    /// Whether both identify the same implementation: the same place, or
    /// failing that the same name.
    func isSame(as other: ImplementationIdentity) -> Bool {
        if let location, let otherLocation = other.location, location == otherLocation {
            return true
        }
        if let mangledName, let otherMangledName = other.mangledName {
            return mangledName == otherMangledName
        }
        return false
    }
}

/// Names a slot after the base class function it overrides or inherits.
///
/// Slot `i` of a class's primary vtable is the function slot `i` of its
/// primary base's primary vtable declares, for every `i` the base's table
/// has; a secondary vtable's slots follow the primary table of the base
/// whose subobject uses it. The name comes from the nearest base, walking up
/// the primary bases, whose slot has one.
///
/// How classes, their primary bases and their slots are found is the
/// caller's: the store reads them from images, tests make them up.
struct VirtualFunctionNaming<ClassReference: Hashable> {
    struct Slot {
        /// The name a symbol gives the slot's implementation.
        let symbolName: CPlusPlusSymbolName?
        /// The name a class provider inferred for the function the slot
        /// declares.
        let declaredName: CPlusPlusSymbolName?
        let identity: ImplementationIdentity

        init(symbolName: CPlusPlusSymbolName?, declaredName: CPlusPlusSymbolName? = nil, identity: ImplementationIdentity) {
            self.symbolName = symbolName
            self.declaredName = declaredName
            self.identity = identity
        }
    }

    /// Bases are followed at most this deep, in case data loops.
    static var maximumDepth: Int {
        64
    }

    let primaryBase: (ClassReference) -> ClassReference?
    let className: (ClassReference) -> String
    /// The slots of a class's primary vtable; `nil` when the class or its
    /// table cannot be read.
    let primarySlots: (ClassReference) -> [Slot]?

    /// The base function of slot `slotIndex`, which holds `identity`, when
    /// the slots follow `base`'s primary vtable; `nil` when that table is
    /// shorter, or cannot be read.
    ///
    /// A base without a table to read is passed over for its own primary
    /// base: a compiler leaves out the vtable of an abstract class nothing
    /// constructs, and the slots below it are still its base's.
    func baseFunction(forSlotAt slotIndex: Int, implementedBy identity: ImplementationIdentity, startingAt base: ClassReference) -> CPlusPlusVirtualFunction.BaseFunction? {
        var depth = 0
        var tabledBase = base
        while primarySlots(tabledBase) == nil {
            guard depth < Self.maximumDepth, let next = primaryBase(tabledBase) else { return nil }
            tabledBase = next
            depth += 1
        }
        guard let baseSlots = primarySlots(tabledBase), slotIndex < baseSlots.count else { return nil }
        let isInherited = baseSlots[slotIndex].identity.isSame(as: identity)
        var candidate: ClassReference? = tabledBase
        while let current = candidate, depth < Self.maximumDepth {
            guard let slots = primarySlots(current) else {
                candidate = primaryBase(current)
                depth += 1
                continue
            }
            guard slotIndex < slots.count else { break }
            let slot = slots[slotIndex]
            if let name = slot.symbolName ?? slot.declaredName {
                return CPlusPlusVirtualFunction.BaseFunction(className: className(current), name: name, isInherited: isInherited, isNameInferred: slot.symbolName == nil)
            }
            candidate = primaryBase(current)
            depth += 1
        }
        return CPlusPlusVirtualFunction.BaseFunction(className: className(tabledBase), name: nil, isInherited: isInherited)
    }
}
