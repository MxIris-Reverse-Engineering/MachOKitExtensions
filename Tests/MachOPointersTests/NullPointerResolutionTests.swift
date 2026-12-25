import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOReading
import MachOResolving
import MachOPointers

/// A pointer whose stored value is null. dyld leaves one where a weakly
/// linked symbol is missing: the protocol a conformance names, or the parent
/// of a type, on a system older than the one that introduced it. The slot of
/// a relative indirect pointer is then zero although the pointer itself is
/// not, and what reads through it must see that nothing is there.
@Suite
struct NullPointerResolutionTests {
    // MARK: - This process's memory

    @Test func anIndirectPointerThroughANullSlotResolvesToNil() throws {
        try withNullSlot { (pointerFieldAddress: UnsafeRawPointer) throws in
            let throughPointer = RelativeIndirectablePointer<UInt32?, Pointer<UInt32?>>(relativeOffsetPlusIndirect: Self.slotOffset | 1)
            #expect(try throughPointer.resolve(at: pointerFieldAddress, in: InProcessContext.shared) == nil)

            let alwaysIndirect = RelativeIndirectPointer<UInt32?, Pointer<UInt32?>>(relativeOffset: Self.slotOffset)
            #expect(try alwaysIndirect.resolve(at: pointerFieldAddress, in: InProcessContext.shared) == nil)
        }
    }

    @Test func aSymbolOrElementPointerThroughANullSlotResolvesToNoElement() throws {
        try withNullSlot { (pointerFieldAddress: UnsafeRawPointer) throws in
            let pointer = RelativeSymbolOrElementPointer<UInt32?>(relativeOffsetPlusIndirect: Self.slotOffset | 1)
            let resolved = try pointer.resolve(at: pointerFieldAddress, in: InProcessContext.shared)
            #expect(resolved.isResolved)
            #expect(resolved.asOptional == nil)
        }
    }

    /// A type that has no value for "nothing there" makes reading through a
    /// null pointer an error.
    @Test func aNullPointerToATypeThatIsNotOptionalThrows() throws {
        try withNullSlot { (pointerFieldAddress: UnsafeRawPointer) throws in
            let pointer = RelativeIndirectablePointer<UInt32, Pointer<UInt32>>(relativeOffsetPlusIndirect: Self.slotOffset | 1)
            #expect(throws: (any Error).self) {
                try pointer.resolve(at: pointerFieldAddress, in: InProcessContext.shared)
            }
        }
    }

    // MARK: - A loaded image

    /// Read through a `MachOImage`, address zero turned into the offset from
    /// the image's start back to address zero, and reading there crashed. In
    /// child processes for that reason.
    @Test func aLoadedImageReadsANullSlotAsNil() async {
        await #expect(processExitsWith: .success) {
            exit(NullPointerResolutionTests.loadedImageReadsANullSlotAsNil() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    @Test func aLoadedImageThrowsForANullPointerToATypeThatIsNotOptional() async {
        await #expect(processExitsWith: .success) {
            exit(NullPointerResolutionTests.loadedImageThrowsForANullPointerToATypeThatIsNotOptional() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    // MARK: - Exit test bodies

    static func loadedImageReadsANullSlotAsNil() -> Bool {
        withNullSlot { pointerFieldAddress in
            let image = MachOImage.current()
            let offset = pointerFieldAddress - image.ptr
            let pointer = RelativeSymbolOrElementPointer<UInt32?>(relativeOffsetPlusIndirect: slotOffset | 1)
            let throughPointer = RelativeIndirectablePointer<UInt32?, Pointer<UInt32?>>(relativeOffsetPlusIndirect: slotOffset | 1)
            do {
                let resolved = try pointer.resolve(at: offset, in: image.context)
                let element = try throughPointer.resolve(at: offset, in: image.context)
                return resolved.isResolved && resolved.asOptional == nil && element == nil
            } catch {
                return false
            }
        }
    }

    static func loadedImageThrowsForANullPointerToATypeThatIsNotOptional() -> Bool {
        withNullSlot { pointerFieldAddress in
            let image = MachOImage.current()
            let offset = pointerFieldAddress - image.ptr
            let pointer = RelativeIndirectablePointer<UInt32, Pointer<UInt32>>(relativeOffsetPlusIndirect: slotOffset | 1)
            let symbolOrElement = RelativeSymbolOrElementPointer<UInt32>(relativeOffsetPlusIndirect: slotOffset | 1)
            do {
                _ = try pointer.resolve(at: offset, in: image.context)
                return false
            } catch {}
            do {
                _ = try symbolOrElement.resolve(at: offset, in: image.context)
                return false
            } catch {
                return true
            }
        }
    }

    // MARK: - Helpers

    private static let slotOffset: Int32 = 24

    private func withNullSlot<Result>(_ body: (UnsafeRawPointer) throws -> Result) rethrows -> Result {
        try Self.withNullSlot(body)
    }

    /// Runs `body` with the address of a pointer field whose slot, 24 bytes
    /// on, holds zero.
    private static func withNullSlot<Result>(_ body: (UnsafeRawPointer) throws -> Result) rethrows -> Result {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
        return try body(UnsafeRawPointer(buffer))
    }
}
