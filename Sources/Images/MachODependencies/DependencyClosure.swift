import Foundation
@_spi(Support) import MachOKit
import MachOKitExtensions

/// How far a `DependencyClosure` follows the load commands.
public enum DependencyTraversal: Sendable, Hashable {
    /// Only the root's own `LC_LOAD_DYLIB`-family entries.
    case direct
    /// The root's own dependencies, and every library one of them re-exports
    /// (`LC_REEXPORT_DYLIB`), recursively — the images dyld searches when it
    /// resolves one of the root's binds. A framework that moved its
    /// implementation into a re-exported library (SwiftUI and SwiftUICore)
    /// exports nothing under its own name for those symbols, so a lookup by
    /// name over the direct dependencies alone misses them.
    ///
    /// The direct dependencies come first, in load-command order; the
    /// libraries re-exported into them follow, breadth-first. A library a
    /// dependency merely links is not followed.
    case directAndReexported
    /// The root's dependencies, their dependencies, and so on — breadth-first.
    case transitive

    /// Whether the traversal follows `dependency` of an image it reached:
    /// every dependency of the root, and beyond the root whatever this
    /// traversal goes on to.
    fileprivate func follows(_ dependency: DependedDylib, ofRoot isRoot: Bool) -> Bool {
        if isRoot { return true }
        switch self {
        case .direct: return false
        case .directAndReexported: return dependency.type == .reexport
        case .transitive: return true
        }
    }
}

/// The dependency images of a root binary, resolved through a
/// `DependencyLocating` strategy.
///
/// `images` is in **resolution order**: the load-command order for a direct
/// traversal, breadth-first for the other two (the root's direct dependencies
/// first, in load-command order, then what the next level adds — every
/// dependency of theirs for a transitive traversal, only the libraries they
/// re-export for `directAndReexported`, and so on). The order is part of the
/// contract, not an implementation detail — a consumer that indexes
/// dependencies lazily (`SwiftLayout.ImageUniverse`) folds them in this order
/// and stops at the first hit, and depth-first would put Foundation's whole
/// subtree ahead of the root's own second Swift dependency. A consumer looking
/// a bound symbol up by name over `directAndReexported` likewise tries the
/// libraries the root names before the ones they re-export.
///
/// Images are deduplicated twice: by bare image name (`DependencyLoadName`),
/// never by load-name spelling, and by image identity
/// (`MachORepresentableWithCache.identifier`, `LC_UUID`-keyed for a file) —
/// the file locator registers an explicit file under its on-disk path, its
/// install name and its bare name, so a root that links the same binary under
/// two load names reaches one image twice, and it is collected once. The root
/// itself is excluded. A dependency the locator cannot find is not an error:
/// its load name is recorded in `unresolvedLoadNames` and traversal
/// continues, so the result degrades per dependency rather than failing
/// whole.
public struct DependencyClosure<MachO: MachORepresentableWithCache>: Sendable {
    public let root: MachO
    public let traversal: DependencyTraversal
    /// The resolved dependency images in resolution order (see the type
    /// documentation), root excluded.
    public let images: [MachO]
    /// Load names no locator could resolve, in encounter order, deduplicated by
    /// bare image name.
    public let unresolvedLoadNames: [String]
    /// Search paths the file locator could not open (always empty for a locator
    /// that has no search paths, such as the in-process one).
    public let searchPathLoadFailures: [DependencySearchPathLoadFailure]

    /// Resolves the closure of `root` through `locator`. The general entry
    /// point; the reader-specific initializers below pick the locator.
    public init(root: MachO, traversal: DependencyTraversal = .transitive, locator: some DependencyLocating<MachO>) {
        self.init(root: root, traversal: traversal, locator: locator, searchPathLoadFailures: [])
    }

    init(root: MachO, traversal: DependencyTraversal, locator: some DependencyLocating<MachO>, searchPathLoadFailures: [DependencySearchPathLoadFailure]) {
        var visitedBareImageNames: Set<String> = [DependencyLoadName.bareImageName(of: root.imagePath)]
        var collectedImageIdentifiers: Set<MachO.Identifier> = [root.identifier]
        var images: [MachO] = []
        var unresolvedLoadNames: [String] = []
        var frontier: [MachO] = [root]
        var isRootLevel = true

        while !frontier.isEmpty {
            var nextFrontier: [MachO] = []
            for image in frontier {
                // Filtered before the visited check: a library one image only
                // links must stay unvisited for another that re-exports it.
                for dependency in image.dependencies where traversal.follows(dependency, ofRoot: isRootLevel) {
                    let loadName = dependency.dylib.name
                    let bareImageName = DependencyLoadName.bareImageName(of: loadName)
                    guard !bareImageName.isEmpty, visitedBareImageNames.insert(bareImageName).inserted else { continue }
                    guard let dependencyImage = locator.locate(loadName: loadName) else {
                        unresolvedLoadNames.append(loadName)
                        continue
                    }
                    // Resolved, but to an image already collected under another
                    // spelling: nothing to add, and nothing to report.
                    guard collectedImageIdentifiers.insert(dependencyImage.identifier).inserted else { continue }
                    images.append(dependencyImage)
                    nextFrontier.append(dependencyImage)
                }
            }
            frontier = traversal == .direct ? [] : nextFrontier
            isRootLevel = false
        }

        self.root = root
        self.traversal = traversal
        self.images = images
        self.unresolvedLoadNames = unresolvedLoadNames
        self.searchPathLoadFailures = searchPathLoadFailures
    }
}

// MARK: - In-process (MachOImage)

extension DependencyClosure where MachO == MachOImage {
    /// Resolves an in-process image's dependencies through the active dyld
    /// (`InProcessDependencyLocator`).
    public init(root: MachOImage, traversal: DependencyTraversal = .transitive) {
        self.init(root: root, traversal: traversal, locator: InProcessDependencyLocator())
    }
}

// MARK: - Offline (MachOFile)

extension DependencyClosure where MachO == MachOFile {
    /// Resolves a file-backed image's dependencies through `searchPaths`
    /// (`FileDependencyLocator`). Fat explicit files contribute the slice
    /// matching the root's architecture; cache images built for none of the
    /// root's platforms are not candidates (`DependencyPlatforms`).
    ///
    /// A root read out of a dyld shared cache resolves in that cache before
    /// any search path, as dyld resolves it. The search paths' default, the
    /// running system's cache, would otherwise lay an image of an archived
    /// cache out against the host's frameworks: macOS 15.5's `URL` is 24 bytes,
    /// the host's 16 from macOS 26 on.
    public init(root: MachOFile, searchPaths: [DependencySearchPath] = [.systemDyldSharedCache], traversal: DependencyTraversal = .transitive) {
        // The cache instance the root was read from, when it came through a
        // `FullDyldCache`, is searched as is; a root read from one cache file
        // names that cache's main file instead. Never `root.fullCache`: it
        // opens the cache on first use and stores it on the root, unguarded,
        // and closures over one root are built from several threads.
        let rootDyldCache = root._cachedFullCache
        var rootCacheSearchPaths: [DependencySearchPath] = []
        if rootDyldCache == nil, root.isLoadedFromDyldCache, let rootFileURL = root.url, let mainCacheFileURL = Self.mainCacheFileURL(ofCacheFileAt: rootFileURL) {
            rootCacheSearchPaths.append(.dyldSharedCache(path: mainCacheFileURL.path))
        }
        let locator = FileDependencyLocator(
            searchPaths: rootCacheSearchPaths + searchPaths,
            preferredCPU: root.header.cpu,
            platforms: DependencyPlatforms.platforms(of: root),
            rootDyldCache: rootDyldCache
        )
        self.init(root: root, traversal: traversal, locator: locator, searchPathLoadFailures: locator.loadFailures)
    }

    /// The main file of the cache a cache file belongs to: every other file
    /// of a cache (`dyld_shared_cache_arm64e.01`, `.25.dylddata`,
    /// `.26.dyldreadonly`, `.81.dyldlinkedit`) is named by it plus one or two
    /// extensions, which is how MachOKit's `fullCache` derives it too.
    static func mainCacheFileURL(ofCacheFileAt url: URL) -> URL? {
        var candidate = url
        for _ in 0 ... 2 {
            if DependencySearchPath.isMainCacheFileName(candidate.lastPathComponent, architectureName: nil) {
                return candidate
            }
            guard !candidate.pathExtension.isEmpty else { return nil }
            candidate = candidate.deletingPathExtension()
        }
        return nil
    }
}
