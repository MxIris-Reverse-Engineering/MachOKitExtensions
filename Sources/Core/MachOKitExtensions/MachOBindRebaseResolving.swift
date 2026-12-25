import MachOKit

/// Exposes dyld bind / rebase resolution capabilities required when decoding
/// indirect symbolic references in Swift metadata.
///
/// `SymbolOrElementPointer` and other indirect-pointer readers must consult
/// this protocol before treating the bytes at a relocation site as a literal
/// virtual address. For files coming straight from disk the bytes are still
/// chained-fixup encoded; only after binding/rebasing through the dyld
/// metadata do they become a usable address.
///
/// The protocol exists so the resolver code can stay generic over the reading
/// context and not hard-code `MachOFile`. Wrapper types (e.g. UI-layer
/// projections that compose a `MachOFile` plus extra state) just forward to
/// the underlying `MachOFile` to participate in the same dispatch.
public protocol MachOBindRebaseResolving: Sendable {
    /// Resolves a bind operation at the given file offset and returns the
    /// imported symbol name, or `nil` when the offset is not bound.
    func resolveBind(fileOffset: Int) -> String?

    /// Resolves a rebase operation at the given file offset and returns the
    /// target as the image counts it, or `nil` when no rebase is recorded: a
    /// `MachOFile` answers the target's distance from the start of the image,
    /// or of the shared region for an image of a dyld shared cache.
    func resolveRebase(fileOffset: Int) -> UInt64?

    /// Resolves a rebase operation at the given file offset and returns what
    /// the pointer there holds once dyld has rebased it, as
    /// `MachORepresentableWithCache.resolveOffset(at:)` takes it, or `nil`
    /// when no rebase is recorded.
    ///
    /// That is the target's unslid address, except in a dyld shared cache,
    /// whose images count their offsets from the shared region: there it is
    /// that offset. The default asks the `MachOFile` beneath a reader that
    /// wraps one, and answers what ``resolveRebase(fileOffset:)`` does
    /// otherwise.
    func resolveRebasedPointer(fileOffset: Int) -> UInt64?
}

extension MachOBindRebaseResolving {
    public func resolveRebasedPointer(fileOffset: Int) -> UInt64? {
        // A wrapper that forwards the two resolutions it knows of reads the
        // same file, and must not lead its pointers elsewhere.
        if let machOFile = (self as? any MachORepresentableWithCache)?.asMachOFile {
            return machOFile.resolveRebasedPointer(fileOffset: fileOffset)
        }
        return resolveRebase(fileOffset: fileOffset)
    }
}

extension MachOFile: MachOBindRebaseResolving {
    /// The distance ``resolveRebase(fileOffset:)`` answers is no place in the
    /// file: a segment that follows zero-filled memory lies further from the
    /// image's start than from the file's. Added to the start's address it is
    /// the target's, which the segments convert.
    public func resolveRebasedPointer(fileOffset: Int) -> UInt64? {
        guard let target = resolveRebase(fileOffset: fileOffset) else { return nil }
        guard !isLoadedFromDyldCache else { return target }
        // A fileset's fixups count from the outer file's start.
        return target &+ ((fileset ?? self).preferredLoadAddress ?? 0)
    }
}
