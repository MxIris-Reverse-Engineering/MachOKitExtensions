import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOReading
@_spi(Internals) import ARM64InstructionDecoding
@_spi(Internals) import MachOAddressResolution
import MachOFixtureSupport

/// The jump an iOS 27 device cache makes to an image an `adrp` cannot
/// reach: `adr x16, near` / `mov x17, #distance` / `add x16, x16, x17,
/// lsl #21` — `sub` toward a lower address — / `br x16`.
struct FarJumpTrampolineTests {
    /// Leads AudioToolbox's calls to `___cxa_begin_catch` in the archived
    /// iOS 27.0 cache, more than the 4 GB an `adrp` reaches.
    @Test func leadsToAHigherAddress() {
        // adr x16, 0x1b81457c4 / mov x17, #0x84a / add x16, x16, x17, lsl #21 / br x16
        let words: [UInt32] = [0x100F_0530, 0xD281_0951, 0x8B11_5610, 0xD61F_0200]
        #expect(ARM64Trampoline(words: words, at: 0x1_B812_7720) == .computed(target: 0x2_C154_57C4))
    }

    /// Leads calls of caulk in the same cache, as far the other way.
    @Test func leadsToALowerAddress() {
        // adr x16, 0x2c012a494 / mov x17, #0x9c1 / sub x16, x16, x17, lsl #21 / br x16
        let words: [UInt32] = [0x101D_95B0, 0xD281_3831, 0xCB11_5610, 0xD61F_0200]
        #expect(ARM64Trampoline(words: words, at: 0x2_C00E_F1E0) == .computed(target: 0x1_87F2_A494))
    }

    /// Code that looks like the jump and says no target, or another one.
    @Test("code that only looks like a far jump is none", arguments: [
        // The distance is what the code before left in x17.
        ("nothing sets the distance", [0x100F_0530, 0xD503_201F, 0x8B11_5610, 0xD61F_0200]),
        // movk x17, #0x84a keeps the bits that were there.
        ("the distance keeps other bits", [0x100F_0530, 0xF281_0951, 0x8B11_5610, 0xD61F_0200]),
        // ldrsw x17, [x16, x17, lsl #2] / add x16, x16, x17: a switch's table.
        ("the distance is loaded from a table", [0x100F_0530, 0xB8B1_7A11, 0x8B11_0210, 0xD61F_0200]),
        // adr x17 where the distance belongs.
        ("the distance is an address", [0x100F_0530, 0x100F_0531, 0x8B11_5610, 0xD61F_0200]),
        // mov x16, #0x84a after the adr: the address is gone.
        ("the address is overwritten", [0x100F_0530, 0xD281_0950, 0x8B11_5610, 0xD61F_0200]),
        // add x16, x17, x17, lsl #21: no address at all.
        ("the address is a distance", [0x100F_0530, 0xD281_0951, 0x8B11_5630, 0xD61F_0200]),
        // lsr where lsl belongs, and the 32-bit add.
        ("the distance is shifted right", [0x100F_0530, 0xD281_0951, 0x8B51_5610, 0xD61F_0200]),
        ("the sum is 32 bits wide", [0x100F_0530, 0xD281_0951, 0x0B11_5610, 0xD61F_0200]),
        // br x17, blr x16 and ret.
        ("the jump goes through the distance", [0x100F_0530, 0xD281_0951, 0x8B11_5610, 0xD61F_0220]),
        ("a call comes back", [0x100F_0530, 0xD281_0951, 0x8B11_5610, 0xD63F_0200]),
        ("the function returns", [0x100F_0530, 0xD281_0951, 0x8B11_5610, 0xD65F_03C0]),
        // A number is neither a place to jump to nor one to load from.
        ("a jump to a number", [0xD281_0950, 0xD61F_0200, 0xD503_201F, 0xD503_201F]),
        ("a load from a number", [0xD281_0950, 0xF940_0210, 0xD61F_0200, 0xD503_201F]),
        // A function that sets an argument, x1, on its way to another: whoever
        // followed it as a stub would lose the argument.
        // mov x1, #0 / adrp x2 / ldr x2, [x2, #8] / br x2
        ("an argument is set before a slot is loaded", [0xD280_0001, 0x9000_0002, 0xF940_0442, 0xD61F_0040]),
        // adrp x2 / mov x1, #0 / ldr x2, [x2, #8] / br x2
        ("an argument is set between a slot's page and its load", [0x9000_0002, 0xD280_0001, 0xF940_0442, 0xD61F_0040]),
        // mov x1, #0 / nop / ldr x2, slot / br x2
        ("an argument is set before a slot is loaded by its label", [0xD280_0001, 0xD503_201F, 0x5800_0102, 0xD61F_0040]),
        // mov x1, #0 / adrp x16 / add x16, x16, #8 / br x16
        ("an argument is set before an island's jump", [0xD280_0001, 0x9000_0010, 0x9100_2210, 0xD61F_0200]),
        // The same with an address for the argument: `return handler.function(&handler)`.
        // adrp x0 / add x0, x0, #16 / ldr x1, [x0, #8] / br x1
        ("an argument is the address the slot is loaded from", [0x9000_0000, 0x9100_4000, 0xF940_0401, 0xD61F_0020]),
        // adrp x0 / adrp x16 / ldr x16, [x16, #8] / br x16
        ("an argument is an address of its own", [0x9000_0000, 0x9000_0010, 0xF940_0610, 0xD61F_0200]),
        // adrp x0 / adrp x16 / add x16, x16, #8 / br x16
        ("an argument is an address before an island's jump", [0x9000_0000, 0x9000_0010, 0x9100_2210, 0xD61F_0200]),
    ] as [(String, [UInt32])])
    func isNone(_ description: String, words: [UInt32]) {
        #expect(ARM64Trampoline(words: words, at: 0x1_B812_7720) == nil, "\(description)")
    }

    /// Addresses in registers that carry no argument are the trampoline's
    /// own: the pointer an arm64e stub signs with, or the scratch register a
    /// forwarding function goes through.
    @Test("a scratch register is no argument", arguments: [
        // adrp x17 / add x17, x17, #16 / ldr x16, [x17] / braa x16, x17
        ("an arm64e stub", [0x9000_0011, 0x9100_4231, 0xF940_0230, 0xD71F_0A11], 0x1_B812_7010),
        // adrp x8 / ldr x8, [x8, #8] / br x8
        ("a function that forwards through a pointer", [0x9000_0008, 0xF940_0508, 0xD61F_0100, 0xD503_201F], 0x1_B812_7008),
    ] as [(String, [UInt32], UInt64)])
    func loadsItsTarget(_ description: String, words: [UInt32], slotAddress: UInt64) {
        #expect(ARM64Trampoline(words: words, at: 0x1_B812_7720) == .slotLoad(slotAddress: slotAddress), "\(description)")
    }

    private static let archivedIOSCache = DyldSharedCachePath.iOS("27.0")

    /// The chain from AudioToolbox's call ends in libc++abi, where the
    /// cache's `___cxa_begin_catch` is.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: archivedIOSCache.path), "needs the archived iOS 27.0 device cache"))
    func stubChainFollowsAFarJumpToTheFunction() throws {
        let cache = try DyldCache(path: Self.archivedIOSCache)
        let audioToolbox = try #require(cache.machOFile(by: .path("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox")), "the archived cache has no AudioToolbox")
        let stubs = StubChainResolver(machO: audioToolbox, addressSpace: ImageAddressSpace(of: audioToolbox))
        #expect(stubs.hop(at: 0x1_B812_7720) == .island(trampolineAddress: 0x1_B812_7720, target: 0x2_C154_57C4))

        let locator = try #require(CacheImageLocator(cacheOf: audioToolbox))
        #expect(locator.imagePath(containing: 0x2_C154_57C4) == "/usr/lib/libc++abi.dylib")
    }
}
