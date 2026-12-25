#if os(macOS)
import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
import MachOSymbols

/// A name only the export trie lists, in a slice of a universal file. The
/// trie counts from the slice's header, and so does every offset the index
/// answers; the slice's place in the file was added on top.
@Suite
struct UniversalSliceExportTests {
    @Test func aNameOnlyTheTrieListsIsFiledWithinItsSlice() throws {
        let slice = try Self.slice(exportingAt: 0x100)
        #expect(slice.headerStartOffset == 0x4000)
        #expect(SymbolIndexStore.shared.offset(ofSymbolNamed: Self.exportedName, in: slice) == 0x100)
    }

    /// An offset at the top of the numbers, which the addition of the slice's
    /// place overflowed. In a child process: the overflow trapped.
    @Test func anExportAtTheLargestOffsetIsIndexed() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                guard let slice = try? UniversalSliceExportTests.slice(exportingAt: UInt64(Int64.max)) else { return false }
                return SymbolIndexStore.shared.offset(ofSymbolNamed: UniversalSliceExportTests.exportedName, in: slice) != nil
            }
        }
    }

    private static let exportedName = "_onlyTheTrieListsThis"

    private static func slice(exportingAt offset: UInt64) throws -> MachOFile {
        let library = try FixtureCompiler.shared.dynamicLibrary(named: "UniversalSliceExport", language: .c, source: "int listedFunction(void) { return 1; }\n", arguments: ["-arch", "arm64"])
        let thinCopy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, _ in
            let trie = CompiledFixtureCopies.exportTrie(exporting: exportedName, terminal: [0] + CompiledFixtureCopies.unsignedLEB128(offset))
            try CompiledFixtureCopies.replaceExportTrie(with: trie, in: &bytes)
        }
        guard case .fat(let universalFile) = try File.loadFromFile(url: CompiledFixtureCopies.universalFile(ofSlice: thinCopy)) else {
            throw CompiledFixtureCopies.Failure(description: "not a universal file")
        }
        return try #require(try universalFile.machOFiles().first)
    }
}
#endif
