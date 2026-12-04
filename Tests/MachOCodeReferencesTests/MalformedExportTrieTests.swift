import Foundation
import Testing
@_spi(Internals) import MachOCodeReferences

/// The renamed re-exports are read from every image's export trie, and a
/// process may load an image whose trie is malformed: its sizes and offsets
/// are read as they stand, so none of them may carry the walk past the
/// trie or trap on its arithmetic.
@Suite
struct MalformedExportTrieTests {
    /// The root node's terminal size is a ULEB128 of `Int.max`, so where its
    /// children start lies past every address — an overflow, were it added to
    /// the cursor as it stands. Read in a child process: a trap ends the
    /// process, not the test run.
    @Test func aTerminalSizePastTheTrieEndsTheNodeWithoutTrapping() async {
        await #expect(processExitsWith: .success) {
            let trie: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]
            let entries = trie.withUnsafeBufferPointer { buffer -> [RenamedReexportIndex.TrieEntry]? in
                guard let base = buffer.baseAddress else { return nil }
                return RenamedReexportIndex.renamedReexports(inTrieAt: base, size: buffer.count)
            }
            // Nothing in it is a re-export.
            guard let entries, entries.isEmpty else { exit(EXIT_FAILURE) }
        }
    }

    /// All 255 edges of the root lead back to the root, in a trie a megabyte
    /// long. The walk was bounded only by how many nodes it took, and each
    /// node it took gave it 255 more — a quarter of a billion pending nodes,
    /// with a name growing one label longer at every step. A node is now
    /// taken once: a well-formed trie reaches each node by one edge. In a
    /// child process, with a watchdog, so that a hang fails the test instead
    /// of stalling the run.
    @Test func edgesBackToANodeAlreadyTakenAreNotFollowed() async {
        await #expect(processExitsWith: .success) {
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(10)) {
                exit(3)
            }
            // No terminal; 255 children, each labelled "a" and at offset 0.
            var trie: [UInt8] = [0x00, 0xFF]
            for _ in 0 ..< 255 {
                trie += [0x61, 0x00, 0x00]
            }
            trie += [UInt8](repeating: 0, count: 1 << 20)
            let entries = trie.withUnsafeBufferPointer { buffer -> [RenamedReexportIndex.TrieEntry]? in
                guard let base = buffer.baseAddress else { return nil }
                return RenamedReexportIndex.renamedReexports(inTrieAt: base, size: buffer.count)
            }
            guard let entries, entries.isEmpty else { exit(EXIT_FAILURE) }
        }
    }
}
