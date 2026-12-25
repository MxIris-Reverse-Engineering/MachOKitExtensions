import MachOKit
import MachOReading
import MachOResolving
import MachOKitExtensions

public protocol RelativePointerProtocol<Pointee>: Sendable, Equatable {
    associatedtype Pointee: Resolvable
    associatedtype Offset: FixedWidthInteger & SignedInteger

    var relativeOffset: Offset { get }

    func resolve<Context: ReadingContext>(at address: Context.Address, in context: Context) throws -> Pointee

    func resolveAny<T: Resolvable, Context: ReadingContext>(at address: Context.Address, in context: Context) throws -> T

    func resolveDirectOffset(from offset: Int) -> Int
    func resolveDirectAddress<Context: ReadingContext>(at address: Context.Address, in context: Context) throws -> Context.Address

}

extension RelativePointerProtocol {
    /// The offset this pointer, stored at `offset`, leads to by its number
    /// alone. Right within one segment; use ``resolveDirectOffset(from:in:)``
    /// for a target that may lie in another one of a standalone file.
    public func resolveDirectOffset(from offset: Int) -> Int {
        return Int(offset) + Int(relativeOffset)
    }

    /// The offset in `machO` that this pointer, stored at `offset`, leads to.
    ///
    /// A relative pointer counts in memory. Where it leaves its segment for
    /// one that follows zero-filled memory, the distance in the file is
    /// another, which only the reader knows: ``resolveDirectOffset(from:)``
    /// adds the number as it stands.
    public func resolveDirectOffset(from offset: Int, in machO: some MachORepresentableWithCache & Readable) -> Int {
        MachOContext(machO).advanceAddress(offset, by: Int(relativeOffset))
    }

    public func resolveDirectAddress<Context: ReadingContext>(at address: Context.Address, in context: Context) throws -> Context.Address {
        return context.advanceAddress(address, by: .init(relativeOffset))
    }

    public var isNull: Bool {
        return relativeOffset == 0
    }

    public var isValid: Bool {
        return relativeOffset != 0
    }
}
