#if canImport(Darwin)
import Foundation
import Testing
import MachOFixtureSupport
import MachOKit
import MachOKitExtensions
@testable import MachODependencies

/// A cache another file's dependencies are looked up in is opened once for all
/// of them, with everything it reads on first use read beforehand — its
/// `.symbols` file too, which a copy cut short leaves shorter than a header.
@Suite(.enabled(if: DyldSharedCachePath.iOS("26.0").isAvailable, "The archived dyld shared caches are not mounted"))
struct IncompleteSymbolFileOpeningTests {
    @Test("a dependency cache opens beside a .symbols file cut short", arguments: [0, 0x100, 0x228])
    func opensBesideAnIncompleteSymbolFile(byteCount: Int) throws {
        let originalFile = try FileHandle(forReadingFrom: URL(fileURLWithPath: DyldSharedCachePath.iOS("26.0").path + ".symbols"))
        defer { try? originalFile.close() }
        let contents = try originalFile.read(upToCount: byteCount) ?? Data()
        try LinkedDyldSharedCache.withMainFile(of: .iOS("26.0"), symbolFile: .contents(contents)) { mainFileURL in
            let cache = try SharedDyldCacheOpenings.cache(at: mainFileURL)
            #expect(cache.machOFile(by: .path("/usr/lib/libobjc.A.dylib")) != nil)
        }
    }
}
#endif
