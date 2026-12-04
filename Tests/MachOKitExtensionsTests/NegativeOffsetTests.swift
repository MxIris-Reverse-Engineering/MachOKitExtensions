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

    // MARK: - Exit test bodies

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
