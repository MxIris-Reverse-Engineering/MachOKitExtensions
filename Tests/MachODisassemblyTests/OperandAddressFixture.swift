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
/// - `mergesDisagreeingPaths` builds `variable`'s address on one path and
///   `otherVariable`'s on the other into `x9`, and loads through it where they
///   meet; `mergesAgreeingPaths` builds one address before a branch that skips
///   an instruction; `loadsInALoop` builds one address before a loop and loads
///   through it at the loop's head.
enum OperandAddressFixture {
    static let isSupported = DisassemblyFixture.isSupported

    static let greeting = "hello, disassembly"

    static let assembly = """
        .section __TEXT,__text,regular,pure_instructions

        .globl _callee
        .p2align 2
    _callee:
        ret

        .globl _buildsString
        .p2align 2
    _buildsString:
        adrp x0, Lgreeting@PAGE
        add x0, x0, Lgreeting@PAGEOFF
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
        adrp x8, Lgreeting@PAGE
        adrp x19, Lgreeting@PAGE
        bl _callee
        add x8, x8, Lgreeting@PAGEOFF
        add x19, x19, Lgreeting@PAGEOFF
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

        .section __TEXT,__cstring,cstring_literals
    Lgreeting:
        .asciz "\(greeting)"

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
