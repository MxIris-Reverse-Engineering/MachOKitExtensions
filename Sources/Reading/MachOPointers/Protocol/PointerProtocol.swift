import MachOKit
import MachOReading
import MachOResolving
import MachOKitExtensions

public protocol PointerProtocol<Pointee>: Resolvable, Sendable, Equatable {
    associatedtype Pointee: Resolvable

    var address: UInt64 { get }

    func resolve(in context: some ReadingContext) throws -> Pointee
    func resolveAny<T: Resolvable>(in context: some ReadingContext) throws -> T
    func resolveAddress<Context: ReadingContext>(in context: Context) throws -> Context.Address
}

extension PointerProtocol {
    public func resolve(in context: some ReadingContext) throws -> Pointee {
        if isNullPointer(address), let pointee = Pointee.valueOfNullPointer {
            return pointee
        }
        return try Pointee.resolve(at: resolveAddress(in: context), in: context)
    }

    public func resolveAny<T: Resolvable>(in context: some ReadingContext) throws -> T {
        return try T.resolve(at: resolveAddress(in: context), in: context)
    }

    public func resolveAddress<Context: ReadingContext>(in context: Context) throws -> Context.Address {
        return try context.addressOfPointee(storedAddress: address)
    }
}

extension ReadingContext {
    /// Where the pointee of a pointer holding `storedAddress` lies.
    ///
    /// Throws for a null pointer read out of memory dyld has already fixed
    /// up, which is what a context without a bind and rebase resolver reads:
    /// nothing is there, and through a `MachOImage` the read that followed
    /// went to address zero and crashed. In a file, zero is also what a
    /// rebase to the image's first byte answers, so it is left to the reader.
    func addressOfPointee(storedAddress: UInt64) throws -> Address {
        // In this order: asking for the resolver takes a dynamic cast.
        if isNullPointer(storedAddress), bindRebaseResolver == nil {
            throw NullPointerError()
        }
        return try addressFromVirtualAddress(storedAddress)
    }
}

/// Whether nothing is left of a stored pointer without its tag bits.
///
/// With the mask this process works out once: `stripPointerTags(of:)` looks
/// up the current image and walks its load commands on every call, and every
/// pointer resolved asks this.
func isNullPointer(_ storedAddress: UInt64) -> Bool {
    UInt(truncatingIfNeeded: storedAddress) & InProcessContext.addressMask == 0
}
