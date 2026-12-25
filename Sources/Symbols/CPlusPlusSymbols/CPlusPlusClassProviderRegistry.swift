import Foundation
import MachOKitExtensions
import OSToolbox

/// A virtual table supplied by an external ``CPlusPlusClassProviding``
/// provider for binaries built without standard Itanium RTTI.
public struct CPlusPlusSupplementalVirtualTable: Hashable, Sendable {
    public enum Slot: Hashable, Sendable {
        /// A function defined in the same image at `offset`.
        case function(offset: Int)
        /// A function bound by symbol name from another library.
        case imported(symbolName: String, installName: String?)
        /// A function residing in another image at an unslid address (such as
        /// another image in the same `MH_FILESET` or dyld shared cache).
        case otherImage(address: UInt64)
        case pureVirtual
        case deletedVirtual
    }

    /// The offset of the address point (first function slot) in the image.
    public let addressPointOffset: Int

    /// `0` for the primary vtable; negative subobject offset for secondary tables.
    public let offsetToTop: Int

    /// The virtual function slots starting at ``addressPointOffset``.
    public let slots: [Slot]

    /// Mangled names of the functions slots declare, by position in
    /// ``slots`` — for slots whose implementation no symbol names, such as a
    /// pure virtual function or one of a stripped image. A name given here is
    /// inferred: the image itself does not spell it.
    public let declaredFunctionNames: [Int: String]

    public init(addressPointOffset: Int, offsetToTop: Int, slots: [Slot], declaredFunctionNames: [Int: String] = [:]) {
        self.addressPointOffset = addressPointOffset
        self.offsetToTop = offsetToTop
        self.slots = slots
        self.declaredFunctionNames = declaredFunctionNames
    }
}

/// A C++ class supplied by an external ``CPlusPlusClassProviding`` provider
/// (for example, an IOKit `OSMetaClass` or a non-RTTI `__ZTV` class).
public struct CPlusPlusSupplementalClass: Hashable, Sendable {
    public struct Base: Hashable, Sendable {
        public enum Target: Hashable, Sendable {
            /// A base class defined in the same image at `offset` (matching its
            /// `typeInfoOffset` / `primaryOffset`).
            case sameImage(offset: Int)
            /// A base class defined in another image at an unslid virtual
            /// address (such as `superMetaClassAddress` in `com.apple.kernel`).
            case externalAddress(UInt64)
            /// A base class whose target address is unknown, optionally named
            /// by its defining library's install name or bundle identifier.
            case unresolved(installName: String?)
        }

        public let qualifiedName: String
        public let mangledTypeName: String
        public let isVirtual: Bool
        public let isPublic: Bool
        public let offset: Int
        public let target: Target

        public init(
            qualifiedName: String,
            mangledTypeName: String,
            isVirtual: Bool = false,
            isPublic: Bool = true,
            offset: Int = 0,
            target: Target
        ) {
            self.qualifiedName = qualifiedName
            self.mangledTypeName = mangledTypeName
            self.isVirtual = isVirtual
            self.isPublic = isPublic
            self.offset = offset
            self.target = target
        }
    }

    public let qualifiedName: String
    public let scopePath: [String]
    public let baseName: String
    public let mangledTypeName: String
    /// Stable identifying offset within the image (stored as
    /// ``CPlusPlusClass/typeInfoOffset``).
    public let primaryOffset: Int
    public let metadataKind: CPlusPlusClass.MetadataKind
    public let instanceSize: Int?
    public let hasTypeInfoSymbol: Bool
    public let hasUniqueTypeInfo: Bool
    public let bases: [Base]
    public let virtualTables: [CPlusPlusSupplementalVirtualTable]

    public init(
        qualifiedName: String,
        scopePath: [String],
        baseName: String,
        mangledTypeName: String,
        primaryOffset: Int,
        metadataKind: CPlusPlusClass.MetadataKind,
        instanceSize: Int? = nil,
        hasTypeInfoSymbol: Bool = false,
        hasUniqueTypeInfo: Bool = true,
        bases: [Base] = [],
        virtualTables: [CPlusPlusSupplementalVirtualTable] = []
    ) {
        self.qualifiedName = qualifiedName
        self.scopePath = scopePath
        self.baseName = baseName
        self.mangledTypeName = mangledTypeName
        self.primaryOffset = primaryOffset
        self.metadataKind = metadataKind
        self.instanceSize = instanceSize
        self.hasTypeInfoSymbol = hasTypeInfoSymbol
        self.hasUniqueTypeInfo = hasUniqueTypeInfo
        self.bases = bases
        self.virtualTables = virtualTables
    }
}

/// Supplies C++ classes that standard Itanium RTTI scanning cannot discover
/// (such as IOKit `OSMetaClass` hierarchies and `-fno-rtti` kernel vtables).
public protocol CPlusPlusClassProviding: Sendable {
    /// Stable unique identifier used to deduplicate registrations.
    var identifier: String { get }

    /// Returns supplemental C++ classes found in `machO`, or an empty array if
    /// this provider does not apply to `machO`.
    func supplementalClasses(
        in machO: any MachORepresentableWithCache,
        symbolStore: CPlusPlusSymbolIndexStore
    ) -> [CPlusPlusSupplementalClass]
}

/// Thread-safe registry of external ``CPlusPlusClassProviding`` providers
/// consulted by ``CPlusPlusClassIndexStore``.
///
/// Mirrors ``SymbolLanguageRegistry``: external packages (such as
/// `MachOKernelCache`) register once at load time via a C constructor or
/// explicitly for test isolation, and every existing ``CPlusPlusClassIndexStore``
/// cache entry built at an older generation is invalidated automatically on
/// the next query.
public final class CPlusPlusClassProviderRegistry: Sendable {
    public static let shared = CPlusPlusClassProviderRegistry()

    private struct State {
        var providers: [any CPlusPlusClassProviding] = []
        var registrationCount = 0
    }

    private let state = Mutex(State())

    /// Creates an isolated empty registry, primarily for testing.
    public init() {}

    /// Registers `provider` if no provider with the same
    /// ``CPlusPlusClassProviding/identifier`` has registered yet.
    public func register(_ provider: any CPlusPlusClassProviding) {
        state.withLock { state in
            guard !state.providers.contains(where: { $0.identifier == provider.identifier }) else { return }
            state.providers.append(provider)
            state.registrationCount += 1
        }
    }

    /// Identifiers of registered providers, in registration order.
    public var registeredIdentifiers: [String] {
        state.withLock { state in
            state.providers.map(\.identifier)
        }
    }

    var generation: Int {
        state.withLock { state in
            state.registrationCount
        }
    }

    struct Snapshot: Sendable {
        let generation: Int
        let providers: [any CPlusPlusClassProviding]
    }

    func snapshot() -> Snapshot {
        state.withLock { state in
            Snapshot(generation: state.registrationCount, providers: state.providers)
        }
    }
}
