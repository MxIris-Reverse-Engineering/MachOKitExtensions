import Foundation
import MachOKit
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences

/// A library written in assembly whose functions make one address operand
/// each kind of way, so that a test pins the exact instruction sequence: the
/// tracking reads machine code, and a compiler would choose its own. Linked
/// for the host, arm64 only, at 0 and not slid.
///
/// - `buildsString` completes an `adrp` with `add`: the address of a C
///   string.
/// - `loadsGlobalOffsetTableSlot` is the `adrp` / `ldr` pair reading
///   `malloc`'s GOT slot; `loadsVariables` reads a variable with `ldr`, the
///   second word of a pair with `ldrsw`, and a pair of words with `ldp`
///   through an address `add` completed; `loadsReferenceSlot` reads a slot of
///   `__DATA,__ref_slots`, a section only a language layer knows holds slots.
/// - `storesVariables` writes a variable with `str` through the page `adrp`
///   built, a pair with `stp` through an address `add` completed, then
///   post-indexes that address — written back, so the next `str` through it
///   writes somewhere unknown.
/// - `loadsLiterals` reads a doubleword and a word placed in a data-in-code
///   range after its `ret`.
/// - `callsAndBranches` makes every kind of branch and call: `cbz`, `tbnz`,
///   `b.eq` forward to its last instruction, a call to `callee` and one to
///   `malloc` through a stub, and the tail branch to `callee`.
/// - `callsClobber` builds a page into `x8`, caller-saved, and `x19`,
///   callee-saved, and completes both after a call.
/// - `buildsAddressWithAdr` builds the address of its own `ret` with `adr`;
///   `prefetchesLiteral` prefetches a doubleword placed in a data-in-code
///   range after its `ret` with a literal `prfm`.
/// - `forgetsAfterTransfer` builds a page into `x8`, caller-saved, and
///   `x19`, callee-saved, tail-branches away, and completes both after the
///   branch, where no branch of the function lands.
/// - `mergesDisagreeingPaths` builds `variable`'s address on one path and
///   `otherVariable`'s on the other into `x9`, and loads through it where they
///   meet; `mergesAgreeingPaths` builds one address before a branch that skips
///   an instruction; `loadsInALoop` builds one address before a loop and loads
///   through it at the loop's head.
/// - `buildsSwiftStringObject` builds ``swiftLiteral``'s address with `add`,
///   then that address less 32 with `sub` — how Swift keeps a large string
///   literal — where ``stringBelowSwiftLiteral`` starts; then builds that
///   string's own address with `add`, and subtracts once more.
///
/// ``greeting`` opens the C string section under a local symbol, `_greeting`,
/// not an assembler-local label — Foundation's C string section holds such
/// symbols too, and no symbol among strings names a string past it.
enum OperandAddressFixture {
    static let isSupported = DisassemblyFixture.isSupported

    static let greeting = "hello, disassembly"

    /// The C string `buildsSwiftStringObject` builds the address of, then
    /// subtracts 32 from.
    static let swiftLiteral = "a large Swift string literal"

    /// A C string 32 bytes long with its terminator, laid right below
    /// ``swiftLiteral``: it starts where the literal's address less 32 lies.
    static let stringBelowSwiftLiteral = "the C string 32 bytes before it"

    static let assembly = """
        .section __TEXT,__text,regular,pure_instructions

        .globl _callee
        .p2align 2
    _callee:
        ret

        .globl _buildsString
        .p2align 2
    _buildsString:
        adrp x0, _greeting@PAGE
        add x0, x0, _greeting@PAGEOFF
        ret

        .globl _loadsGlobalOffsetTableSlot
        .p2align 2
    _loadsGlobalOffsetTableSlot:
        adrp x8, _malloc@GOTPAGE
        ldr x8, [x8, _malloc@GOTPAGEOFF]
        ret

        .globl _loadsVariables
        .p2align 2
    _loadsVariables:
        adrp x8, _variable@PAGE
        ldr x0, [x8, _variable@PAGEOFF]
        adrp x9, _pair@PAGE
        add x9, x9, _pair@PAGEOFF
        ldrsw x1, [x9, #4]
        ldp x2, x3, [x9, #16]
        ret

        .globl _storesVariables
        .p2align 2
    _storesVariables:
        adrp x8, _variable@PAGE
        str x0, [x8, _variable@PAGEOFF]
        adrp x9, _pair@PAGE
        add x9, x9, _pair@PAGEOFF
        stp x0, x1, [x9, #16]
        str x2, [x9], #8
        str x3, [x9]
        ret

        .globl _loadsReferenceSlot
        .p2align 2
    _loadsReferenceSlot:
        adrp x8, Lreference_slot@PAGE
        ldr x0, [x8, Lreference_slot@PAGEOFF]
        ret

        .globl _loadsLiterals
        .p2align 2
    _loadsLiterals:
        ldr x0, Lliteral_doubleword
        ldr w1, Lliteral_word
        ret
        .p2align 3
        .data_region
    Lliteral_doubleword:
        .quad 0x1122334455667788
    Lliteral_word:
        .long 0x99aabbcc
        .long 0
        .end_data_region

        .globl _callsAndBranches
        .p2align 2
    _callsAndBranches:
        cbz x0, 1f
        tbnz w0, #3, 1f
        b.eq 1f
        bl _callee
        bl _malloc
    1:
        b _callee

        .globl _callsClobber
        .p2align 2
    _callsClobber:
        adrp x8, _greeting@PAGE
        adrp x19, _greeting@PAGE
        bl _callee
        add x8, x8, _greeting@PAGEOFF
        add x19, x19, _greeting@PAGEOFF
        ret

        .globl _buildsAddressWithAdr
        .p2align 2
    _buildsAddressWithAdr:
        adr x0, 1f
        nop
    1:
        ret

        .globl _prefetchesLiteral
        .p2align 2
    _prefetchesLiteral:
        prfm pldl1keep, Lprefetched_doubleword
        ret
        .p2align 3
        .data_region
    Lprefetched_doubleword:
        .quad 0x0102030405060708
        .end_data_region

        .globl _forgetsAfterTransfer
        .p2align 2
    _forgetsAfterTransfer:
        adrp x8, _greeting@PAGE
        adrp x19, _greeting@PAGE
        b _callee
        add x8, x8, _greeting@PAGEOFF
        add x19, x19, _greeting@PAGEOFF
        ret

        .globl _mergesDisagreeingPaths
        .p2align 2
    _mergesDisagreeingPaths:
        cmp w1, #1
        b.ne 1f
        adrp x9, _variable@PAGE
        add x9, x9, _variable@PAGEOFF
        b 2f
    1:
        adrp x9, _otherVariable@PAGE
        add x9, x9, _otherVariable@PAGEOFF
    2:
        ldr x0, [x9]
        ret

        .globl _mergesAgreeingPaths
        .p2align 2
    _mergesAgreeingPaths:
        adrp x9, _variable@PAGE
        add x9, x9, _variable@PAGEOFF
        cbz w1, 1f
        mov x0, #1
    1:
        ldr x0, [x9]
        ret

        .globl _loadsInALoop
        .p2align 2
    _loadsInALoop:
        adrp x9, _variable@PAGE
        add x9, x9, _variable@PAGEOFF
    1:
        ldr x0, [x9]
        cbnz x0, 1b
        ret

        .globl _buildsSwiftStringObject
        .p2align 2
    _buildsSwiftStringObject:
        adrp x8, Lswift_literal@PAGE
        add x8, x8, Lswift_literal@PAGEOFF
        sub x0, x8, #0x20
        adrp x9, Lbelow_swift_literal@PAGE
        add x9, x9, Lbelow_swift_literal@PAGEOFF
        sub x1, x8, #0x20
        ret

        .section __TEXT,__cstring,cstring_literals
    _greeting:
        .asciz "\(greeting)"
    Lbelow_swift_literal:
        .asciz "\(stringBelowSwiftLiteral)"
    Lswift_literal:
        .asciz "\(swiftLiteral)"

        .section __DATA,__data
        .p2align 3
        .globl _variable
    _variable:
        .quad 7
        .globl _otherVariable
    _otherVariable:
        .quad 8
        .globl _pair
    _pair:
        .quad 1, 2, 3, 4

        .section __DATA,__ref_slots
        .p2align 3
    Lreference_slot:
        .quad _malloc

        .subsections_via_symbols

    """

    /// The library, built once per process.
    static func libraryURL() throws -> URL {
        try FixtureCompiler.shared.dynamicLibrary(
            named: "OperandAddressShapes",
            language: .c,
            sourceFiles: [FixtureSourceFile(name: "OperandAddressShapes.s", contents: assembly)]
        )
    }

    /// The library as the only image of a fresh image set, and that image's
    /// function table.
    static func imagesAndTable() throws -> (machO: MachOFile, images: CodeImageSet, table: ImageFunctionTable) {
        let machO = try HostSlice.machOFile(at: libraryURL())
        let images = CodeImageSet.files(
            [machO],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        return (machO, images, images.transientFunctionTable(ofImageAt: 0))
    }

    /// The unslid address range of the section `sectionName` of segment
    /// `segmentName`.
    static func range(ofSection sectionName: String, inSegment segmentName: String, of machO: MachOFile) throws -> Range<UInt64> {
        guard let section = machO.sections64.first(where: { $0.segmentName == segmentName && $0.sectionName == sectionName }) else {
            throw FixtureLookupError(description: "no \(segmentName),\(sectionName)")
        }
        return UInt64(section.address) ..< UInt64(section.address + section.size)
    }
}

/// Two standalone libraries, both linked at 0, made one image set: what
/// shows that an address one file's code makes is read in that file alone.
///
/// - `PastTheImage`'s `_branchesPastTheImage` branches a megabyte forward,
///   past every segment of its own library.
/// - `LargeData` reserves four megabytes of zero-filled `__DATA,__bss`,
///   which covers that same unslid address in its own address space.
enum OverlappingFilesFixture {
    /// How far `_branchesPastTheImage` branches.
    static let branchDistance: UInt64 = 0x10_0000

    static func libraryURLs() throws -> (pastTheImage: URL, largeData: URL) {
        let pastTheImage = try FixtureCompiler.shared.dynamicLibrary(
            named: "PastTheImage",
            language: .c,
            sourceFiles: [FixtureSourceFile(name: "PastTheImage.s", contents: """
                .section __TEXT,__text,regular,pure_instructions

                .globl _branchesPastTheImage
                .p2align 2
            _branchesPastTheImage:
                // b . + 0x100000
                .long 0x14040000
                ret

                .subsections_via_symbols

            """)]
        )
        let largeData = try FixtureCompiler.shared.dynamicLibrary(
            named: "LargeData",
            language: .c,
            sourceFiles: [FixtureSourceFile(name: "LargeData.s", contents: """
                .section __TEXT,__text,regular,pure_instructions

                .globl _largeDataFunction
                .p2align 2
            _largeDataFunction:
                ret

                .globl _largeBuffer
                .zerofill __DATA,__bss,_largeBuffer,0x400000,3

                .subsections_via_symbols

            """)]
        )
        return (pastTheImage, largeData)
    }

    /// Both libraries as one image set, `PastTheImage` first, and its
    /// function table.
    static func imagesAndTable() throws -> (pastTheImage: MachOFile, largeData: MachOFile, images: CodeImageSet, table: ImageFunctionTable) {
        let urls = try libraryURLs()
        let pastTheImage = try HostSlice.machOFile(at: urls.pastTheImage)
        let largeData = try HostSlice.machOFile(at: urls.largeData)
        let images = CodeImageSet.files(
            [pastTheImage, largeData],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        return (pastTheImage, largeData, images, images.transientFunctionTable(ofImageAt: 0))
    }
}
