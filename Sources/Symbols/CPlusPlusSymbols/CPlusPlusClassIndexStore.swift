import Foundation
import MachOKit
import MachOKitExtensions
import MachODependencies
import MachOReading
import MachOResolving
@_spi(Internals) import MachOCaches
@_spi(Internals) import MachOAddressResolution
import OSToolbox

/// The C++ classes of an image, read from its run-time type information
/// and its vtables. An image's index is built on first use and shared by
/// every caller.
///
/// ```swift
/// let store = CPlusPlusClassIndexStore.shared
/// let hiddenClasses = store.classes(in: machO).filter { !$0.hasTypeInfoSymbol }
/// if let cellID = store.class(named: "TST::CellID", in: machO) {
///     for function in store.virtualTables(of: cellID, in: machO).first?.functions ?? [] {
///         print(function.slotIndex, function.name?.demangledName ?? "?")
///     }
/// }
/// ```
///
/// The index finds every class typeinfo of the image — the objects whose
/// virtual pointer points into one of libc++abi's three class `type_info`
/// vtables — whether or not a symbol names it, and every vtable whose RTTI
/// slot points at one of them. It reads data, not symbols: a class whose
/// symbols are stripped is found by its typeinfo's name.
///
/// A vtable slot is named when queried: by the C++ symbol at its
/// implementation, else by the function the same slot holds in the primary
/// base's table, walking up the bases — into other images too. An image of
/// this process reaches the other loaded images, a file out of a dyld shared
/// cache the same cache, and a standalone file the libraries its dependency
/// search paths locate.
///
/// Offsets are the ones ``CPlusPlusSymbolIndexStore`` uses. Nothing evicts
/// an index on its own: call ``remove(for:)`` when an image is no longer of
/// interest.
///
/// `Sendable`: an index is immutable once built, and the caches lock
/// themselves.
public final class CPlusPlusClassIndexStore: Sendable {
    public static let shared = CPlusPlusClassIndexStore(symbolStore: .shared, providerRegistry: .shared)

    private let cache = SharedCache<Storage>(evictionGroup: .cPlusPlusClassStore)

    /// Where slot implementations and typeinfos find their C++ symbols.
    private let symbolStore: CPlusPlusSymbolIndexStore

    /// External class providers consulted alongside standard RTTI scanning.
    private let providerRegistry: CPlusPlusClassProviderRegistry

    /// The registry generation every index in the cache was built at or after.
    private let observedProviderGeneration = Mutex(0)

    private let locators = LocatorCache()

    /// Creates a store reading symbols from `symbolStore` and supplemental
    /// non-RTTI classes from `providerRegistry`. Use ``shared`` in production;
    /// pass an isolated registry for tests.
    public init(
        symbolStore: CPlusPlusSymbolIndexStore = .shared,
        providerRegistry: CPlusPlusClassProviderRegistry = .shared
    ) {
        self.symbolStore = symbolStore
        self.providerRegistry = providerRegistry
    }

    /// Every class with a typeinfo in the image, ascending by qualified name.
    public func classes(in machO: some MachORepresentableWithCache) -> [CPlusPlusClass] {
        storage(in: machO)?.classes.map(\.value) ?? []
    }

    /// The class named `qualifiedName`; the one with the lowest typeinfo
    /// offset when hidden classes of several translation units share it.
    public func `class`(named qualifiedName: String, in machO: some MachORepresentableWithCache) -> CPlusPlusClass? {
        guard let storage = storage(in: machO), let classIndex = storage.classIndexByQualifiedName[qualifiedName] else { return nil }
        return storage.classes[classIndex].value
    }

    /// The class whose typeinfo sits at `offset`.
    public func `class`(atTypeInfoOffset offset: Int, in machO: some MachORepresentableWithCache) -> CPlusPlusClass? {
        guard let storage = storage(in: machO), let classIndex = storage.classIndexByTypeInfoOffset[offset] else { return nil }
        return storage.classes[classIndex].value
    }

    /// The classes of the image whose direct bases include `baseClass`,
    /// ascending by qualified name.
    public func derivedClasses(of baseClass: CPlusPlusClass, in machO: some MachORepresentableWithCache) -> [CPlusPlusClass] {
        guard let storage = storage(in: machO), let classIndex = storage.classIndexByTypeInfoOffset[baseClass.typeInfoOffset] else { return [] }
        return storage.derivedClassIndices[classIndex].map { storage.classes[$0].value }
    }

    /// The class's vtables, primary first, each slot named. Bases in other
    /// images are read from the process for an image of the process, from
    /// the same cache for an image of a dyld shared cache, and for a
    /// standalone file from the paths inferred from where it sits plus this
    /// Mac's dyld shared cache.
    public func virtualTables(of polymorphicClass: CPlusPlusClass, in machO: some MachORepresentableWithCache) -> [CPlusPlusVirtualTable] {
        guard let image = IndexedImage(machO) else { return [] }
        return virtualTables(of: polymorphicClass, in: image, locator: locators.locator(for: image, dependencySearchPaths: nil))
    }

    /// The class's vtables, each slot named, reading bases of other images
    /// through `dependencySearchPaths` — the way to reach `@rpath` siblings
    /// of a standalone file.
    public func virtualTables(of polymorphicClass: CPlusPlusClass, in machO: MachOFile, dependencySearchPaths: [DependencySearchPath]) -> [CPlusPlusVirtualTable] {
        let image = IndexedImage.file(machO)
        return virtualTables(of: polymorphicClass, in: image, locator: locators.locator(for: image, dependencySearchPaths: dependencySearchPaths))
    }

    /// Builds the image's index now instead of on first use.
    public func prepare(in machO: some MachORepresentableWithCache) {
        _ = storage(in: machO)
    }

    /// Whether the image's index is built.
    public func contains(in machO: some MachORepresentableWithCache) -> Bool {
        cache.contains(in: machO)
    }

    /// Drops the image's index; the next query builds it again.
    ///
    /// For images inside an `MH_FILESET`, all sibling entries share a single
    /// cross-image locator; the shared locator is automatically released once
    /// the last active child entry of that fileset is removed, or immediately
    /// when `remove(for:)` is called with the outer fileset `MachOFile`.
    public func remove(for machO: some MachORepresentableWithCache) {
        cache.remove(for: machO)
        if let image = IndexedImage(machO) {
            locators.remove(for: image)
        }
    }

    func storage(in machO: some MachORepresentableWithCache) -> Storage? {
        let generation = providerRegistry.generation
        dropIndexesBuiltBefore(generation: generation)
        guard let storage = cache.storage(in: machO, buildUsing: { machO in
            IndexedImage(machO).map { image in
                let locator = locators.locator(for: image, dependencySearchPaths: [])
                return Storage(
                    image: image,
                    symbolStore: symbolStore,
                    locator: locator,
                    providerSnapshot: providerRegistry.snapshot()
                )
            }
        }) else {
            return nil
        }
        guard storage.providerGeneration < generation else { return storage }
        cache.removeFinishedEntry(for: machO) { $0.providerGeneration < generation }
        return cache.storage(in: machO) { machO in
            IndexedImage(machO).map { image in
                let locator = locators.locator(for: image, dependencySearchPaths: [])
                return Storage(
                    image: image,
                    symbolStore: symbolStore,
                    locator: locator,
                    providerSnapshot: providerRegistry.snapshot()
                )
            }
        }
    }

    private func dropIndexesBuiltBefore(generation: Int) {
        let isNewGeneration = observedProviderGeneration.withLock { observedGeneration in
            guard generation > observedGeneration else { return false }
            observedGeneration = generation
            return true
        }
        if isNewGeneration {
            cache.removeAll()
        }
    }

    func virtualTables(of polymorphicClass: CPlusPlusClass, in image: IndexedImage, locator: BaseClassLocator) -> [CPlusPlusVirtualTable] {
        let resolver = ClassResolver(store: self, symbolStore: symbolStore, locator: locator)
        let root = ClassHandle(image: image, typeInfoOffset: polymorphicClass.typeInfoOffset)
        guard let record = resolver.record(of: root) else { return [] }
        let naming = VirtualFunctionNaming<ClassHandle>(
            primaryBase: resolver.primaryBase(of:),
            className: resolver.className(of:),
            primarySlots: resolver.primarySlots(of:)
        )
        let subobjects = resolver.subobjects(of: root)
        let primaryBase = resolver.primaryBase(of: root)
        return record.virtualTables.map { table in
            let subobject = table.offsetToTop == 0 ? nil : subobjects.first { $0.offset == -table.offsetToTop }
            let namingBase = table.offsetToTop == 0 ? primaryBase : subobject?.handle
            let functions = table.slots.enumerated().map { slotIndex, slot in
                let described = resolver.describe(slot, declaring: table.declaredFunctionNames[slotIndex], in: image)
                return CPlusPlusVirtualFunction(
                    slotIndex: slotIndex,
                    implementation: CPlusPlusVirtualFunction.Implementation(slot),
                    symbolName: described.symbolName,
                    declaredName: described.declaredName,
                    baseFunction: namingBase.flatMap { naming.baseFunction(forSlotAt: slotIndex, implementedBy: described.identity, startingAt: $0) }
                )
            }
            return CPlusPlusVirtualTable(
                addressPointOffset: table.addressPointOffset,
                offsetToTop: table.offsetToTop,
                subobjectClassName: subobject?.className,
                functions: functions
            )
        }
    }
}

extension CPlusPlusVirtualFunction.Implementation {
    fileprivate init(_ slot: VirtualSlotRecord) {
        self = switch slot {
        case .function(let offset): .function(offset: offset)
        case .imported(let symbolName, let installName): .imported(symbolName: symbolName, installName: installName)
        case .otherImage(let address): .otherImage(address: address)
        case .pureVirtual: .pureVirtual
        case .deletedVirtual: .deletedVirtual
        }
    }
}

// MARK: - Storage

extension CPlusPlusClassIndexStore {
    /// One image's index.
    final class Storage: Sendable {
        struct BaseEntry: Sendable {
            let reference: TypeInfoReference
            let isVirtual: Bool
            let offset: Int
        }

        struct ClassRecord: Sendable {
            let value: CPlusPlusClass
            let bases: [BaseEntry]
            /// The class's own group of tables, primary first; empty when it
            /// has none.
            let virtualTables: [VirtualTableRecord]
        }

        /// Ascending by qualified name, then typeinfo offset.
        let classes: [ClassRecord]
        let classIndexByQualifiedName: [String: Int]
        let classIndexByTypeInfoOffset: [Int: Int]
        /// For each class, the classes of the image deriving directly from it.
        let derivedClassIndices: [[Int]]
        /// The provider registry generation this storage was built with.
        let providerGeneration: Int

        init(
            image: IndexedImage,
            symbolStore: CPlusPlusSymbolIndexStore,
            locator: BaseClassLocator,
            providerSnapshot: CPlusPlusClassProviderRegistry.Snapshot
        ) {
            self.providerGeneration = providerSnapshot.generation
            let machO = image.representable
            let slots = ImagePointerSlots(image: image)
            let cacheImageLocator: CacheImageLocator? = if case .file(let file) = image, file.cache != nil {
                CacheImageLocator(cacheOf: file)
            } else {
                nil
            }
            let markers = RuntimeLibraryMarkers(for: image, cacheImageLocator: cacheImageLocator)
            let isOuterFilesetContainer: Bool = if case .file(let file) = image, file.header.fileType == .fileset {
                true
            } else {
                false
            }
            let typeInfos: [TypeInfoRecord]
            let groupsByTypeInfo: [Int: [[VirtualTableRecord]]]
            if isOuterFilesetContainer || (slots.isFilesetImage && !markers.hasAddressOrInternalClassTypeInfoMarkers) {
                typeInfos = []
                groupsByTypeInfo = [:]
            } else {
                typeInfos = TypeInfoScanner.scan(slots, markers: markers)
                let tableScanner = VirtualTableScanner(slots: slots, markers: markers) { address in
                    locator.isCode(address, from: image)
                }
                groupsByTypeInfo = tableScanner.scan(typeInfos: typeInfos)
            }

            var demangler = CPlusPlusDemangler()
            var mangledNamesByLocalOffset: [Int: String] = [:]
            for typeInfo in typeInfos {
                mangledNamesByLocalOffset[typeInfo.offset] = typeInfo.mangledTypeName
            }
            var mangledNamesByExternalReference: [TypeInfoReference: String] = [:]
            func mangledName(of reference: TypeInfoReference) -> String? {
                switch reference {
                case .local(let offset):
                    if let known = mangledNamesByLocalOffset[offset] {
                        return known
                    }
                    guard case .internalPointer(let nameOffset, _) = slots.content(atOffset: offset + 8) else { return nil }
                    return slots.string(atOffset: nameOffset)
                case .boundSymbol(let name, _):
                    return String(name.dropFirst("__ZTI".count))
                case .address:
                    if let known = mangledNamesByExternalReference[reference] {
                        return known
                    }
                    guard let (other, offset) = locator.locate(reference, from: image) else { return nil }
                    let otherSlots = ImagePointerSlots(image: other)
                    guard case .internalPointer(let nameOffset, _) = otherSlots.content(atOffset: offset + 8),
                          let name = otherSlots.string(atOffset: nameOffset) else {
                        return nil
                    }
                    mangledNamesByExternalReference[reference] = name
                    return name
                }
            }
            func location(of reference: TypeInfoReference) -> CPlusPlusClass.Location {
                switch reference {
                case .local(let offset):
                    .sameImage(typeInfoOffset: offset)
                case .boundSymbol(_, let installName):
                    .otherImage(installName: installName)
                case .address:
                    .otherImage(installName: locator.locate(reference, from: image)?.image.imagePath)
                }
            }

            var records: [ClassRecord] = []
            records.reserveCapacity(typeInfos.count)
            for typeInfo in typeInfos {
                let names = Self.names(ofMangledTypeName: typeInfo.mangledTypeName, using: &demangler)
                var bases: [CPlusPlusClass.Base] = []
                var baseEntries: [BaseEntry] = []
                for base in typeInfo.bases {
                    let baseMangledName = mangledName(of: base.reference) ?? ""
                    let isVirtual = base.offsetFlags & 0x1 != 0
                    let offset = Int(base.offsetFlags >> 8)
                    bases.append(CPlusPlusClass.Base(
                        qualifiedName: baseMangledName.isEmpty ? "" : Self.names(ofMangledTypeName: baseMangledName, using: &demangler).qualifiedName,
                        mangledTypeName: baseMangledName,
                        isVirtual: isVirtual,
                        isPublic: base.offsetFlags & 0x2 != 0,
                        offset: offset,
                        location: location(of: base.reference)
                    ))
                    baseEntries.append(BaseEntry(reference: base.reference, isVirtual: isVirtual, offset: offset))
                }
                let groups = groupsByTypeInfo[typeInfo.offset] ?? []
                let virtualTables = Self.ownGroup(among: groups, virtualTableSymbolOffset: symbolStore.symbol(named: "__ZTV" + typeInfo.mangledTypeName, in: machO)?.offset)
                let hasTypeInfoSymbol = symbolStore.symbols(for: typeInfo.offset, in: machO).contains { $0.name.kind == .typeInfo }
                let value = CPlusPlusClass(
                    qualifiedName: names.qualifiedName,
                    scopePath: names.scopePath,
                    baseName: names.baseName,
                    mangledTypeName: typeInfo.mangledTypeName,
                    typeInfoOffset: typeInfo.offset,
                    bases: bases,
                    inheritanceShape: CPlusPlusClass.InheritanceShape(rawValue: typeInfo.inheritanceFlags & 0x3),
                    hasVirtualTable: !virtualTables.isEmpty,
                    hasTypeInfoSymbol: hasTypeInfoSymbol,
                    hasUniqueTypeInfo: typeInfo.hasUniqueName
                )
                records.append(ClassRecord(value: value, bases: baseEntries, virtualTables: virtualTables))
            }

            if !providerSnapshot.providers.isEmpty {
                var recordIndexByQualifiedName: [String: Int] = [:]
                recordIndexByQualifiedName.reserveCapacity(records.count)
                for (index, record) in records.enumerated() where recordIndexByQualifiedName[record.value.qualifiedName] == nil {
                    recordIndexByQualifiedName[record.value.qualifiedName] = index
                }

                for provider in providerSnapshot.providers {
                    let supplementalClasses = provider.supplementalClasses(in: machO, symbolStore: symbolStore)
                    for supplemental in supplementalClasses {
                        let supplementalTables = supplemental.virtualTables.map { table in
                            VirtualTableRecord(
                                addressPointOffset: table.addressPointOffset,
                                offsetToTop: table.offsetToTop,
                                slots: table.slots.map(VirtualSlotRecord.init),
                                declaredFunctionNames: table.declaredFunctionNames
                            )
                        }
                        if let existingIndex = recordIndexByQualifiedName[supplemental.qualifiedName] {
                            let existing = records[existingIndex]
                            let mergedTables = existing.virtualTables.isEmpty ? supplementalTables : existing.virtualTables
                            let mergedInstanceSize = existing.value.instanceSize ?? supplemental.instanceSize
                            if mergedTables.count != existing.virtualTables.count || mergedInstanceSize != existing.value.instanceSize {
                                let enrichedValue = CPlusPlusClass(
                                    qualifiedName: existing.value.qualifiedName,
                                    scopePath: existing.value.scopePath,
                                    baseName: existing.value.baseName,
                                    mangledTypeName: existing.value.mangledTypeName,
                                    typeInfoOffset: existing.value.typeInfoOffset,
                                    bases: existing.value.bases,
                                    inheritanceShape: existing.value.inheritanceShape,
                                    hasVirtualTable: !mergedTables.isEmpty,
                                    hasTypeInfoSymbol: existing.value.hasTypeInfoSymbol,
                                    hasUniqueTypeInfo: existing.value.hasUniqueTypeInfo,
                                    metadataKind: existing.value.metadataKind,
                                    instanceSize: mergedInstanceSize
                                )
                                records[existingIndex] = ClassRecord(
                                    value: enrichedValue,
                                    bases: existing.bases,
                                    virtualTables: mergedTables
                                )
                            }
                            continue
                        }

                        var bases: [CPlusPlusClass.Base] = []
                        var baseEntries: [BaseEntry] = []
                        bases.reserveCapacity(supplemental.bases.count)
                        baseEntries.reserveCapacity(supplemental.bases.count)
                        for base in supplemental.bases {
                            let reference: TypeInfoReference
                            let baseLocation: CPlusPlusClass.Location
                            switch base.target {
                            case .sameImage(let offset):
                                reference = .local(offset: offset)
                                baseLocation = .sameImage(typeInfoOffset: offset)
                            case .externalAddress(let address):
                                reference = .address(address)
                                baseLocation = .otherImage(installName: locator.locate(reference, from: image)?.image.imagePath)
                            case .unresolved(let installName):
                                reference = .boundSymbol(name: "__ZTI" + base.mangledTypeName, installName: installName)
                                baseLocation = .otherImage(installName: installName)
                            }
                            bases.append(CPlusPlusClass.Base(
                                qualifiedName: base.qualifiedName,
                                mangledTypeName: base.mangledTypeName,
                                isVirtual: base.isVirtual,
                                isPublic: base.isPublic,
                                offset: base.offset,
                                location: baseLocation
                            ))
                            baseEntries.append(BaseEntry(
                                reference: reference,
                                isVirtual: base.isVirtual,
                                offset: base.offset
                            ))
                        }

                        let value = CPlusPlusClass(
                            qualifiedName: supplemental.qualifiedName,
                            scopePath: supplemental.scopePath,
                            baseName: supplemental.baseName,
                            mangledTypeName: supplemental.mangledTypeName,
                            typeInfoOffset: supplemental.primaryOffset,
                            bases: bases,
                            inheritanceShape: [],
                            hasVirtualTable: !supplementalTables.isEmpty,
                            hasTypeInfoSymbol: supplemental.hasTypeInfoSymbol,
                            hasUniqueTypeInfo: supplemental.hasUniqueTypeInfo,
                            metadataKind: supplemental.metadataKind,
                            instanceSize: supplemental.instanceSize
                        )
                        recordIndexByQualifiedName[supplemental.qualifiedName] = records.count
                        records.append(ClassRecord(
                            value: value,
                            bases: baseEntries,
                            virtualTables: supplementalTables
                        ))
                    }
                }
            }

            records.sort { ($0.value.qualifiedName, $0.value.typeInfoOffset) < ($1.value.qualifiedName, $1.value.typeInfoOffset) }

            var classIndexByQualifiedName: [String: Int] = [:]
            var classIndexByTypeInfoOffset: [Int: Int] = [:]
            for (classIndex, record) in records.enumerated() {
                if classIndexByQualifiedName[record.value.qualifiedName] == nil {
                    classIndexByQualifiedName[record.value.qualifiedName] = classIndex
                }
                if classIndexByTypeInfoOffset[record.value.typeInfoOffset] == nil {
                    classIndexByTypeInfoOffset[record.value.typeInfoOffset] = classIndex
                }
            }
            var derivedClassIndices = Array(repeating: [Int](), count: records.count)
            for (classIndex, record) in records.enumerated() {
                for base in record.bases {
                    if case .local(let offset) = base.reference, let baseIndex = classIndexByTypeInfoOffset[offset], !derivedClassIndices[baseIndex].contains(classIndex) {
                        derivedClassIndices[baseIndex].append(classIndex)
                    }
                }
            }
            self.classes = records
            self.classIndexByQualifiedName = classIndexByQualifiedName
            self.classIndexByTypeInfoOffset = classIndexByTypeInfoOffset
            self.derivedClassIndices = derivedClassIndices
        }

        func record(atTypeInfoOffset offset: Int) -> ClassRecord? {
            classIndexByTypeInfoOffset[offset].map { classes[$0] }
        }

        /// The qualified name, scope path and base name of a type, from its
        /// typeinfo name; the mangling itself when the demangler does not
        /// parse it.
        static func names(ofMangledTypeName mangledTypeName: String, using demangler: inout CPlusPlusDemangler) -> (qualifiedName: String, scopePath: [String], baseName: String) {
            let parsed = demangler.withParsedName("__ZTS" + mangledTypeName) { parsedName -> (scopePath: [String], baseName: String)? in
                guard parsedName.kind == .typeInfoName, parsedName.scopeComponentCount > 0 else { return nil }
                return (parsedName.scopePath, parsedName.baseName)
            }
            guard let parsed = parsed ?? nil else {
                return (mangledTypeName, [mangledTypeName], mangledTypeName)
            }
            return (parsed.scopePath.joined(separator: "::"), parsed.scopePath, parsed.baseName)
        }

        /// The group of tables that is the class's own: the one at its
        /// `__ZTV` symbol when there is one, else the first. The others are
        /// construction vtables of classes deriving from it.
        static func ownGroup(among groups: [[VirtualTableRecord]], virtualTableSymbolOffset: Int?) -> [VirtualTableRecord] {
            if let virtualTableSymbolOffset,
               let group = groups.first(where: { ($0.first?.addressPointOffset ?? .min) - 16 >= virtualTableSymbolOffset }) {
                return group
            }
            return groups.first ?? []
        }
    }
}

// MARK: - Query-time resolution

/// A class of some image, by its typeinfo.
struct ClassHandle: Hashable {
    let image: IndexedImage
    let typeInfoOffset: Int

    static func == (lhs: ClassHandle, rhs: ClassHandle) -> Bool {
        lhs.image.key == rhs.image.key && lhs.typeInfoOffset == rhs.typeInfoOffset
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(image.key)
        hasher.combine(typeInfoOffset)
    }
}

/// Reads the classes a query walks through, across images, remembering what
/// it read for the length of the query.
final class ClassResolver {
    private let store: CPlusPlusClassIndexStore
    private let symbolStore: CPlusPlusSymbolIndexStore
    private let locator: BaseClassLocator
    private var primarySlotsByClass: [ClassHandle: [VirtualFunctionNaming<ClassHandle>.Slot]?] = [:]
    private var primaryBasesByClass: [ClassHandle: ClassHandle?] = [:]

    init(store: CPlusPlusClassIndexStore, symbolStore: CPlusPlusSymbolIndexStore, locator: BaseClassLocator) {
        self.store = store
        self.symbolStore = symbolStore
        self.locator = locator
    }

    func record(of handle: ClassHandle) -> CPlusPlusClassIndexStore.Storage.ClassRecord? {
        store.storage(in: handle.image.representable)?.record(atTypeInfoOffset: handle.typeInfoOffset)
    }

    func className(of handle: ClassHandle) -> String {
        record(of: handle)?.value.qualifiedName ?? ""
    }

    /// The primary base, by the Itanium ABI's layout rules: the first
    /// non-virtual base at offset zero that has a vtable; failing that, a
    /// virtual base the class's own table places at offset zero — a nearly
    /// empty virtual base, which shares the class's virtual pointer.
    func primaryBase(of handle: ClassHandle) -> ClassHandle? {
        if let known = primaryBasesByClass[handle] {
            return known
        }
        let record = record(of: handle)
        var primaryBase: ClassHandle?
        var firstCandidate: ClassHandle?
        for base in record?.bases ?? [] where !base.isVirtual && base.offset == 0 {
            guard let (image, offset) = locator.locate(base.reference, from: handle.image) else { continue }
            let candidate = ClassHandle(image: image, typeInfoOffset: offset)
            firstCandidate = firstCandidate ?? candidate
            if self.record(of: candidate)?.virtualTables.isEmpty == false {
                primaryBase = candidate
                break
            }
        }
        if primaryBase == nil, firstCandidate == nil, let primaryTable = record?.virtualTables.first(where: { $0.offsetToTop == 0 }) {
            for base in record?.bases ?? [] where base.isVirtual {
                guard handle.image.word(atOffset: primaryTable.addressPointOffset + base.offset) == 0,
                      let (image, offset) = locator.locate(base.reference, from: handle.image) else {
                    continue
                }
                primaryBase = ClassHandle(image: image, typeInfoOffset: offset)
                break
            }
        }
        let result = primaryBase ?? firstCandidate
        primaryBasesByClass.updateValue(result, forKey: handle)
        return result
    }

    func primarySlots(of handle: ClassHandle) -> [VirtualFunctionNaming<ClassHandle>.Slot]? {
        if let known = primarySlotsByClass[handle] {
            return known
        }
        let slots = record(of: handle)?.virtualTables.first { $0.offsetToTop == 0 }.map { table in
            table.slots.enumerated().map { slotIndex, slot in
                describe(slot, declaring: table.declaredFunctionNames[slotIndex], in: handle.image)
            }
        }
        primarySlotsByClass.updateValue(slots, forKey: handle)
        return slots
    }

    /// The name and identity of what a slot of `image` holds.
    /// `declaredFunctionName` is the mangled name a class provider inferred
    /// for the function the slot declares; it counts only where no symbol
    /// names the implementation.
    func describe(_ slot: VirtualSlotRecord, declaring declaredFunctionName: String?, in image: IndexedImage) -> VirtualFunctionNaming<ClassHandle>.Slot {
        let (symbolName, identity) = implementation(of: slot, in: image)
        return .init(
            symbolName: symbolName,
            declaredName: symbolName == nil ? declaredFunctionName.flatMap(CPlusPlusSymbolName.init(mangledName:)) : nil,
            identity: identity
        )
    }

    private func implementation(of slot: VirtualSlotRecord, in image: IndexedImage) -> (symbolName: CPlusPlusSymbolName?, identity: ImplementationIdentity) {
        switch slot {
        case .function(let offset):
            let symbol = functionSymbol(at: offset, in: image)
            return (symbol?.name, ImplementationIdentity(location: location(ofFunctionAt: offset, in: image), mangledName: symbol?.symbol.name))
        case .imported(let symbolName, _):
            return (CPlusPlusSymbolName(mangledName: symbolName), ImplementationIdentity(location: nil, mangledName: symbolName))
        case .otherImage(let address):
            let symbol = locator.image(containing: address, from: image).flatMap { functionSymbol(at: $0.offset, in: $0.image) }
            return (symbol?.name, ImplementationIdentity(location: .absolute(address), mangledName: symbol?.symbol.name))
        case .pureVirtual:
            return (nil, ImplementationIdentity(location: .pureVirtual, mangledName: nil))
        case .deletedVirtual:
            return (nil, ImplementationIdentity(location: .deletedVirtual, mangledName: nil))
        }
    }

    /// Every base subobject of `handle`'s class with its offset in the
    /// class, outermost first: the direct bases and, after each, its own
    /// bases. A virtual base's offset is read from the class's own primary
    /// table; virtual bases of its bases are left out.
    ///
    /// A class met again on its own base chain is not walked again: no class
    /// is its own base, but a malformed binary's type information can say
    /// so, and walking each base's bases down to the depth limit grew as the
    /// base count to the 16th power. A diamond, where a base is reached by
    /// two chains, is walked on each: the subobjects are different ones. Type
    /// information that lists one base over and over makes as many chains
    /// without any class meeting itself, so the walk ends at
    /// ``maximumSubobjectCount``.
    func subobjects(of handle: ClassHandle) -> [(offset: Int, className: String, handle: ClassHandle?)] {
        var subobjects: [(offset: Int, className: String, handle: ClassHandle?)] = []
        appendSubobjects(of: handle, at: 0, depth: 0, rootPrimaryTable: record(of: handle)?.virtualTables.first { $0.offsetToTop == 0 }, classesOnChain: [handle], to: &subobjects)
        return subobjects
    }

    /// More base subobjects than any class has: each takes eight bytes of an
    /// object at least, unless it is empty.
    private static let maximumSubobjectCount = 1 << 14

    private func appendSubobjects(of handle: ClassHandle, at classOffset: Int, depth: Int, rootPrimaryTable: VirtualTableRecord?, classesOnChain: Set<ClassHandle>, to subobjects: inout [(offset: Int, className: String, handle: ClassHandle?)]) {
        guard depth < 16, let record = record(of: handle) else { return }
        for (baseIndex, base) in record.bases.enumerated() {
            guard subobjects.count < Self.maximumSubobjectCount else { return }
            let baseHandle = locator.locate(base.reference, from: handle.image).map { ClassHandle(image: $0.image, typeInfoOffset: $0.offset) }
            let subobjectOffset: Int
            if base.isVirtual {
                guard depth == 0, let rootPrimaryTable,
                      let virtualBaseOffset = handle.image.word(atOffset: rootPrimaryTable.addressPointOffset + base.offset) else {
                    continue
                }
                subobjectOffset = Int(virtualBaseOffset)
            } else {
                // Wrapping: a malformed binary can place a virtual base
                // anywhere, and its bases further on.
                subobjectOffset = classOffset &+ base.offset
            }
            subobjects.append((subobjectOffset, record.value.bases[baseIndex].qualifiedName, baseHandle))
            if let baseHandle, !classesOnChain.contains(baseHandle) {
                appendSubobjects(of: baseHandle, at: subobjectOffset, depth: depth + 1, rootPrimaryTable: rootPrimaryTable, classesOnChain: classesOnChain.union([baseHandle]), to: &subobjects)
            }
        }
    }

    private func functionSymbol(at offset: Int, in image: IndexedImage) -> CPlusPlusSymbol? {
        let symbols = symbolStore.symbols(for: offset, in: image.representable)
        return symbols.first { $0.name.kind != .variable && $0.name.kind != .guardVariable } ?? symbols.first
    }

    private func location(ofFunctionAt offset: Int, in image: IndexedImage) -> ImplementationIdentity.Location {
        switch image {
        case .file(let file):
            if let cache = file.cache {
                return .absolute(UInt64(offset) + UInt64(cache.mainCacheHeader.sharedRegionStart))
            }
            if file.isLoadedFromFileset {
                return .absolute(file.address(forOffset: offset))
            }
            return .local(imagePath: file.imagePath, offset: offset)
        case .process(let processImage):
            return .absolute(UInt64(UInt(bitPattern: processImage.ptr)) + UInt64(offset))
        }
    }
}

extension VirtualSlotRecord {
    fileprivate init(_ slot: CPlusPlusSupplementalVirtualTable.Slot) {
        self = switch slot {
        case .function(let offset): .function(offset: offset)
        case .imported(let symbolName, let installName): .imported(symbolName: symbolName, installName: installName)
        case .otherImage(let address): .otherImage(address: address)
        case .pureVirtual: .pureVirtual
        case .deletedVirtual: .deletedVirtual
        }
    }
}

extension IndexedImage {
    /// The 8 bytes at `offset`, as stored.
    func word(atOffset offset: Int) -> Int64? {
        switch self {
        case .file(let file):
            try? file.readElement(offset: offset) as Int64
        case .process(let processImage):
            processImage.ptr.loadUnaligned(fromByteOffset: offset, as: Int64.self)
        }
    }
}

/// The locators of a store, one per image (or outer fileset container) and set
/// of search paths, so that a query does not locate the same libraries again
/// and sibling kexts in one `MH_FILESET` share a single `FilesetImageLocator`.
final class LocatorCache: Sendable {
    private struct Key: Hashable {
        let imageKey: AnyHashable
        let dependencySearchPaths: [DependencySearchPath]?
    }

    private struct CacheState {
        var locatorsByKey: [Key: BaseClassLocator] = [:]
        var activeFilesetChildKeysByScopeKey: [AnyHashable: Set<AnyHashable>] = [:]
    }

    private let state = Mutex(CacheState())

    private static func locatorScopeKey(for image: IndexedImage) -> AnyHashable {
        if case .file(let file) = image, let fileset = file.fileset {
            return AnyHashable(fileset.identifier)
        }
        return image.key
    }

    func locator(for image: IndexedImage, dependencySearchPaths: [DependencySearchPath]?) -> BaseClassLocator {
        let isFilesetChild: Bool
        let effectiveSearchPaths: [DependencySearchPath]?
        if case .file(let file) = image, file.isLoadedFromFileset || file.header.fileType == .fileset {
            isFilesetChild = file.isLoadedFromFileset
            effectiveSearchPaths = nil
        } else {
            isFilesetChild = false
            effectiveSearchPaths = dependencySearchPaths
        }
        let scopeKey = Self.locatorScopeKey(for: image)
        let key = Key(imageKey: scopeKey, dependencySearchPaths: effectiveSearchPaths)
        let childKey = isFilesetChild ? image.key : nil
        // The key is not `Sendable`: its image key is an `AnyHashable` (of an
        // identifier that can hold a pointer), and `withLock` refuses to
        // store a non-`Sendable` value this thread still holds. Made here,
        // outside the lock, as before: the first `identifier` of a file
        // reads its load commands.
        return state.withLockUnchecked { state in
            if let childKey {
                state.activeFilesetChildKeysByScopeKey[scopeKey, default: []].insert(childKey)
            }
            if let existing = state.locatorsByKey[key] {
                return existing
            }
            let created = BaseClassLocator(root: image, dependencySearchPaths: effectiveSearchPaths)
            state.locatorsByKey[key] = created
            return created
        }
    }

    func remove(for image: IndexedImage) {
        let scopeKey = Self.locatorScopeKey(for: image)
        let isFilesetChild: Bool = if case .file(let file) = image, file.isLoadedFromFileset {
            true
        } else {
            false
        }
        let childKey = isFilesetChild ? image.key : nil
        state.withLockUnchecked { state in
            if let childKey {
                if var activeChildren = state.activeFilesetChildKeysByScopeKey[scopeKey] {
                    activeChildren.remove(childKey)
                    if activeChildren.isEmpty {
                        state.activeFilesetChildKeysByScopeKey.removeValue(forKey: scopeKey)
                        state.locatorsByKey = state.locatorsByKey.filter { $0.key.imageKey != scopeKey }
                    } else {
                        state.activeFilesetChildKeysByScopeKey[scopeKey] = activeChildren
                    }
                }
            } else {
                state.activeFilesetChildKeysByScopeKey.removeValue(forKey: scopeKey)
                state.locatorsByKey = state.locatorsByKey.filter { $0.key.imageKey != scopeKey }
            }
        }
    }
}
