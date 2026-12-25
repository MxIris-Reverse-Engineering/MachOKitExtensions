import Foundation
import MachOKit

/// A dyld shared cache in a temporary directory whose files are links to an
/// archived cache's, except for the `.symbols` file, which the test chooses:
/// what someone has who copied a cache without it, or beside the wrong one.
///
/// The directory is there for as long as `withMainFile` runs its body: a
/// cache opens its `.symbols` file only when something asks for it.
public enum LinkedDyldSharedCache {
    /// The `.symbols` file to put beside the cache.
    public enum SymbolFile {
        case none
        /// A link to the archived cache's own.
        case original
        /// A link to another cache's.
        case linked(to: URL)
        case contents(Data)
    }

    /// Runs `body` with the main file of a linked copy of `archivedCache`.
    public static func withMainFile<Result>(
        of archivedCache: DyldSharedCachePath,
        symbolFile: SymbolFile,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (URL) async throws -> Result
    ) async throws -> Result {
        let mainFileURL = try makeLinkedCopy(of: archivedCache, symbolFile: symbolFile)
        defer { try? FileManager.default.removeItem(at: mainFileURL.deletingLastPathComponent()) }
        return try await body(mainFileURL)
    }

    /// Runs `body` with the main file of a linked copy of `archivedCache`.
    public static func withMainFile<Result>(
        of archivedCache: DyldSharedCachePath,
        symbolFile: SymbolFile,
        _ body: (URL) throws -> Result
    ) throws -> Result {
        let mainFileURL = try makeLinkedCopy(of: archivedCache, symbolFile: symbolFile)
        defer { try? FileManager.default.removeItem(at: mainFileURL.deletingLastPathComponent()) }
        return try body(mainFileURL)
    }

    /// The main file of a linked copy, in a directory of its own.
    private static func makeLinkedCopy(of archivedCache: DyldSharedCachePath, symbolFile: SymbolFile) throws -> URL {
        let directoryURL = try FixtureTemporaryDirectory.makeDirectory(named: "LinkedDyldSharedCache")
        do {
            return try linkFiles(of: archivedCache, symbolFile: symbolFile, into: directoryURL)
        } catch {
            try? FileManager.default.removeItem(at: directoryURL)
            throw error
        }
    }

    /// Links the files of `archivedCache` into `directoryURL` and returns the
    /// main one's link.
    private static func linkFiles(of archivedCache: DyldSharedCachePath, symbolFile: SymbolFile, into directoryURL: URL) throws -> URL {
        let fileManager = FileManager.default
        let mainFileName = archivedCache.url.lastPathComponent
        let symbolFileName = mainFileName + ".symbols"
        for fileURL in try fileManager.contentsOfDirectory(at: archivedCache.url.deletingLastPathComponent(), includingPropertiesForKeys: nil) {
            let fileName = fileURL.lastPathComponent
            guard fileName == mainFileName || fileName.hasPrefix(mainFileName + "."), fileName != symbolFileName else { continue }
            try fileManager.createSymbolicLink(at: directoryURL.appendingPathComponent(fileName), withDestinationURL: fileURL)
        }
        let symbolFileURL = directoryURL.appendingPathComponent(symbolFileName)
        switch symbolFile {
        case .none:
            break
        case .original:
            try fileManager.createSymbolicLink(at: symbolFileURL, withDestinationURL: URL(fileURLWithPath: archivedCache.path + ".symbols"))
        case .linked(let targetURL):
            try fileManager.createSymbolicLink(at: symbolFileURL, withDestinationURL: targetURL)
        case .contents(let contents):
            try contents.write(to: symbolFileURL)
        }
        return directoryURL.appendingPathComponent(mainFileName)
    }
}

extension DyldSharedCachePath {
    /// Whether the cache's main file is there: the archive is a volume that
    /// need not be mounted.
    public var isAvailable: Bool {
        FileManager.default.fileExists(atPath: path)
    }
}
