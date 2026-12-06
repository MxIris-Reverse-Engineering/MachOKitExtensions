import Foundation
import MachOKit
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences

/// A library whose functions the disassembly tests decode, linked for the
/// host, arm64 only.
///
/// - `_compiledFunction` and `_compiledCallee` are C, compiled with `-O1` and
///   no vectorization: a function the compiler chose the instructions of, to
///   compare with `otool -tv`. Vector code is left out because otool and
///   Capstone spell vector arrangements differently (swift-capstone's
///   `OtoolAgreement.md`, rule `appleVectorSyntax`).
/// - `_withDataInCode` carries two words in a data-in-code range. Both
///   encode instructions (`ret`, `mov x0, x1`), so a decoder that handed them
///   to Capstone would print those. `.subsections_via_symbols` is what keeps
///   the range: without it the linker writes an empty `LC_DATA_IN_CODE`.
/// - `_withUndecodableWord` carries `0xffffffff`, which Capstone does not
///   decode even in its `appleProprietary` mode, between two instructions.
/// - `_withAppleProprietaryInstructions` carries the AMX instructions
///   `ldx x0` (`0x00201000`) and `set` (`0x00201220`). otool prints both as
///   `.long`: it does not know AMX.
enum DisassemblyFixture {
    static let isSupported: Bool = {
        #if os(macOS) && arch(arm64)
        true
        #else
        false
        #endif
    }()

    static let compiledSource = """
        __attribute__((noinline)) int compiledCallee(int value) {
            return value * 3 + 1;
        }

        int compiledFunction(const int *values, int count) {
            int total = 0;
            for (int index = 0; index < count; index++) {
                if (values[index] > 10) {
                    total += compiledCallee(values[index]);
                } else {
                    total -= values[index];
                }
            }
            return total;
        }
        """

    static let assembly = """
        .section __TEXT,__text,regular,pure_instructions

        .globl _withDataInCode
        .p2align 2
    _withDataInCode:
        mov x0, #1
        b 1f
        .data_region jt32
        .long 0xd65f03c0
        .long 0xaa0103e0
        .end_data_region
    1:
        ret

        .globl _withUndecodableWord
        .p2align 2
    _withUndecodableWord:
        mov x0, #2
        .long 0xffffffff
        add x0, x0, #3
        ret

        .globl _withAppleProprietaryInstructions
        .p2align 2
    _withAppleProprietaryInstructions:
        .long 0x00201000
        .long 0x00201220
        mov x0, #4
        ret

        .subsections_via_symbols

    """

    /// The library, built once per process.
    static func libraryURL() throws -> URL {
        try FixtureCompiler.shared.dynamicLibrary(
            named: "DisassemblyShapes",
            language: .c,
            sourceFiles: [
                FixtureSourceFile(name: "Compiled.c", contents: compiledSource),
                FixtureSourceFile(name: "Shapes.s", contents: assembly),
            ],
            arguments: ["-O1", "-fno-vectorize", "-fno-slp-vectorize"]
        )
    }

    /// A fresh `MachOFile` of the library per call, so that no test sees
    /// another's caches.
    static func machOFile() throws -> MachOFile {
        try HostSlice.machOFile(at: libraryURL())
    }

    /// The library as the only image of an image set, and that image's
    /// function table. The library is linked at 0 and not slid.
    static func imagesAndTable() throws -> (machO: MachOFile, images: CodeImageSet, table: ImageFunctionTable) {
        let machO = try machOFile()
        let images = CodeImageSet.files(
            [machO],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        return (machO, images, images.transientFunctionTable(ofImageAt: 0))
    }

    /// An executable, arm64 only: its symbol table files
    /// `__mh_execute_header` under `__text` at the Mach header, a function
    /// start below the section's own start.
    static func executableURL() throws -> URL {
        try FixtureCompiler.shared.executable(
            named: "DisassemblyExecutable",
            language: .c,
            source: """
            __attribute__((noinline)) int executableHelper(int value) { return value * 3; }
            int main(void) { return executableHelper(2); }
            """,
            arguments: ["-arch", "arm64", "-O1"]
        )
    }

    /// The file at `url` as the only image of a fresh image set, and that
    /// image's function table.
    static func imagesAndTable(ofFileAt url: URL) throws -> (machO: MachOFile, images: CodeImageSet, table: ImageFunctionTable) {
        let machO = try HostSlice.machOFile(at: url)
        let images = CodeImageSet.files(
            [machO],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        return (machO, images, images.transientFunctionTable(ofImageAt: 0))
    }

    /// The unslid address of the symbol `name`.
    static func address(ofSymbolNamed name: String, in machO: MachOFile) throws -> UInt64 {
        guard let symbol = machO.symbols.first(where: { $0.name == name }) else {
            throw FixtureLookupError(description: "no \(name) in the symbol table")
        }
        return UInt64(symbol.offset)
    }
}

struct FixtureLookupError: Error, CustomStringConvertible {
    let description: String
}

/// One line of `otool -tv`: an instruction's address, mnemonic and operands.
struct OtoolInstruction: Equatable {
    let address: UInt64
    let mnemonic: String
    let operandText: String
}

enum OtoolListing {
    /// The instructions `otool -tv` prints under the label `functionName`,
    /// up to the next label.
    static func instructions(ofFunctionNamed functionName: String, inFileAt url: URL) throws -> [OtoolInstruction] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["otool", "-tv", url.path]
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Drained before waiting, or a long listing fills the pipe and both
        // sides wait on each other.
        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw FixtureLookupError(description: "otool -tv exited with \(process.terminationStatus)")
        }
        var instructions: [OtoolInstruction] = []
        var isInFunction = false
        for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            if line.hasSuffix(":") {
                isInFunction = line == "\(functionName):"
                continue
            }
            guard isInFunction else { continue }
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count >= 2, let address = UInt64(fields[0], radix: 16) else { continue }
            instructions.append(OtoolInstruction(address: address, mnemonic: String(fields[1]), operandText: fields.count > 2 ? String(fields[2]) : ""))
        }
        return instructions
    }
}
