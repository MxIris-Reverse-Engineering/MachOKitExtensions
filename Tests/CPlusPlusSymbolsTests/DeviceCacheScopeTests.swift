#if canImport(Darwin)
import Testing
import MachOFixtureSupport
import MachOKit
import MachOKitExtensions
import MachOSymbols
@testable import CPlusPlusSymbols

/// QuartzCore exports next to nothing of its renderer: in a device's dyld
/// shared cache, every symbol of `CA::Render::Updater` is one the image lists
/// as `<redacted>`.
@Suite(.enabled(if: DyldSharedCachePath.iOS("26.0").isAvailable, "The archived dyld shared caches are not mounted"))
struct DeviceCacheScopeTests {
    @Test("a class a device cache's image does not export has its scope and members")
    func classWithoutExportedMembers() throws {
        let cache = try FullDyldCache(url: DyldSharedCachePath.iOS("26.0").url)
        let quartzCore = try #require(cache.machOFile(by: .path("/System/Library/Frameworks/QuartzCore.framework/QuartzCore")))
        let store = CPlusPlusSymbolIndexStore(languageRegistry: .shared)

        let updater = try #require(store.scope(named: "CA::Render::Updater", in: quartzCore))
        let memberNames = Set(store.members(of: updater, in: quartzCore).map(\.name.baseName))
        #expect(memberNames.isSuperset(of: ["prepare_sublayer0", "prepare_layer0", "layer_node"]))
    }
}
#endif
