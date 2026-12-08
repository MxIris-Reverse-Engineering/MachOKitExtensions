import Foundation
import MachOKit
import MachOKitExtensions
import Testing
import MachODependencies
import MachOFixtureSupport

/// `DependencyTraversal.directAndReexported`: the root's own dependencies, and
/// every library one of them re-exports (`LC_REEXPORT_DYLIB`), recursively —
/// the images dyld searches when it resolves one of the root's binds.
///
/// SwiftUI is the case it exists for: since macOS 15 most of what a SwiftUI
/// client binds to (`ModifiedContent`'s metadata accessor, the opaque type
/// descriptors of `onChange`) is exported by SwiftUICore, which SwiftUI only
/// re-exports, and a client links SwiftUI alone.
@Suite
struct ReexportedDependencyTraversalTests {
    // MARK: - A root linking only SwiftUI, against the host's cache

    @Test func reexportedTraversalIncludesSwiftUICoreForARootLinkingOnlySwiftUI() throws {
        guard let root = try SwiftUIOnlyProbe.machOFile() else { return }
        let rootLoadNames = root.dependencies.map { DependencyLoadName.bareImageName(of: $0.dylib.name) }
        try #require(rootLoadNames.contains("SwiftUI"))
        try #require(!rootLoadNames.contains("SwiftUICore"), "the probe links SwiftUICore itself, so it proves nothing about re-exports")

        let closure = DependencyClosure(root: root, traversal: .directAndReexported)
        let bareImageNames = closure.images.map { DependencyLoadName.bareImageName(of: $0.imagePath) }
        for reexportedBySwiftUI in SwiftUIOnlyProbe.librariesSwiftUIReexports {
            #expect(bareImageNames.contains(reexportedBySwiftUI), "\(reexportedBySwiftUI) is missing from \(bareImageNames)")
        }

        // Every direct dependency comes first, as the direct traversal lists
        // them; SwiftUICore comes after all of them.
        let directClosure = DependencyClosure(root: root, traversal: .direct)
        let directImagePaths = directClosure.images.map(\.imagePath)
        #expect(Array(closure.images.prefix(directImagePaths.count).map(\.imagePath)) == directImagePaths)
        let swiftUICoreIndex = try #require(bareImageNames.firstIndex(of: "SwiftUICore"))
        #expect(swiftUICoreIndex >= directImagePaths.count)
    }

    @Test func directTraversalStillExcludesReexportedLibraries() throws {
        guard let root = try SwiftUIOnlyProbe.machOFile() else { return }
        let closure = DependencyClosure(root: root, traversal: .direct)
        let bareImageNames = closure.images.map { DependencyLoadName.bareImageName(of: $0.imagePath) }
        #expect(bareImageNames.contains("SwiftUI"))
        for reexportedBySwiftUI in SwiftUIOnlyProbe.librariesSwiftUIReexports {
            #expect(!bareImageNames.contains(reexportedBySwiftUI), "\(reexportedBySwiftUI) is not a direct dependency of the probe")
        }
    }

    // MARK: - A graph of compiled libraries

    /// The root links `First`, `Second` and `Plain`, in that order. `First`
    /// and `Second` both re-export `Shared`, which re-exports `Deep`; `Plain`
    /// links `Hidden` without re-exporting it. Re-exported libraries come
    /// after every direct dependency, breadth-first, and a library a direct
    /// dependency merely links is not followed.
    @Test func reexportedLibrariesFollowTheDirectDependenciesInOrder() throws {
        let graph = try ReexportGraph.build()
        let closure = DependencyClosure(root: graph.root, searchPaths: graph.searchPaths, traversal: .directAndReexported)
        let bareImageNames = closure.images.map { DependencyLoadName.bareImageName(of: $0.imagePath) }
        #expect(bareImageNames == ["libFirst", "libSecond", "libPlain", "libShared", "libDeep"])

        // The libraries the traversal leaves out are still where a transitive
        // traversal finds them, so their absence above is the filter's doing.
        let transitiveClosure = DependencyClosure(root: graph.root, searchPaths: graph.searchPaths, traversal: .transitive)
        let transitiveBareImageNames = transitiveClosure.images.map { DependencyLoadName.bareImageName(of: $0.imagePath) }
        #expect(transitiveBareImageNames.contains("libHidden"))
    }

    @Test func aLibraryReexportedTwiceIsCollectedOnce() throws {
        let graph = try ReexportGraph.build()
        for reexporter in [graph.first, graph.second] {
            let reexportedNames = reexporter.dependencies
                .filter { $0.type == .reexport }
                .map { DependencyLoadName.bareImageName(of: $0.dylib.name) }
            try #require(reexportedNames == ["libShared"], "\(reexporter.imagePath) re-exports \(reexportedNames)")
        }

        let closure = DependencyClosure(root: graph.root, searchPaths: graph.searchPaths, traversal: .directAndReexported)
        let bareImageNames = closure.images.map { DependencyLoadName.bareImageName(of: $0.imagePath) }
        #expect(bareImageNames.filter { $0 == "libShared" }.count == 1)
        #expect(!closure.unresolvedLoadNames.contains { DependencyLoadName.bareImageName(of: $0) == "libShared" })
    }

    /// The root links `OnlyLinks` before `Reexports`; the first merely links
    /// `Target`, the second re-exports it. The plain link is met first, so a
    /// traversal that marked a library visited before deciding whether to
    /// follow it would lose `Target` there and skip the re-export after it.
    @Test func aLibraryOneDependencyOnlyLinksIsStillFollowedWhereAnotherReexportsIt() throws {
        let graph = try LinkThenReexportGraph.build()
        let rootLoadNames = graph.root.dependencies.map { DependencyLoadName.bareImageName(of: $0.dylib.name) }
        let onlyLinksIndex = try #require(rootLoadNames.firstIndex(of: "libOnlyLinks"))
        let reexportsIndex = try #require(rootLoadNames.firstIndex(of: "libReexports"))
        try #require(onlyLinksIndex < reexportsIndex, "the plain link must be met first: \(rootLoadNames)")
        let onlyLinksTypes = graph.onlyLinks.dependencies
            .filter { DependencyLoadName.bareImageName(of: $0.dylib.name) == "libTarget" }
            .map(\.type)
        try #require(onlyLinksTypes == [.load], "libOnlyLinks depends on libTarget as \(onlyLinksTypes)")
        let reexportsTypes = graph.reexports.dependencies
            .filter { DependencyLoadName.bareImageName(of: $0.dylib.name) == "libTarget" }
            .map(\.type)
        try #require(reexportsTypes == [.reexport], "libReexports depends on libTarget as \(reexportsTypes)")

        let closure = DependencyClosure(root: graph.root, searchPaths: graph.searchPaths, traversal: .directAndReexported)
        let bareImageNames = closure.images.map { DependencyLoadName.bareImageName(of: $0.imagePath) }
        #expect(bareImageNames == ["libOnlyLinks", "libReexports", "libTarget"])
    }
}

// MARK: - Fixtures

/// A Swift library that imports SwiftUI and uses one of its views, so that
/// SwiftUI is among its load commands and SwiftUICore is not.
private enum SwiftUIOnlyProbe {
    /// What the host's SwiftUI re-exports (`dyld_info -dependents` on macOS
    /// 27.2): the libraries a root linking SwiftUI alone reaches only through
    /// it.
    static let librariesSwiftUIReexports = ["SwiftUICore", "CoreTransferable", "DeveloperToolsSupport"]

    static let source = """
    import SwiftUI

    public struct ProbeView: View {
        public init() {}

        public var body: some View {
            Text("x")
        }
    }
    """

    /// The compiled probe, or `nil` when this host has no dyld shared cache to
    /// resolve SwiftUI in.
    static func machOFile() throws -> MachOFile? {
        guard FullDyldCache.cachedHost != nil else {
            print("skipped: no host dyld shared cache")
            return nil
        }
        let libraryURL = try FixtureCompiler.shared.dynamicLibrary(
            named: "SwiftUIOnlyProbe",
            language: .swift,
            source: source,
            arguments: ["-target", "\(hostArchitectureName)-apple-macos15.0"]
        )
        return try HostSlice.machOFile(at: libraryURL)
    }

    private static var hostArchitectureName: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }
}

/// Seven C libraries linked into the graph the ordering tests read:
///
/// ```
/// Root ── First ══ Shared ══ Deep
///      ├─ Second ══ Shared
///      └─ Plain ── Hidden
/// ```
///
/// `══` is a re-export, `──` a plain link. Every library also links
/// libSystem, which no search path names, so it stays unresolved.
private struct ReexportGraph {
    let root: MachOFile
    let first: MachOFile
    let second: MachOFile
    let searchPaths: [DependencySearchPath]

    static func build() throws -> ReexportGraph {
        let compiler = FixtureCompiler.shared
        let deep = try compiler.dynamicLibrary(named: "Deep", language: .c, source: "int deepValue(void) { return 1; }")
        let shared = try compiler.dynamicLibrary(
            named: "Shared",
            language: .c,
            source: "int sharedValue(void) { return 2; }",
            arguments: ["-Wl,-reexport_library,\(deep.path)"]
        )
        let first = try compiler.dynamicLibrary(
            named: "First",
            language: .c,
            source: "int firstValue(void) { return 3; }",
            arguments: ["-Wl,-reexport_library,\(shared.path)"]
        )
        let second = try compiler.dynamicLibrary(
            named: "Second",
            language: .c,
            source: "int secondValue(void) { return 4; }",
            arguments: ["-Wl,-reexport_library,\(shared.path)"]
        )
        let hidden = try compiler.dynamicLibrary(named: "Hidden", language: .c, source: "int hiddenValue(void) { return 5; }")
        let plain = try compiler.dynamicLibrary(
            named: "Plain",
            language: .c,
            source: "int hiddenValue(void);\nint plainValue(void) { return hiddenValue(); }",
            arguments: [hidden.path]
        )
        let root = try compiler.dynamicLibrary(
            named: "ReexportRoot",
            language: .c,
            source: "int firstValue(void);\nint secondValue(void);\nint plainValue(void);\nint rootValue(void) { return firstValue() + secondValue() + plainValue(); }",
            arguments: [first.path, second.path, plain.path]
        )
        return try ReexportGraph(
            root: HostSlice.machOFile(at: root),
            first: HostSlice.machOFile(at: first),
            second: HostSlice.machOFile(at: second),
            searchPaths: [deep, shared, first, second, hidden, plain].map { DependencySearchPath.machOFile(path: $0.path) }
        )
    }
}

/// Four C libraries: a library linked plainly by the root's first dependency
/// and re-exported by its second.
///
/// ```
/// Root ── OnlyLinks ── Target
///      └─ Reexports ══ Target
/// ```
private struct LinkThenReexportGraph {
    let root: MachOFile
    let onlyLinks: MachOFile
    let reexports: MachOFile
    let searchPaths: [DependencySearchPath]

    static func build() throws -> LinkThenReexportGraph {
        let compiler = FixtureCompiler.shared
        let target = try compiler.dynamicLibrary(named: "Target", language: .c, source: "int targetValue(void) { return 1; }")
        let onlyLinks = try compiler.dynamicLibrary(
            named: "OnlyLinks",
            language: .c,
            source: "int targetValue(void);\nint onlyLinksValue(void) { return targetValue(); }",
            arguments: [target.path]
        )
        let reexports = try compiler.dynamicLibrary(
            named: "Reexports",
            language: .c,
            source: "int reexportsValue(void) { return 2; }",
            arguments: ["-Wl,-reexport_library,\(target.path)"]
        )
        let root = try compiler.dynamicLibrary(
            named: "LinkThenReexportRoot",
            language: .c,
            source: "int onlyLinksValue(void);\nint reexportsValue(void);\nint rootValue(void) { return onlyLinksValue() + reexportsValue(); }",
            arguments: [onlyLinks.path, reexports.path]
        )
        return try LinkThenReexportGraph(
            root: HostSlice.machOFile(at: root),
            onlyLinks: HostSlice.machOFile(at: onlyLinks),
            reexports: HostSlice.machOFile(at: reexports),
            searchPaths: [target, onlyLinks, reexports].map { DependencySearchPath.machOFile(path: $0.path) }
        )
    }
}
