import Foundation
@_spi(Support) import MachOKit

extension MachOFile {
    /// The path of the file on disk or, for one opened from bytes in memory,
    /// which has no `url`, its `imagePath`: what to call the file by. To read
    /// the file again, ask `url`.
    public var filePath: String {
        url?.path ?? imagePath
    }
}

extension MachOFile {
    public func cache(for address: UInt64) -> DyldCache? {
        cacheAndFileOffset(for: address)?.0
    }

    /// Convert an address that is not slided into the actual cache it contains and the file offset in it.
    ///
    /// A sub-cache other than the one holding this file and the main cache
    /// comes back as the same `DyldCache` instance for every file read from
    /// the same cache, so whatever a caller keeps per cache instance survives
    /// from one lookup to the next and from one image to the next. From a
    /// cache opened from its main file alone, a sub-cache file a lookup has
    /// landed in stays open for as long as some file read from that cache is
    /// alive.
    /// - Parameter address: address (unslid)
    /// - Returns: cache and file offset
    public func cacheAndFileOffset(for address: UInt64) -> (DyldCache, UInt64)? {
        guard let cache else { return nil }
        if let offset = cache.fileOffset(of: address) {
            return (cache, offset)
        }
        guard let mainCache = cache.mainCache else {
            return nil
        }

        if let offset = mainCache.fileOffset(of: address) {
            return (mainCache, offset)
        }

        return cached.subCacheTable?.cacheAndFileOffset(for: address)
    }

    /// Converts the offset from the start of the main cache to the actual cache
    /// it contains and the file offset within that cache.
    /// - Parameter offset: Offset from the start of the main cache.
    /// - Returns: cache and file offset
    public func cacheAndFileOffset(fromStart offset: UInt64) -> (DyldCache, UInt64)? {
        guard let cache else { return nil }
        return cacheAndFileOffset(
            // An offset past the top of the address space wraps to an address
            // no cache file holds.
            for: cache.mainCacheHeader.sharedRegionStart &+ offset
        )
    }

    // Resolves the rebase operation at the specified file offset within the given MachO file.
    //
    // A file read out of a dyld shared cache answers through the cache's
    // pointer format, as the target minus the shared region's start. A
    // standalone file answers the target's offset from its preferred load
    // address (its `__TEXT` address) — what a chained fixup stores — whether
    // its fixups are chained or, as in a file linked for macOS 11 or earlier,
    // described by the LC_DYLD_INFO(_ONLY) rebase opcode stream. In the
    // latter a slot holds its target's unslid address, so the answer is that
    // address less the preferred load address, as dyld computes it.
    //
    // Only a slot a fixup lists answers: any other offset, a non-pointer
    // rebase (`REBASE_TYPE_TEXT_*`) and a slot that stores 0 answer `nil`.
    //
    // - Parameters:
    //   - fileOffset: The offset of the slot from the Mach-O header.
    // - Returns: The resolved rebase value as a `UInt64`, or `nil` if the rebase cannot be resolved.
    //
    // A resolved slot is remembered in the file's cache storage, which grows
    // in place and is safe to share between threads.
    public func resolveRebase(fileOffset: Int) -> UInt64? {
        // An offset below zero holds no fixup; checked before the unsigned
        // conversion, which traps on it.
        guard fileOffset >= 0 else { return nil }
        let offset = UInt64(fileOffset)
        let cached = self.cached

        if let memoized = cached.storage.memoizedEntry(in: \.resolvedRebaseTargetsByFileOffset, for: fileOffset) {
            return memoized
        }

        if let (cache, _offset) = resolveCacheStartOffsetIfNeeded(offset: offset), let resolved = cache.resolveOptionalRebase(at: _offset) {
            // A mapping without slide information answers with the word as it
            // is stored. One below the shared region is no pointer.
            let (result, isBelowRegion) = resolved.subtractingReportingOverflow(cache.mainCacheHeader.sharedRegionStart)
            guard !isBelowRegion else { return nil }
            cached.storage.memoize(result, for: fileOffset, in: \.resolvedRebaseTargetsByFileOffset)
            return result
        }

        if cache != nil {
            return nil
        }

        if isLoadedFromFileset, let fileset {
            // Walk only the single page holding `offset` in the outer fileset
            // instead of expanding the entire fileset's million-entry fixup map.
            if let resolved = fileset.resolveOptionalRebase(at: offset) {
                cached.storage.memoize(resolved, for: fileOffset, in: \.resolvedRebaseTargetsByFileOffset)
                return resolved
            }
            return nil
        }

        if header.fileType == .fileset {
            // Outer MH_FILESET images carry over a million chained fixup pointers;
            // walk only the single page holding `offset` directly without
            // materializing `cached.fixupPointers`.
            if let resolved = resolveOptionalRebase(at: offset) {
                cached.storage.memoize(resolved, for: fileOffset, in: \.resolvedRebaseTargetsByFileOffset)
                return resolved
            }
            return nil
        }

        guard cached.dyldChainedFixups != nil else {
            // Legacy binaries (deployment target < macOS 12 / iOS 16) carry
            // no chained fixups; their rebased slots are listed only by the
            // LC_DYLD_INFO(_ONLY) rebase opcode stream.
            return dyldInfoRebaseTargetsByFileOffset[offset]
        }
        if let resolved = cached.resolveOptionalRebase(at: offset) {
            cached.storage.memoize(resolved, for: fileOffset, in: \.resolvedRebaseTargetsByFileOffset)
            return resolved
        }
        return nil
    }

    /// The fields of the file's LC_DYLD_INFO(_ONLY) command.
    private var dyldInfoLayout: dyld_info_command? {
        (loadCommands.info(of: LoadCommand.dyldInfo) ?? loadCommands.info(of: LoadCommand.dyldInfoOnly))?.layout
    }

    /// Whether the file holds an opcode stream the LC_DYLD_INFO(_ONLY)
    /// command places at `offset`. Asked before MachOKit reads the stream,
    /// which stops the process on one that lies outside.
    private func holdsDyldInfoStream(at offset: UInt32, size: UInt32) -> Bool {
        UInt64(headerStartOffset) + UInt64(offset) + UInt64(size) <= UInt64(fileBytes.count)
    }

    // Built once per `MachOFile` instance and kept in its cache storage, so
    // threads that resolve rebases in a fresh file together all read the
    // index the first of them stored.
    package var dyldInfoRebaseTargetsByFileOffset: [UInt64: UInt64] {
        cached.storage.memoized(\.dyldInfoRebaseTargetsByFileOffset) { makeDyldInfoRebaseTargetsByFileOffset() }
    }

    // Interprets the LC_DYLD_INFO(_ONLY) rebase opcode stream (dyld's state
    // machine over type / segment index / segment offset, `RebaseOpcodes::
    // forEachRebase`) into a file-offset → target index, the target being
    // what `resolveRebase(fileOffset:)` answers for a chained fixup: the
    // offset from the preferred load address. dyld computes it the same way,
    // the stored address less the preferred load address
    // (`forEachRebaseLocation`).
    //
    // The stream is binary-supplied input, read as dyld validates it
    // (`RebaseOpcodes::valid`): a slot before any segment is set, in a
    // segment the load commands do not have, or not wholly inside its
    // segment's file contents is never recorded, and a repeat run stops at
    // the segment's end — a hostile 2^40 count would otherwise spin. The
    // stream also stops for good once it has gone through as many slots as
    // the file has words (`DyldInfoSlotWalker`). Only a
    // `REBASE_TYPE_POINTER` slot is recorded, and no slot before a type is
    // set, which is dyld's initial state; the 32-bit text rebases of i386
    // are not pointers. A 32-bit file is not indexed, as for binds.
    private func makeDyldInfoRebaseTargetsByFileOffset() -> [UInt64: UInt64] {
        guard is64Bit, let layout = dyldInfoLayout, holdsDyldInfoStream(at: layout.rebase_off, size: layout.rebase_size),
              let operations = rebaseOperations else { return [:] }
        // The load command's fields as they stand, not MachOKit's `Int`
        // accessors, which trap on a malformed binary's value of 2^63 or more.
        let segments = segments64
        guard let textSegment = segments.first(where: { $0.segmentName == "__TEXT" }) else { return [:] }
        let preferredLoadAddress = UInt64(textSegment.layout.vmaddr)
        let fileBytes = self.fileBytes
        let sliceStart = UInt64(headerStartOffset)
        let pointerSize = DyldInfoSlotWalker.pointerSize
        var walker = DyldInfoSlotWalker(segments: segments, fileSize: UInt64(fileBytes.count), sliceStart: sliceStart)
        var targetsByFileOffset: [UInt64: UInt64] = [:]
        var rebaseType: RebaseType?
        func record(slotFileOffset: UInt64) {
            guard rebaseType == .pointer else { return }
            // Inside the file: the walker hands over no other slot.
            let stored = fileBytes.loadUnaligned(fromByteOffset: Int(sliceStart + slotFileOffset), as: UInt64.self)
            // A null slot rebases to nothing, as a chained one does.
            guard stored != 0 else { return }
            targetsByFileOffset[slotFileOffset] = stored &- preferredLoadAddress
        }
        operationLoop: for operation in operations {
            guard !walker.isExhausted else { break }
            switch operation {
            case .set_type_imm(let type):
                rebaseType = type
            case .set_segment_and_offset_uleb(let segment, let offset):
                walker.segmentIndex = segment
                walker.segmentOffset = offset
            case .add_addr_uleb(let offset):
                // Negative deltas arrive as two's-complement ulebs; the
                // wrapping addition reproduces dyld's pointer arithmetic.
                walker.segmentOffset &+= offset
            case .add_addr_imm_scaled(let scale):
                walker.segmentOffset &+= scale &* pointerSize
            case .do_rebase_imm_times(let count), .do_rebase_uleb_times(let count):
                walker.visitSlots(count: count, advancingBy: pointerSize, record)
            case .do_rebase_add_addr_uleb(let offset):
                walker.visitSlot(advancingBy: pointerSize &+ offset, record)
            case .do_rebase_uleb_times_skipping_uleb(let count, let skip):
                walker.visitSlots(count: count, advancingBy: pointerSize &+ skip, record)
            case .done:
                // Only padding follows.
                break operationLoop
            }
        }
        return targetsByFileOffset
    }

    // Resolves the bind operation at the specified file offset within the given MachO file.
    //
    // This function determines if the bind operation can be resolved from the provided file offset
    // in the MachO file. Bind operations are used to dynamically link symbols at runtime.
    //
    // The function checks the following conditions:
    // 1. The MachO file must not be loaded from the Dyld shared cache. If it is, the method returns `nil`.
    // 2. When the file carries `dyldChainedFixups` data, the bind is resolved from the chained fixups;
    //    otherwise it falls back to the LC_DYLD_INFO(_ONLY) bind opcode-stream index (legacy binaries
    //    with deployment targets predating chained fixups).
    //
    // If these conditions are satisfied, the method attempts to resolve the bind operation at the given offset
    // and retrieves the associated symbol name.
    //
    // - Parameters:
    //   - fileOffset: An `Int` value representing the offset in the file where the bind operation occurs.
    //   - machO: The `MachOFile` object representing the MachO file to analyze.
    // - Returns: The resolved symbol name as a `String`, or `nil` if the bind operation cannot be resolved.
    //
    // A resolved slot is remembered in the file's cache storage, which grows
    // in place and is safe to share between threads.
    public func resolveBind(fileOffset: Int) -> String? {
        guard !isLoadedFromDyldCache, !isLoadedFromFileset, header.fileType != .fileset, fileOffset >= 0 else { return nil }

        let offset = UInt64(fileOffset)
        let cached = self.cached

        if let memoized = cached.storage.memoizedEntry(in: \.resolvedBindSymbolNamesByFileOffset, for: offset) {
            return memoized
        }

        let result: String?
        if let fixup = cached.dyldChainedFixups {
            guard let resolved = cached.resolveBind(at: offset) else { return nil }
            result = fixup.symbolName(for: resolved.0.info.nameOffset)
        } else {
            // Legacy binaries (deployment target < macOS 12 / iOS 16, e.g.
            // the iOS 15.5 simulator frameworks) carry no chained fixups;
            // their bind slots are described only by the LC_DYLD_INFO(_ONLY)
            // opcode streams.
            result = dyldInfoBindsByFileOffset[offset]?.symbolName
        }
        if let result {
            cached.storage.memoize(result, for: offset, in: \.resolvedBindSymbolNamesByFileOffset)
        }
        return result
    }

    /// Resolves a bind that dyld satisfies from this image itself.
    ///
    /// A dylib linked `-interposable` reaches its own exported symbols the way
    /// it reaches another library's: through a bind to `BIND_SPECIAL_DYLIB_SELF`
    /// rather than a rebase. Apple builds the frameworks of a simulator runtime
    /// this way, so a pointer to an exported class, metaclass or ivar offset
    /// of such a file holds a bind even though its target is in the file. This
    /// resolves it to the export it names, as dyld does at load time.
    ///
    /// - Parameter fileOffset: The offset of the slot from the Mach-O header.
    /// - Returns: The bound symbol's offset from the image's load address plus
    ///   the bind's addend — the convention `cached.resolveRebase(at:)`
    ///   answers in — or `nil` when the slot holds no bind, binds into another
    ///   image, or names a symbol this image does not export.
    public func resolveSelfBind(fileOffset: Int) -> UInt64? {
        guard !isLoadedFromDyldCache, !isLoadedFromFileset, header.fileType != .fileset, fileOffset >= 0 else { return nil }

        let offset = UInt64(fileOffset)
        let symbolName: String
        let addend: Int
        let cached = self.cached
        if let fixup = cached.dyldChainedFixups {
            guard let (chainedImport, pointerAddend) = cached.resolveBind(at: offset),
                  chainedImport.info.libraryOrdinalType == .dylib_self,
                  let name = fixup.symbolName(for: chainedImport.info.nameOffset) else {
                return nil
            }
            symbolName = name
            addend = Int(truncatingIfNeeded: pointerAddend) &+ chainedImport.info.addend
        } else {
            guard let bind = dyldInfoBindsByFileOffset[offset],
                  bind.libraryOrdinal == Int(BindSpecial.dylib_self.rawValue) else {
                return nil
            }
            symbolName = bind.symbolName
            addend = bind.addend
        }

        // A re-export names a symbol of another image and carries no offset.
        guard let exportedSymbol = cached.exportTrie?.search(by: symbolName),
              !exportedSymbol.flags.contains(.reexport),
              let symbolOffset = exportedSymbol.offset else {
            return nil
        }
        return UInt64(bitPattern: Int64(symbolOffset &+ addend))
    }

    /// One slot an LC_DYLD_INFO(_ONLY) bind stream binds.
    package struct DyldInfoBind {
        package let symbolName: String
        /// The library ordinal in force for the slot: a dependency's index
        /// from 1, or one of the `BIND_SPECIAL_DYLIB_*` values from 0 down.
        /// `nil` for a weak bind, which dyld satisfies by name from whichever
        /// image defines the symbol first.
        package let libraryOrdinal: Int?
        package let addend: Int
    }

    // Built once per `MachOFile` instance and kept in its cache storage, so
    // threads that look up binds in a fresh file together all read the index
    // the first of them stored.
    package var dyldInfoBindsByFileOffset: [UInt64: DyldInfoBind] {
        cached.storage.memoized(\.dyldInfoBindsByFileOffset) { makeDyldInfoBindsByFileOffset() }
    }

    /// Which of the three LC_DYLD_INFO bind opcode streams a run reads.
    private enum DyldInfoBindStream {
        /// Binds dyld applies at load.
        case normal
        /// Weak-definition coalescing: by name, from no particular image.
        case weak
        /// The `__la_symbol_ptr` slots a stub loads, one self-contained
        /// record per slot, each ending in `BIND_OPCODE_DONE`; the stream is
        /// a sequence of such records rather than one run of state.
        case lazy
    }

    // Interprets the LC_DYLD_INFO(_ONLY) bind opcode streams (the dyld
    // state machine over segment index / segment offset / symbol name /
    // library ordinal / addend) into a file-offset → bind index, so
    // `resolveBind(fileOffset:)` and `resolveSelfBind(fileOffset:)` can answer
    // for pre-chained-fixups binaries exactly like they do for chained ones.
    //
    // All three streams go into the one index. The lazy one is read first so
    // the other two win a slot they share with it, which ld64 never writes:
    // a lazy slot holds a stub's import, which no other stream binds.
    private func makeDyldInfoBindsByFileOffset() -> [UInt64: DyldInfoBind] {
        guard is64Bit, let layout = dyldInfoLayout else { return [:] }
        let segments = segments64
        let pointerSize = DyldInfoSlotWalker.pointerSize
        var bindsByFileOffset: [UInt64: DyldInfoBind] = [:]
        let streams: [(operations: BindOperations, stream: DyldInfoBindStream)] = [
            holdsDyldInfoStream(at: layout.lazy_bind_off, size: layout.lazy_bind_size) ? lazyBindOperations.map { ($0, .lazy) } : nil,
            holdsDyldInfoStream(at: layout.bind_off, size: layout.bind_size) ? bindOperations.map { ($0, .normal) } : nil,
            holdsDyldInfoStream(at: layout.weak_bind_off, size: layout.weak_bind_size) ? weakBindOperations.map { ($0, .weak) } : nil,
        ].compactMap { $0 }
        for (operations, stream) in streams {
            let isWeak = stream == .weak
            // The opcode stream is binary-supplied input (this library
            // analyzes arbitrary third-party files): the segment offset and
            // the repeat count arrive as raw unvalidated ulebs. The walker
            // bounds them, as it does for the rebase stream.
            var walker = DyldInfoSlotWalker(segments: segments, fileSize: UInt64(fileBytes.count), sliceStart: UInt64(headerStartOffset))
            walker.segmentIndex = 0
            var symbolName: String?
            var libraryOrdinal = 0
            var addend = 0
            func record(slotFileOffset: UInt64) {
                guard let symbolName else { return }
                bindsByFileOffset[slotFileOffset] = DyldInfoBind(
                    symbolName: symbolName,
                    libraryOrdinal: isWeak ? nil : libraryOrdinal,
                    addend: addend
                )
            }
            operationLoop: for operation in operations {
                guard !walker.isExhausted else { break }
                switch operation {
                case .set_symbol_trailing_flags_imm(_, let symbol):
                    symbolName = symbol
                case .set_dylib_ordinal_imm(let ordinal), .set_dylib_ordinal_uleb(let ordinal):
                    libraryOrdinal = ordinal
                case .set_dylib_special_imm(let special):
                    libraryOrdinal = Int(special.rawValue)
                case .set_addend_sleb(let value):
                    addend = value
                case .set_segment_and_offset_uleb(let segment, let offset):
                    walker.segmentIndex = Int(segment)
                    walker.segmentOffset = offset
                case .add_addr_uleb(let offset):
                    // Negative deltas arrive as two's-complement ulebs; the
                    // wrapping addition reproduces dyld's pointer arithmetic.
                    walker.segmentOffset &+= offset
                case .do_bind:
                    walker.visitSlot(advancingBy: pointerSize, record)
                case .do_bind_add_addr_uleb(let offset):
                    walker.visitSlot(advancingBy: pointerSize &+ offset, record)
                case .do_bind_add_addr_imm_scaled(let scale):
                    walker.visitSlot(advancingBy: pointerSize &+ scale &* pointerSize, record)
                case .do_bind_uleb_times_skipping_uleb(let count, let skip):
                    walker.visitSlots(count: count, advancingBy: pointerSize &+ skip, record)
                case .threaded:
                    // The arm64e pre-chained threaded format encodes slot
                    // targets differently; indexing it here would claim
                    // wrong offsets.
                    break operationLoop
                case .done:
                    // In the bind and weak-bind streams only padding
                    // follows. The lazy stream carries a record per slot, each
                    // read on its own from dyld's initial state
                    // (`getLazyBindingInfo`), so nothing of one reaches the next.
                    if stream == .lazy {
                        walker.segmentIndex = 0
                        walker.segmentOffset = 0
                        symbolName = nil
                        libraryOrdinal = 0
                        addend = 0
                    }
                case .set_type_imm:
                    break
                }
            }
        }
        return bindsByFileOffset
    }

    // Determines whether the specified file offset within the MachO file represents a bind operation.
    //
    // This function evaluates if the file offset corresponds to a bind operation. Bind operations
    // are used in MachO files to dynamically link symbols at runtime.
    //
    // The function operates as follows:
    // 1. Checks if the MachO file is loaded from the Dyld shared cache. If so, returns `false` as
    //    bind operations cannot be evaluated in this context.
    // 2. Converts the file offset to a `UInt64` value to ensure compatibility with MachOKit APIs.
    // 3. Invokes `machO.isBind(_:)` to determine if the specified offset corresponds to a bind operation.
    //
    // - Parameters:
    //   - fileOffset: The offset in the MachO file to check for a bind operation.
    //   - machO: The `MachOFile` instance representing the file being analyzed.
    // - Returns: A `Bool` indicating whether the specified offset represents a bind operation.

    public func isBind(fileOffset: Int) -> Bool {
        guard !isLoadedFromDyldCache, !isLoadedFromFileset, header.fileType != .fileset, fileOffset >= 0 else { return false }
        return isBind(fileOffset)
    }

    public func isBind(_ offset: Int) -> Bool {
        // Same source split as `resolveBind(fileOffset:)`: chained fixups
        // when present, else the LC_DYLD_INFO(_ONLY) opcode-stream index —
        // the two public APIs must answer identically for the same slot.
        guard !isLoadedFromFileset, header.fileType != .fileset, offset >= 0 else { return false }
        let cached = self.cached
        if cached.dyldChainedFixups != nil {
            return cached.resolveBind(at: numericCast(offset)) != nil
        }
        return dyldInfoBindsByFileOffset[numericCast(offset)] != nil
    }

    public func resolveCacheStartOffsetIfNeeded(
        offset: UInt64) -> (DyldCache, UInt64)? {
        if let (cache, _offset) = cacheAndFileOffset(
            fromStart: offset
        ) {
            return (cache, _offset)
        }
        return nil
    }
}
