#if canImport(Darwin) && arch(arm64)
import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences

/// A function start comes from the symbol table as well as from
/// `LC_FUNCTION_STARTS`, and the symbol table is not checked by dyld. In
/// this process a start nothing maps must not be read.
@Suite
struct UnmappedFunctionStartTests {
    private final class DiscardingRecording: CodeReferenceRecording {
        func recordCall(to target: ResolvedCallTarget, targetAddress: UInt64, at site: ScanSite, isRuntimeHelperCall: Bool) {}
        func recordIndirectCall(_ evidence: IndirectCallEvidence, at site: ScanSite) {}
        func recordString(_ string: StringLiteralReference, at site: ScanSite) {}
        func recordImportedSymbolReference(named name: String, at site: ScanSite) {}
        func recordFunctionAddressReference(to function: CodeLocation, at site: ScanSite) {}
    }

    /// A loaded library whose symbol for one of its functions, still filed
    /// under `__text`, says the function lies 64 GiB past the library's
    /// start. The scan read the instructions there through a bare pointer and
    /// the process crashed; a start outside every segment of its image is now
    /// not read. In a child process: before the fix it crashed.
    @Test func aStartOutsideEverySegmentOfALoadedImageIsNotRead() async {
        await #expect(processExitsWith: .success) {
            exit(UnmappedFunctionStartTests.loadedLibraryWithAStartOutsideItsSegmentsIsScanned() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    // MARK: - Exit test bodies

    static func loadedLibraryWithAStartOutsideItsSegmentsIsScanned() -> Bool {
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "UnmappedFunctionStart",
                language: .c,
                source: """
                __attribute__((noinline)) int unmappedStartCallee(int value) { return value * 3; }
                int unmappedStartCaller(int value) { return unmappedStartCallee(value) + 1; }
                """,
                arguments: ["-arch", "arm64", "-O1"]
            )
            let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, file in
                let symbolTable = try #require(file.loadCommands.info(of: LoadCommand.symtab))
                let symbolOffset = Int(symbolTable.layout.symoff)
                let stringOffset = Int(symbolTable.layout.stroff)
                for index in 0 ..< Int(symbolTable.layout.nsyms) {
                    let entryOffset = symbolOffset + index * MemoryLayout<nlist_64>.size
                    let nameIndex = bytes[entryOffset ..< entryOffset + 4].withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
                    let nameStart = stringOffset + nameIndex
                    let nameEnd = bytes[nameStart...].firstIndex(of: 0) ?? nameStart
                    guard String(decoding: bytes[nameStart ..< nameEnd], as: UTF8.self) == "_unmappedStartCaller" else { continue }
                    CompiledFixtureCopies.write(UInt64(0x10_0000_0000), at: entryOffset + 8, in: &bytes)
                    return
                }
                throw CompiledFixtureCopies.Failure(description: "no _unmappedStartCaller symbol")
            }
            // The rewritten symbol table voids the linker's signature.
            let signing = Process()
            signing.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signing.arguments = ["--force", "--sign", "-", copy.path]
            try signing.run()
            signing.waitUntilExit()
            guard signing.terminationStatus == 0, dlopen(copy.path, RTLD_NOW) != nil else { return false }

            let rules = RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false })
            guard let images = CodeImageSet.inProcess(rules: rules, visitingRuntimeLibrarySymbols: { _, _ in }),
                  let imageIndex = images.imagePaths.firstIndex(where: { $0.hasSuffix("/" + copy.lastPathComponent) })
            else { return false }
            let table = images.transientFunctionTable(ofImageAt: imageIndex)
            let recording = DiscardingRecording()
            var scanner = ReferenceScanner(images: images, table: table, sessions: [], recording: recording)
            for index in table.starts.indices {
                scanner.scanFunction(at: index)
            }
            return table.starts.count >= 2
        } catch {
            return false
        }
    }
}
#endif
