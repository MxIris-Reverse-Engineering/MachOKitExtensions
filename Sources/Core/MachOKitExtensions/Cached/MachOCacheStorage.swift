import Foundation
import MachOKit
import OSToolbox

/// Backing store for a ``MachOCached`` view.
///
/// The storage is attached to the Mach-O it serves, so it never holds that
/// Mach-O itself — a reference back would form a cycle and leak both. Every
/// computation receives the Mach-O from the view instead.
final class MachOCacheStorage<Base: MachORepresentable>: Sendable {
    /// Every slot of the storage, behind one lock.
    struct State {
        // MARK: - Chained fixups

        var dyldChainedFixups: CacheSlot<Base.DyldChainedFixups?> = .notComputed
        var chainedImports: CacheSlot<[DyldChainedImport]> = .notComputed
        var fixupPointersByOffset: CacheSlot<[Int: DyldChainedFixupPointer]> = .notComputed

        // MARK: - Exports

        var exportTrie: CacheSlot<Base.ExportTrie?> = .notComputed

        // MARK: - Dyld cache files

        var subCacheTable: CacheSlot<DyldCacheSubCacheTable?> = .notComputed

        // MARK: - Segment file mappings

        var segmentFileMappings: CacheSlot<[SegmentFileMapping]> = .notComputed

        var segmentAddressMap: CacheSlot<SegmentAddressMap> = .notComputed

        // MARK: - Legacy fixups

        /// The slots `MachOFile`'s LC_DYLD_INFO(_ONLY) bind streams bind, by
        /// file offset.
        var dyldInfoBindsByFileOffset: CacheSlot<[UInt64: MachOFile.DyldInfoBind]> = .notComputed

        /// The targets of the pointer slots `MachOFile`'s LC_DYLD_INFO(_ONLY)
        /// rebase stream rebases, as offsets from the preferred load address,
        /// by file offset.
        var dyldInfoRebaseTargetsByFileOffset: CacheSlot<[UInt64: UInt64]> = .notComputed

        // MARK: - Resolved fixups

        /// What `MachOFile.resolveRebase(fileOffset:)` resolved, by the slot's
        /// file offset.
        var resolvedRebaseTargetsByFileOffset: [Int: UInt64] = [:]

        /// What `MachOFile.resolveBind(fileOffset:)` resolved, by the slot's
        /// file offset.
        var resolvedBindSymbolNamesByFileOffset: [UInt64: String] = [:]
    }

    private let state = Mutex(State())

    /// Runs `body` on the slots under the lock.
    ///
    /// Through `withLockUnchecked`, not `withLock`: the cached values are not
    /// `Sendable` — MachOKit's parsing results mostly are not — and are
    /// reached through key paths and keys the caller passes, so `withLock`
    /// refuses to hand a stored value out or to store one made outside the
    /// lock. Handing one value to every thread that asks is what this cache
    /// is for; a stored value is never mutated.
    private func withState<Result>(_ body: (inout State) -> Result) -> Result {
        state.withLockUnchecked(body)
    }

    var hasComputedFixupPointersByOffset: Bool {
        withState { state in
            if case .computed = state.fixupPointersByOffset {
                return true
            }
            return false
        }
    }

    // MARK: - Memoization

    /// Returns the value cached at `keyPath`, computing and storing it on first
    /// access.
    ///
    /// `compute` runs outside the lock, so a slow parse neither blocks access
    /// to other slots nor deadlocks when it reads another memoized slot. Two
    /// threads racing on the same empty slot may both compute it; the first
    /// stored value wins and is returned to both, which is safe because every
    /// cached value is a pure function of immutable file contents.
    func memoized<Value>(
        _ keyPath: WritableKeyPath<State, CacheSlot<Value>>,
        _ compute: () -> Value
    ) -> Value {
        let cachedValue: Value? = withState { state in
            if case .computed(let value) = state[keyPath: keyPath] {
                return value
            }
            return nil
        }
        if let cachedValue {
            return cachedValue
        }

        let computedValue = compute()

        return withState { state in
            if case .computed(let existingValue) = state[keyPath: keyPath] {
                return existingValue
            }
            state[keyPath: keyPath] = .computed(computedValue)
            return computedValue
        }
    }

    /// The entry the dictionary at `keyPath` holds for `key`, if any.
    func memoizedEntry<Key: Hashable, Value>(
        in keyPath: WritableKeyPath<State, [Key: Value]>,
        for key: Key
    ) -> Value? {
        withState { state in
            state[keyPath: keyPath][key]
        }
    }

    /// Records `value` for `key` in the dictionary at `keyPath`.
    ///
    /// The dictionary lives in this storage and grows in place. Held in an
    /// associated object instead, each new entry read the dictionary out and
    /// stored a copy back, so resolving a file's slots one after another took
    /// time quadratic in their number.
    func memoize<Key: Hashable, Value>(
        _ value: Value,
        for key: Key,
        in keyPath: WritableKeyPath<State, [Key: Value]>
    ) {
        withState { state in
            state[keyPath: keyPath][key] = value
        }
    }
}
