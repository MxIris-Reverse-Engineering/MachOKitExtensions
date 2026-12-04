import Foundation
import MachOKit
import OSToolbox

/// What the language layers say about runtime libraries and helpers, for
/// the core to apply without knowing any language.
@_spi(Internals) public struct RuntimeLibraryRules: Sendable {
    /// Whether the image at a path is a runtime library, whose exported
    /// functions the layers recognize by name.
    @_spi(Internals) public let isRuntimeLibrary: @Sendable (String) -> Bool
    /// Whether a symbol names a runtime helper: a function that only manages
    /// memory or values, hidden from results by default.
    @_spi(Internals) public let isRuntimeHelperName: @Sendable (UnsafePointer<CChar>) -> Bool

    @_spi(Internals) public init(isRuntimeLibrary: @escaping @Sendable (String) -> Bool, isRuntimeHelperName: @escaping @Sendable (UnsafePointer<CChar>) -> Bool) {
        self.isRuntimeLibrary = isRuntimeLibrary
        self.isRuntimeHelperName = isRuntimeHelperName
    }
}

/// The images an analyzer covers, where they lie in its address space, and
/// what it keeps per image: the language-free half of the analyzer.
///
/// For the in-process analyzer the images are the process's: every image of
/// the dyld shared cache — loaded or not, the whole cache is mapped into
/// every process — plus every image loaded outside the cache when the set
/// was made. Images loaded later need a new set.
///
/// Remembers the function table of every image it was asked to keep one for
/// for its own lifetime; a whole-image scan builds its table and drops it.
///
/// `@unchecked Sendable` because two of its immutable properties are not
/// `Sendable`: `memoryOwner`, an `AnyObject` the memory reads from, and the
/// ``ImageAddressRange`` lists, a public type that never declared it. What it
/// builds on demand is behind `Mutex`es.
@_spi(Internals) public final class CodeImageSet: @unchecked Sendable {
    /// Every image, shared cache first.
    @_spi(Internals) public let images: [CodeImage]
    /// Each image's path, by position in ``images``: where dyld loaded it —
    /// for a shared cache image, its install name.
    @_spi(Internals) public let imagePaths: [String]
    /// Where every read of image memory goes.
    @_spi(Internals) public let memory: any CrossReferenceMemory
    /// What `memory` reads, when it refers to it without keeping it alive:
    /// a `FileCrossReferenceMemory`'s storage, kept for the set's lifetime.
    private let memoryOwner: AnyObject?
    @_spi(Internals) public let rules: RuntimeLibraryRules
    /// The runtime libraries' helper functions; helpers the compiler emits
    /// into each image are in that image's function table.
    @_spi(Internals) public let runtimeHelperLocations: Set<CodeLocation>

    @_spi(Internals) public struct ImageAddressRange {
        @_spi(Internals) public let start: UInt
        @_spi(Internals) public let end: UInt
        @_spi(Internals) public let imageIndex: Int
    }

    /// Each image's `__TEXT` segment in memory, sorted by start.
    @_spi(Internals) public let textRanges: [ImageAddressRange]
    /// Each image's other segments in memory but `__LINKEDIT`, sorted by start:
    /// where its class objects and its GOT slots lie.
    @_spi(Internals) public let dataRanges: [ImageAddressRange]
    /// The memory the shared cache maps executable — its images' code, and
    /// the stubs and islands the cache builder put between them.
    @_spi(Internals) public let executableRanges: [Range<UInt>]
    /// Every mapping of the shared cache and every segment of the images
    /// outside it: what may be read without faulting.
    @_spi(Internals) public let mappedRanges: [Range<UInt>]

    private let indicesByPath: [String: Int]
    /// Every image an install name names: the name load commands link an
    /// image by. Two copies of one framework, loaded from two places, share
    /// one.
    private let indicesByInstallName: [String: [Int]]

    /// What the set builds on demand and keeps, behind one lock.
    private struct State {
        var functionTables: [Int: ImageFunctionTable] = [:]
        var linkage: Linkage?
        var renamedReexports: RenamedReexportIndex?
        var renamedReexportBuildCount = 0
    }

    private let state = Mutex(State())
    /// Held while the renamed re-exports are built, so they are built once.
    /// It guards no value of its own.
    private let renamedReexportBuildLock = Mutex(())

    /// The current process's images, or `nil` when it does not run arm64
    /// code.
    ///
    /// `visitRuntimeLibrarySymbol` sees every symbol the runtime libraries
    /// define, with where it lies, in the one pass over them the set makes
    /// to find their helpers: from their symbol tables, and from their export
    /// tries, since a cache image's symbol table need not hold its exported
    /// symbols. A name that both name may come twice.
    @_spi(Internals) public static func inProcess(rules: RuntimeLibraryRules, visitingRuntimeLibrarySymbols visitRuntimeLibrarySymbol: (UnsafePointer<CChar>, CodeLocation) -> Void) -> CodeImageSet? {
        #if canImport(Darwin) && arch(arm64)
        var images: [MachOImage] = []
        var executableRanges: [Range<UInt>] = []
        var mappedRanges: [Range<UInt>] = []
        if let cache = DyldCacheLoaded.current, let slide = cache.slide {
            images.append(contentsOf: cache.machOImages())
            func appendMappings(of subcache: DyldCacheLoaded) {
                guard let mappings = subcache.mappingInfos else { return }
                for mapping in mappings {
                    let start = UInt(bitPattern: Int(bitPattern: UInt(mapping.layout.address)) &+ slide)
                    let range = start ..< start + UInt(mapping.layout.size)
                    mappedRanges.append(range)
                    if mapping.maxProtection.contains(.execute) { executableRanges.append(range) }
                }
            }
            appendMappings(of: cache)
            if let subCaches = cache.subCaches {
                for entry in subCaches {
                    if let subcache = try? entry.subcache(for: cache) { appendMappings(of: subcache) }
                }
            }
        }
        // Where dyld loaded each image outside the cache, read off the header
        // itself so that an image loaded or unloaded meanwhile cannot shift
        // it onto another.
        var loadedPaths: [Int: String] = [:]
        for imageIndex in 0 ..< _dyld_image_count() {
            guard let header = _dyld_get_image_header(imageIndex) else { continue }
            let image = MachOImage(ptr: header)
            guard !image.header.isInDyldCache else { continue }
            var information = Dl_info()
            if dladdr(UnsafeRawPointer(header), &information) != 0, let fileName = information.dli_fname {
                loadedPaths[images.count] = String(cString: fileName)
            }
            images.append(image)
        }
        let codeImages = images.enumerated().map { imageIndex, image in
            CodeImage(image: image, path: loadedPaths[imageIndex] ?? image.path ?? "")
        }
        return CodeImageSet(
            images: codeImages,
            executableRanges: executableRanges,
            mappedRanges: mappedRanges,
            memory: InProcessCrossReferenceMemory(),
            rules: rules,
            visitingRuntimeLibrarySymbols: visitRuntimeLibrarySymbol
        )
        #else
        return nil
        #endif
    }

    /// Every image of a dyld shared cache read from disk, at its own unslid
    /// addresses: what an archived cache, or another device's, is analyzed
    /// as. The images come in the cache's order — the order the in-process
    /// set lists the running cache's images in.
    @_spi(Internals) public static func dyldCache(
        _ cache: FullDyldCache,
        rules: RuntimeLibraryRules,
        visitingRuntimeLibrarySymbols visitRuntimeLibrarySymbol: (UnsafePointer<CChar>, CodeLocation) -> Void
    ) -> CodeImageSet {
        var executableRanges: [Range<UInt>] = []
        var mappedRanges: [Range<UInt>] = []
        for subcache in cache.allCaches {
            for mapping in subcache.mappingInfos ?? [] {
                guard let range = checkedAddressRange(startingAt: UInt(mapping.layout.address), size: UInt(mapping.layout.size)) else { continue }
                mappedRanges.append(range)
                if mapping.maxProtection.contains(.execute) { executableRanges.append(range) }
            }
        }
        let storage = FileCrossReferenceMemory.storage(cache: cache)
        return CodeImageSet(
            images: cache.machOFiles().map { CodeImage(file: $0) },
            executableRanges: executableRanges,
            mappedRanges: mappedRanges,
            memory: FileCrossReferenceMemory(storage: storage),
            memoryOwner: storage,
            rules: rules,
            visitingRuntimeLibrarySymbols: visitRuntimeLibrarySymbol
        )
    }

    /// Standalone Mach-O files — an app's executable and its frameworks —
    /// each placed where its address range overlaps no other's, as dyld
    /// would: a file overlapping one placed before it is slid to the next
    /// megabyte past every file placed so far. Most frameworks are linked at
    /// 0, so all but the first are slid.
    @_spi(Internals) public static func files(
        _ files: [MachOFile],
        rules: RuntimeLibraryRules,
        visitingRuntimeLibrarySymbols visitRuntimeLibrarySymbol: (UnsafePointer<CChar>, CodeLocation) -> Void
    ) -> CodeImageSet {
        var placements: [(file: MachOFile, slide: Int)] = []
        var occupiedRanges: [Range<UInt64>] = []
        for file in files {
            let segmentRanges = file.segments64
                .filter { $0.layout.vmsize > 0 && $0.segmentName != "__PAGEZERO" }
                .compactMap { checkedAddressRange(startingAt: UInt64($0.layout.vmaddr), size: UInt64($0.layout.vmsize)) }
            guard let lowest = segmentRanges.map(\.lowerBound).min(),
                  let highest = segmentRanges.map(\.upperBound).max()
            else {
                placements.append((file, 0))
                continue
            }
            var slide = 0
            if occupiedRanges.contains(where: { $0.overlaps(lowest ..< highest) }), let occupiedEnd = occupiedRanges.map(\.upperBound).max() {
                let placedStart = (occupiedEnd &+ 0xF_FFFF) & ~UInt64(0xF_FFFF)
                slide = Int(truncatingIfNeeded: Int64(bitPattern: placedStart &- lowest))
            }
            let slidLowest = UInt64(bitPattern: Int64(bitPattern: lowest) &+ Int64(slide))
            occupiedRanges.append(slidLowest ..< slidLowest &+ (highest &- lowest))
            placements.append((file, slide))
        }
        let storage = FileCrossReferenceMemory.storage(files: placements)
        return CodeImageSet(
            images: placements.map { CodeImage(file: $0.file, slide: $0.slide) },
            executableRanges: [],
            mappedRanges: [],
            memory: FileCrossReferenceMemory(storage: storage),
            memoryOwner: storage,
            rules: rules,
            visitingRuntimeLibrarySymbols: visitRuntimeLibrarySymbol
        )
    }

    private init(
        images: [CodeImage],
        executableRanges: [Range<UInt>],
        mappedRanges: [Range<UInt>],
        memory: any CrossReferenceMemory,
        memoryOwner: AnyObject? = nil,
        rules: RuntimeLibraryRules,
        visitingRuntimeLibrarySymbols visitRuntimeLibrarySymbol: (UnsafePointer<CChar>, CodeLocation) -> Void
    ) {
        var executableRanges = executableRanges
        var mappedRanges = mappedRanges
        var imagePaths: [String] = []
        var indicesByPath: [String: Int] = [:]
        var indicesByInstallName: [String: [Int]] = [:]
        var textRanges: [ImageAddressRange] = []
        var dataRanges: [ImageAddressRange] = []
        for (imageIndex, image) in images.enumerated() {
            let path = image.path
            imagePaths.append(path)
            if indicesByPath[path] == nil { indicesByPath[path] = imageIndex }
            if let installName = image.installName { indicesByInstallName[installName, default: []].append(imageIndex) }
            let segments = Array(image.reader.segments64)
            guard let text = segments.first(where: { $0.segmentName == "__TEXT" }) else { continue }
            guard let textRange = checkedAddressRange(startingAt: image.runtimeAddress(ofUnslid: UInt64(text.layout.vmaddr)), size: UInt(text.layout.vmsize)) else { continue }
            textRanges.append(ImageAddressRange(start: textRange.lowerBound, end: textRange.upperBound, imageIndex: imageIndex))
            for segment in segments where segment.layout.vmsize > 0 && !["__TEXT", "__LINKEDIT", "__PAGEZERO"].contains(segment.segmentName) {
                guard let segmentRange = checkedAddressRange(startingAt: image.runtimeAddress(ofUnslid: UInt64(segment.layout.vmaddr)), size: UInt(segment.layout.vmsize)) else { continue }
                dataRanges.append(ImageAddressRange(start: segmentRange.lowerBound, end: segmentRange.upperBound, imageIndex: imageIndex))
            }
            if !image.isInSharedCache {
                executableRanges.append(textRange)
                for segment in segments where segment.layout.vmsize > 0 && segment.segmentName != "__PAGEZERO" {
                    guard let segmentRange = checkedAddressRange(startingAt: image.runtimeAddress(ofUnslid: UInt64(segment.layout.vmaddr)), size: UInt(segment.layout.vmsize)) else { continue }
                    mappedRanges.append(segmentRange)
                }
            }
        }
        textRanges.sort { $0.start < $1.start }
        dataRanges.sort { $0.start < $1.start }

        self.images = images
        self.imagePaths = imagePaths
        self.indicesByPath = indicesByPath
        self.indicesByInstallName = indicesByInstallName
        self.textRanges = textRanges
        self.dataRanges = dataRanges
        self.executableRanges = executableRanges
        self.mappedRanges = mappedRanges
        self.memory = memory
        self.memoryOwner = memoryOwner
        self.rules = rules

        var runtimeHelperLocations = Set<CodeLocation>()
        Self.forEachDefinedSymbol(ofImagesMatching: rules.isRuntimeLibrary, images: images, memory: memory) { name, location in
            if rules.isRuntimeHelperName(name) { runtimeHelperLocations.insert(location) }
            visitRuntimeLibrarySymbol(name, location)
        }
        self.runtimeHelperLocations = runtimeHelperLocations
    }

    private static func forEachDefinedSymbol(
        ofImagesMatching isWanted: (String) -> Bool,
        images: [CodeImage],
        memory: any CrossReferenceMemory,
        _ body: (UnsafePointer<CChar>, CodeLocation) -> Void
    ) {
        for (imageIndex, image) in images.enumerated() where isWanted(image.path) {
            let linkEdit = ImageLinkEdit(image: image, memory: memory)
            for symbolIndex in linkEdit.symbols.indices {
                let entry = linkEdit.symbols[symbolIndex]
                guard ImageLinkEdit.isDefinedInSection(entry), let name = linkEdit.name(ofSymbolAt: symbolIndex) else { continue }
                body(name, CodeLocation(imageIndex: imageIndex, address: entry.n_value))
            }
            for symbol in image.reader.exportedSymbols {
                guard let offset = symbol.offset else { continue }
                symbol.name.withCString { body($0, CodeLocation(imageIndex: imageIndex, address: image.unslidAddress(atHeaderOffset: offset))) }
            }
        }
    }

    /// The tables of the image's `__LINKEDIT`, read from memory.
    @_spi(Internals) public func linkEdit(ofImageAt imageIndex: Int) -> ImageLinkEdit {
        ImageLinkEdit(image: images[imageIndex], memory: memory)
    }

    @_spi(Internals) public func isRuntimeHelperName(_ name: UnsafePointer<CChar>) -> Bool {
        rules.isRuntimeHelperName(name)
    }

    // MARK: - Images and addresses

    /// The position in ``images`` of the image at `path`: where dyld loaded
    /// it, which for a shared cache image is its install name. An install
    /// name finds an image outside the cache too.
    @_spi(Internals) public func imageIndex(forPath path: String) -> Int? {
        indicesByPath[path] ?? indicesByInstallName[path]?.first
    }

    /// The image whose `__TEXT` segment holds the runtime address `address`,
    /// and the unslid address there.
    @_spi(Internals) public func location(ofRuntimeAddress address: UInt) -> CodeLocation? {
        guard let imageIndex = imageIndex(containingRuntimeAddress: address) else { return nil }
        return CodeLocation(imageIndex: imageIndex, address: images[imageIndex].unslidAddress(ofRuntime: address))
    }

    /// What to add to an unslid address of the image at `imageIndex` to reach
    /// the analyzer's address space.
    @_spi(Internals) public func slide(ofImageAt imageIndex: Int) -> Int {
        images[imageIndex].slide
    }

    /// The runtime address of `location`.
    @_spi(Internals) public func runtimeAddress(of location: CodeLocation) -> UInt {
        images[location.imageIndex].runtimeAddress(ofUnslid: location.address)
    }

    @_spi(Internals) public func imageIndex(containingRuntimeAddress address: UInt) -> Int? {
        Self.imageIndex(containing: address, in: textRanges)
    }

    /// The image whose segments other than `__TEXT` hold the runtime
    /// `address`.
    @_spi(Internals) public func imageIndex(containingDataAddress address: UInt) -> Int? {
        Self.imageIndex(containing: address, in: dataRanges)
    }

    private static func imageIndex(containing address: UInt, in ranges: [ImageAddressRange]) -> Int? {
        var lower = 0
        var upper = ranges.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if ranges[middle].start <= address { lower = middle + 1 } else { upper = middle }
        }
        guard lower > 0 else { return nil }
        let candidate = ranges[lower - 1]
        return address < candidate.end ? candidate.imageIndex : nil
    }

    /// Whether `length` bytes at the runtime `address` are mapped executable.
    @_spi(Internals) public func isExecutable(runtimeAddress address: UInt, length: UInt) -> Bool {
        let (end, overflow) = address.addingReportingOverflow(length)
        guard !overflow else { return false }
        return executableRanges.contains { $0.lowerBound <= address && end <= $0.upperBound }
    }

    /// Whether `length` bytes at the runtime `address` are mapped at all.
    @_spi(Internals) public func isMapped(runtimeAddress address: UInt, length: UInt) -> Bool {
        let (end, overflow) = address.addingReportingOverflow(length)
        guard !overflow else { return false }
        return mappedRanges.contains { $0.lowerBound <= address && end <= $0.upperBound }
    }

    /// How many bytes from the runtime `address` on may be read: up to the
    /// end of the mapping that holds it, or none.
    @_spi(Internals) public func mappedLength(fromRuntimeAddress address: UInt) -> UInt {
        guard let range = mappedRanges.first(where: { $0.contains(address) }) else { return 0 }
        return range.upperBound - address
    }

    /// Whether the runtime `address` is a slot of the GOT pool the shared
    /// cache keeps outside every image: mapped, and in no image's segments.
    @_spi(Internals) public func isSlotOutsideEveryImage(runtimeAddress address: UInt) -> Bool {
        imageIndex(containingDataAddress: address) == nil
            && imageIndex(containingRuntimeAddress: address) == nil
            && isMapped(runtimeAddress: address, length: 8)
    }

    // MARK: - Function tables

    /// The image's function table, built on first use and then kept for the
    /// set's lifetime — what naming functions needs.
    @_spi(Internals) public func functionTable(ofImageAt imageIndex: Int) -> ImageFunctionTable {
        if let table = existingFunctionTable(ofImageAt: imageIndex) {
            return table
        }
        // Built outside the lock: two threads may build the same table once
        // each, and the first one stored wins.
        let table = makeFunctionTable(ofImageAt: imageIndex)
        return state.withLock { state in
            if let stored = state.functionTables[imageIndex] { return stored }
            state.functionTables[imageIndex] = table
            return table
        }
    }

    /// The table the set keeps for the image, or a new one it does not keep:
    /// for a scan of a whole image, which would otherwise keep every table a
    /// cross-image query touched.
    @_spi(Internals) public func transientFunctionTable(ofImageAt imageIndex: Int) -> ImageFunctionTable {
        existingFunctionTable(ofImageAt: imageIndex) ?? makeFunctionTable(ofImageAt: imageIndex)
    }

    @_spi(Internals) public func existingFunctionTable(ofImageAt imageIndex: Int) -> ImageFunctionTable? {
        state.withLock { state in
            state.functionTables[imageIndex]
        }
    }

    private func makeFunctionTable(ofImageAt imageIndex: Int) -> ImageFunctionTable {
        ImageFunctionTable(imageIndex: imageIndex, image: images[imageIndex], linkEdit: linkEdit(ofImageAt: imageIndex), memory: memory, isRuntimeHelperName: rules.isRuntimeHelperName)
    }

    /// Drops the function tables of every image but `keptImageIndices`, and
    /// returns them so that the caller frees them outside any lock.
    @_spi(Internals) public func releaseFunctionTables(exceptForImagesAt keptImageIndices: Set<Int>) -> [Int: ImageFunctionTable] {
        state.withLock { state in
            let released = state.functionTables
            state.functionTables = state.functionTables.filter { keptImageIndices.contains($0.key) }
            return released
        }
    }

    // MARK: - Linkage

    /// Whether the linkage and the renamed re-exports are read; for tests.
    @_spi(Internals) public var hasPreparedPrefilters: Bool {
        state.withLock { state in
            state.linkage != nil && state.renamedReexports != nil
        }
    }

    /// Built on first use and kept: reading every image's load commands takes
    /// a few tens of milliseconds.
    @_spi(Internals) public func linkage() -> Linkage {
        let storedLinkage = state.withLock { state in
            state.linkage
        }
        if let storedLinkage {
            return storedLinkage
        }
        var dependents: [Int: [Int]] = [:]
        var reexporters: [Int: [Int]] = [:]
        var executables: [Int] = []
        var bundles: [Int] = []
        for (imageIndex, image) in images.enumerated() {
            switch image.reader.header.fileType {
            case .execute?: executables.append(imageIndex)
            case .bundle?: bundles.append(imageIndex)
            default: break
            }
            for (name, isReexport) in linkedDylibs(ofImageAt: imageIndex) {
                for dependency in imageIndices(linkedAs: name) where dependency != imageIndex {
                    dependents[dependency, default: []].append(imageIndex)
                    if isReexport { reexporters[dependency, default: []].append(imageIndex) }
                }
            }
        }
        // A bundle linked with `-bundle_loader` binds to the main executable,
        // which no load command names; every bundle counts as linking it.
        for executable in executables {
            dependents[executable, default: []].append(contentsOf: bundles)
        }
        let linkage = Linkage(dependents: dependents, reexporters: reexporters)
        // `Linkage` never declared `Sendable`, and `withLock` refuses to store
        // a non-`Sendable` value this thread still holds. It is a value of
        // immutable dictionaries of integers, safe to hand to every caller.
        return state.withLockUnchecked { state in
            if let storedLinkage = state.linkage { return storedLinkage }
            state.linkage = linkage
            return linkage
        }
    }

    /// The names of the dylibs the image's load commands link, in order —
    /// the order a bind's or a re-export's library ordinal counts, from 1 —
    /// and whether each is re-exported.
    private func linkedDylibs(ofImageAt imageIndex: Int) -> [(name: String, isReexport: Bool)] {
        images[imageIndex].reader.dependencies.map { ($0.dylib.name, $0.type == .reexport) }
    }

    /// The images a load command's dylib name stands for: every image with
    /// that install name, or the image loaded from that path.
    private func imageIndices(linkedAs name: String) -> [Int] {
        indicesByInstallName[name] ?? indicesByPath[name].map { [$0] } ?? []
    }

    /// The images the image at `imageIndex` links, by library ordinal: the
    /// first element for ordinal 1. An element is empty when no image the
    /// set knows is that dylib.
    @_spi(Internals) public func dependencyImageIndices(ofImageAt imageIndex: Int) -> [[Int]] {
        linkedDylibs(ofImageAt: imageIndex).map { imageIndices(linkedAs: $0.name) }
    }

    /// Built on first use and kept: every image's export trie is walked once,
    /// and what is kept is small. Built once: a caller that asks while it is
    /// being built waits for it.
    @_spi(Internals) public func renamedReexports(concurrently: Bool = true) -> RenamedReexportIndex {
        if let storedRenamedReexports = storedRenamedReexports() {
            return storedRenamedReexports
        }
        return renamedReexportBuildLock.withLock { _ in
            if let storedRenamedReexports = storedRenamedReexports() {
                return storedRenamedReexports
            }
            let index = RenamedReexportIndex(images: self, concurrently: concurrently)
            // `RenamedReexportIndex` never declared `Sendable`, and `withLock`
            // refuses to store a non-`Sendable` value this thread still holds.
            // It is a value of immutable dictionaries of names, safe to hand
            // to every caller.
            state.withLockUnchecked { state in
                state.renamedReexports = index
                state.renamedReexportBuildCount += 1
            }
            return index
        }
    }

    private func storedRenamedReexports() -> RenamedReexportIndex? {
        state.withLock { state in
            state.renamedReexports
        }
    }

    /// How many times the renamed re-exports were built; for tests.
    @_spi(Internals) public var renamedReexportBuildCount: Int {
        state.withLock { state in
            state.renamedReexportBuildCount
        }
    }
}
