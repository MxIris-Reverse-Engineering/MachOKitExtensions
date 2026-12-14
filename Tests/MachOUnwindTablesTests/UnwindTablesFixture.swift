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

    /// The library, built once per process.
    static func libraryURL() throws -> URL {
        try FixtureCompiler.shared.dynamicLibrary(named: "UnwindTablesShapes", language: .cPlusPlus, source: source, arguments: ["-O1"])
    }

    /// The same library linked without `__unwind_info`: every frame is
    /// described by `__eh_frame` alone. On arm64 the compiler writes DWARF
    /// unwind only when asked, or the library would have no unwind tables
    /// at all.
    static func libraryWithoutCompactUnwindURL() throws -> URL {
        try FixtureCompiler.shared.dynamicLibrary(
            named: "UnwindTablesShapesWithoutCompactUnwind",
            language: .cPlusPlus,
            source: source,
            arguments: ["-O1", "-femit-dwarf-unwind=always", "-Wl,-no_compact_unwind"]
        )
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
