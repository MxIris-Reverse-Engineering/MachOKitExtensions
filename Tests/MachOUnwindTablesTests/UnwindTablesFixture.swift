import Foundation
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences

/// A C++ library whose functions catch, clean up and let exceptions through,
/// compiled for the host with `-O1`.
///
/// - `_catchesRuntimeError` catches `std::runtime_error`, a type of
///   libc++abi: its type-table entry is a GOT slot.
/// - `_catchesEverything` catches `...`: a null type-table entry.
/// - `_cleansUp` only runs a destructor: a landing pad with no action.
/// - `_catchesInOrder` tries `std::logic_error`, then `std::runtime_error`:
///   an action chain of two.
/// - `_sharesALandingPad` calls `mayThrow` three times in one `try`, the
///   second inside a scope with a destructor: the first and third calls
///   land at the same pad, in two call-site records with the second's
///   between them.
/// - `_plainFunction` has no landing pad and no language-specific data area.
/// - `_dwarfDescribedCatch` and `_dwarfDescribedPlain` are assembly, the first
///   as clang compiles a `catch (...)` around a call: each carries a
///   `.cfi_escape` (`DW_CFA_GNU_args_size 0`) that compact unwind cannot
///   express, so the linker gives it a DWARF-mode encoding naming its frame
///   description entry. The compiler emits no `__eh_frame` on arm64
///   otherwise, not even when asked with `-femit-dwarf-unwind=always`.
///   `_dwarfDescribedCatch`'s entry carries an LSDA pointer, through a
///   common information entry spelling `zPLR`; `_dwarfDescribedPlain` has no
///   personality and no LSDA (`zR`).
/// - `_dwarfDescribedSignalFrame` is `_dwarfDescribedCatch` marked a signal
///   frame: its common information entry spells `zPLRS`, the one a test
///   rewrites to an augmentation letter no unwinder knows.
enum UnwindTablesFixture {
    static let isSupported: Bool = {
        #if os(macOS) && arch(arm64)
        true
        #else
        false
        #endif
    }()

    static let source = """
        #include <stdexcept>

        extern "C" __attribute__((noinline)) void mayThrow(int value) {
            if (value > 0) throw std::runtime_error("thrown");
        }

        extern "C" int catchesRuntimeError(int value) {
            try {
                mayThrow(value);
            } catch (const std::runtime_error &) {
                return 1;
            }
            return 0;
        }

        extern "C" int catchesEverything(int value) {
            try {
                mayThrow(value);
            } catch (...) {
                return 2;
            }
            return 0;
        }

        struct Guard {
            int *counter;
            ~Guard() { ++*counter; }
        };

        extern "C" void cleansUp(int value, int *counter) {
            Guard guard{counter};
            mayThrow(value);
        }

        extern "C" int catchesInOrder(int value) {
            try {
                mayThrow(value);
            } catch (const std::logic_error &) {
                return 3;
            } catch (const std::runtime_error &) {
                return 4;
            }
            return 0;
        }

        extern "C" int sharesALandingPad(int value, int *counter) {
            try {
                mayThrow(value);
                {
                    Guard guard{counter};
                    mayThrow(value + 1);
                }
                mayThrow(value + 2);
            } catch (...) {
                return 5;
            }
            return 0;
        }

        extern "C" int plainFunction(int value) {
            return value * 2;
        }
        """

    static let dwarfDescribedAssembly = """
            .section __TEXT,__text,regular,pure_instructions

            .globl _dwarfDescribedCatch
            .p2align 2
        _dwarfDescribedCatch:
        Lfunc_begin0:
            .cfi_startproc
            .cfi_personality 155, ___gxx_personality_v0
            .cfi_lsda 16, Lexception0
            stp x29, x30, [sp, #-16]!
            mov x29, sp
            .cfi_def_cfa w29, 16
            .cfi_offset w30, -8
            .cfi_offset w29, -16
            .cfi_escape 0x2e, 0x00
        Ltmp0:
            bl _mayThrow
        Ltmp1:
            mov w0, #0
            ldp x29, x30, [sp], #16
            ret
        Ltmp2:
            bl ___cxa_begin_catch
            bl ___cxa_end_catch
            mov w0, #7
            ldp x29, x30, [sp], #16
            ret
        Lfunc_end0:
            .cfi_endproc

            .globl _dwarfDescribedPlain
            .p2align 2
        _dwarfDescribedPlain:
            .cfi_startproc
            stp x29, x30, [sp, #-16]!
            mov x29, sp
            .cfi_def_cfa w29, 16
            .cfi_offset w30, -8
            .cfi_offset w29, -16
            .cfi_escape 0x2e, 0x00
            bl _mayThrow
            ldp x29, x30, [sp], #16
            ret
            .cfi_endproc

            .section __TEXT,__gcc_except_tab
            .p2align 2, 0x0
        Lexception0:
            .byte 255
            .byte 155
            .uleb128 Lttbase0-Lttbaseref0
        Lttbaseref0:
            .byte 1
            .uleb128 Lcst_end0-Lcst_begin0
        Lcst_begin0:
            .uleb128 Ltmp0-Lfunc_begin0
            .uleb128 Ltmp1-Ltmp0
            .uleb128 Ltmp2-Lfunc_begin0
            .byte 1
            .uleb128 Ltmp1-Lfunc_begin0
            .uleb128 Lfunc_end0-Ltmp1
            .byte 0
            .byte 0
        Lcst_end0:
            .byte 1
            .byte 0
            .p2align 2, 0x0
            .long 0
        Lttbase0:
            .p2align 2, 0x0

            .section __TEXT,__text,regular,pure_instructions
            .globl _dwarfDescribedSignalFrame
            .p2align 2
        _dwarfDescribedSignalFrame:
        Lfunc_begin1:
            .cfi_startproc
            .cfi_personality 155, ___gxx_personality_v0
            .cfi_lsda 16, Lexception1
            .cfi_signal_frame
            stp x29, x30, [sp, #-16]!
            mov x29, sp
            .cfi_def_cfa w29, 16
            .cfi_offset w30, -8
            .cfi_offset w29, -16
            .cfi_escape 0x2e, 0x00
        Ltmp3:
            bl _mayThrow
        Ltmp4:
            mov w0, #0
            ldp x29, x30, [sp], #16
            ret
        Ltmp5:
            bl ___cxa_begin_catch
            bl ___cxa_end_catch
            mov w0, #8
            ldp x29, x30, [sp], #16
            ret
        Lfunc_end1:
            .cfi_endproc

            .section __TEXT,__gcc_except_tab
            .p2align 2, 0x0
        Lexception1:
            .byte 255
            .byte 155
            .uleb128 Lttbase1-Lttbaseref1
        Lttbaseref1:
            .byte 1
            .uleb128 Lcst_end1-Lcst_begin1
        Lcst_begin1:
            .uleb128 Ltmp3-Lfunc_begin1
            .uleb128 Ltmp4-Ltmp3
            .uleb128 Ltmp5-Lfunc_begin1
            .byte 1
            .uleb128 Ltmp4-Lfunc_begin1
            .uleb128 Lfunc_end1-Ltmp4
            .byte 0
            .byte 0
        Lcst_end1:
            .byte 1
            .byte 0
            .p2align 2, 0x0
            .long 0
        Lttbase1:
            .p2align 2, 0x0

        .subsections_via_symbols

        """

    private static let sourceFiles = [
        FixtureSourceFile(name: "Shapes.cpp", contents: source),
        FixtureSourceFile(name: "DwarfDescribed.s", contents: dwarfDescribedAssembly),
    ]

    /// The library, built once per process.
    static func libraryURL() throws -> URL {
        try FixtureCompiler.shared.dynamicLibrary(named: "UnwindTablesShapes", language: .cPlusPlus, sourceFiles: sourceFiles, arguments: ["-O1"])
    }

    /// The same library linked without `__unwind_info`: the two
    /// DWARF-described functions are described by `__eh_frame` alone, and
    /// the compiled ones by nothing.
    static func libraryWithoutCompactUnwindURL() throws -> URL {
        try FixtureCompiler.shared.dynamicLibrary(named: "UnwindTablesShapesWithoutCompactUnwind", language: .cPlusPlus, sourceFiles: sourceFiles, arguments: ["-O1", "-Wl,-no_compact_unwind"])
    }

    /// The file at `url` as the only image of a fresh image set.
    static func images(ofFileAt url: URL) throws -> (machO: MachOFile, images: CodeImageSet) {
        let machO = try HostSlice.machOFile(at: url)
        let images = CodeImageSet.files(
            [machO],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        return (machO, images)
    }

    /// The unslid address of the symbol `name`.
    static func address(ofSymbolNamed name: String, in machO: MachOFile) throws -> UInt64 {
        guard let symbol = machO.symbols.first(where: { $0.name == name }) else {
            throw FixtureLookupError(description: "no \(name) in the symbol table")
        }
        return UInt64(symbol.offset)
    }

    /// The `__TEXT` section `name` of `machO`, as an unslid address range.
    static func sectionRange(named name: String, in machO: MachOFile) -> Range<UInt64>? {
        machO.sections64.first { $0.segmentName == "__TEXT" && $0.sectionName == name }.map { UInt64($0.address) ..< UInt64($0.address + $0.size) }
    }
}

struct FixtureLookupError: Error, CustomStringConvertible {
    let description: String
}

/// Runs a developer tool through `xcrun` and returns what it prints.
enum DeveloperTool {
    static func output(of arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Drained before waiting, or a long listing fills the pipe and both
        // sides wait on each other.
        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw FixtureLookupError(description: "xcrun \(arguments.joined(separator: " ")) exited with \(process.terminationStatus)")
        }
        return String(decoding: output, as: UTF8.self)
    }
}
