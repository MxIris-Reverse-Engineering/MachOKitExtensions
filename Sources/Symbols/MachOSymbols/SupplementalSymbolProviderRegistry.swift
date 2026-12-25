import Foundation
import MachOKit
import OSToolbox

/// A symbol of an image that the image's own symbol table does not carry.
public struct SupplementalSymbol: Hashable, Sendable {
    /// The name as a symbol table spells it (`__ZN9IOService5startEPS_`).
    public let name: String

    /// The unslid address in the image's own address space.
    public let address: UInt64

    public init(name: String, address: UInt64) {
        self.name = name
        self.address = address
    }
}

/// Supplies names an image's own symbol table leaves out — those a debug
/// symbol file keeps, say.
public protocol SupplementalSymbolProviding: Sendable {
    /// Stable unique identifier used to deduplicate registrations.
    var identifier: String { get }

    /// The symbols to add to `machO`'s own; empty when the provider knows
    /// nothing about it.
    ///
    /// Asked once for every index built of the image. An address the image
    /// names itself keeps its own names, so a provider need not leave those
    /// out.
    func supplementalSymbols(for machO: MachOFile) -> [SupplementalSymbol]
}

/// The providers a symbol sweep asks for the names an image leaves out.
///
/// Register a provider before the first image it knows is read: an index
/// built earlier stays as it is until its store drops it. An image loaded in
/// this process is never asked about, only one read from a file.
public final class SupplementalSymbolProviderRegistry: Sendable {
    /// The registry every sweep asks unless told otherwise.
    public static let shared = SupplementalSymbolProviderRegistry()

    private let providers = Mutex<[any SupplementalSymbolProviding]>([])

    /// An empty registry, for reading images apart from the shared one's
    /// providers — a test, say.
    public init() {}

    /// Registers `provider`, unless one with its
    /// ``SupplementalSymbolProviding/identifier`` already is.
    public func register(_ provider: any SupplementalSymbolProviding) {
        providers.withLock { providers in
            guard !providers.contains(where: { $0.identifier == provider.identifier }) else { return }
            providers.append(provider)
        }
    }

    /// Identifiers of the registered providers, in registration order.
    public var registeredIdentifiers: [String] {
        providers.withLock { $0.map(\.identifier) }
    }

    /// Every provider's symbols for `machO`, in registration order — those at
    /// addresses the image names itself included.
    public func supplementalSymbols(for machO: MachOFile) -> [SupplementalSymbol] {
        // Asked outside the lock: a provider reads files, and may sweep an
        // image itself.
        let registeredProviders = providers.withLock { $0 }
        return registeredProviders.flatMap { $0.supplementalSymbols(for: machO) }
    }
}
