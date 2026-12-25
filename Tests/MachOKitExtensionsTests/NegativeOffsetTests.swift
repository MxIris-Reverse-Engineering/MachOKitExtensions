#if canImport(Darwin)
import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport

/// An offset below zero — what a relative pointer reaching before the start
/// of an image gives in a malformed binary — reaches the address and fixup
/// helpers before any read could reject it. They converted it to an unsigned
/// offset first and trapped there. Each test runs in a child process: before
/// the fix it crashed.
@Suite
struct NegativeOffsetTests {
    /// A fixup lookup at an offset below zero finds nothing, as one at an
    /// offset holding no fixup does.
    @Test func fixupLookupsBeforeTheStartOfAFileFindNothing() async {
        await #expect(processExitsWith: .success) {
            exit(NegativeOffsetTests.fixupLookupsBeforeTheStartOfAFileFindNothing() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    /// `address(forOffset:)` has an answer for every offset: one below zero
    /// lies that far before the image's start, wrapping as the address space
    /// does. MachOSwiftSection's review adjudication A50 deferred this to
    /// this package's next release in 2026-09.
    @Test func anAddressBeforeTheStartOfAFileIsThatFarBeforeIt() async {
        await #expect(processExitsWith: .success) {
            exit(NegativeOffsetTests.addressBeforeTheStartOfAFileIsThatFarBeforeIt() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    /// An address in a segment that claims a file offset of 2^63, which no
    /// `Int` holds: there is nothing to read, and converting the offset must
    /// not trap before a read can say so.
    @Test func anAddressInASegmentPastEveryOffsetResolvesOutsideTheFile() async {
        await #expect(processExitsWith: .success) {
            exit(NegativeOffsetTests.addressInASegmentPastEveryOffsetResolvesOutsideTheFile() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    // MARK: - Exit test bodies

    static func addressInASegmentPastEveryOffsetResolvesOutsideTheFile() -> Bool {
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(named: "SegmentPastEveryOffset", language: .c, source: "int displacedValue = 1;\n", arguments: ["-arch", "arm64"])
            let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, _ in
                CompiledFixtureCopies.write(UInt64(1) << 63, at: try CompiledFixtureCopies.segmentCommandOffset(named: "__DATA", in: bytes) + 40, in: &bytes)
            }
            let file = try MachOFile(url: copy)
            guard let symbol = file.symbols.first(where: { $0.name == "_displacedValue" }) else { return false }
            return file.resolveOffset(at: UInt64(symbol.offset)) < 0
        } catch {
            return false
        }
    }

    private static func standaloneFile() -> MachOFile? {
        try? HostSlice.machOFile(at: URL(fileURLWithPath: "/usr/lib/dyld"))
    }

    static func fixupLookupsBeforeTheStartOfAFileFindNothing() -> Bool {
        guard let file = standaloneFile() else { return false }
        return file.resolveRebase(fileOffset: -8) == nil
            && file.resolveBind(fileOffset: -8) == nil
            && file.resolveSelfBind(fileOffset: -8) == nil
            && !file.isBind(fileOffset: -8)
    }

    static func addressBeforeTheStartOfAFileIsThatFarBeforeIt() -> Bool {
        guard let file = standaloneFile() else { return false }
        let start = file.address(forOffset: 0)
        return file.address(forOffset: -16) == start &- 16
            && file.addressString(forOffset: -16) == String(start &- 16, radix: 16, uppercase: true)
    }
}
#endif
