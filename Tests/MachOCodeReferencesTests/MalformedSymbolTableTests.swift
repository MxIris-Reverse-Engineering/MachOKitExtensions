#if canImport(Darwin)
import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences

/// A symbol table is read as the file gives it, and a malformed one must
/// not carry a read outside the file. Each test builds a function table for
/// a rewritten copy of a small library in a child process: a crash ends the
/// process, not the test run.
@Suite
struct MalformedSymbolTableTests {
    /// A function symbol whose name index lies past the end of the string
    /// table, near 4 GiB. Its name was read where the index pointed, outside
    /// the file's mapping: the function was named with whatever bytes lay
    /// there, or the process crashed when nothing was mapped. Now the symbol
    /// names nothing, and the function has no name.
    @Test func aNameIndexPastTheStringTableNamesNothing() async {
        await #expect(processExitsWith: .success) {
            exit(MalformedSymbolTableTests.functionTableOfALibraryWithANameIndexPastItsStringTableIsBuilt() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    // MARK: - Exit test bodies

    static func functionTableOfALibraryWithANameIndexPastItsStringTableIsBuilt() -> Bool {
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "NameIndexPastStringTable",
                language: .c,
                source: """
                __attribute__((noinline)) int nameIndexCallee(int value) { return value * 3; }
                int nameIndexCaller(int value) { return nameIndexCallee(value) + 1; }
                """,
                arguments: ["-arch", "arm64", "-O1"]
            )
            var patchedAddress: UInt64?
            let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, file in
                let symbolTable = try #require(file.loadCommands.info(of: LoadCommand.symtab))
                let symbolOffset = Int(symbolTable.layout.symoff)
                let stringOffset = Int(symbolTable.layout.stroff)
                let entrySize = MemoryLayout<nlist_64>.size
                for index in 0 ..< Int(symbolTable.layout.nsyms) {
                    let entryOffset = symbolOffset + index * entrySize
                    let nameIndex = bytes[entryOffset ..< entryOffset + 4].withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
                    let nameStart = stringOffset + nameIndex
                    let nameEnd = bytes[nameStart...].firstIndex(of: 0) ?? nameStart
                    guard String(decoding: bytes[nameStart ..< nameEnd], as: UTF8.self) == "_nameIndexCaller" else { continue }
                    patchedAddress = bytes[entryOffset + 8 ..< entryOffset + 16].withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
                    CompiledFixtureCopies.write(UInt32(0xFFFF_FFF0), at: entryOffset, in: &bytes)
                    return
                }
                throw CompiledFixtureCopies.Failure(description: "no _nameIndexCaller symbol")
            }
            let imageSet = CodeImageSet.files(
                [try MachOFile(url: copy)],
                rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
                visitingRuntimeLibrarySymbols: { _, _ in }
            )
            let table = imageSet.functionTable(ofImageAt: 0)
            guard let patchedAddress, let functionIndex = table.starts.firstIndex(of: patchedAddress) else { return false }
            return table.primaryName(ofFunctionAt: functionIndex) == nil
        } catch {
            return false
        }
    }
}
#endif
