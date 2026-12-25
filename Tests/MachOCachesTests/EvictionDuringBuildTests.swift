import Foundation
import Testing
@_spi(Internals) import MachOCaches

/// An image evicted while its entry is being built. The last owner's claims
/// go with it, so an entry published afterwards had nobody left to evict it
/// and stayed until the process ended.
@Suite
struct EvictionDuringBuildTests {
    /// The builder runs on a thread of its own, held inside its build until
    /// the eviction is over.
    @Test func anEntryEvictedWhileItIsBuiltIsNotKept() {
        let registry = SharedCacheRegistry()
        let group = SharedCacheEvictionGroup("test.evictedDuringBuild")
        let cache = SharedCache<Int>(evictionGroup: group, registry: registry)
        let key = SharedCacheKey(opaque: "image")
        let isBuilding = DispatchSemaphore(value: 0)
        let mayFinish = DispatchSemaphore(value: 0)
        let isDone = DispatchSemaphore(value: 0)

        Thread {
            let built = cache.resolve(key: key) {
                isBuilding.signal()
                mayFinish.wait()
                return 1
            }
            #expect(built == 1, "whoever asked for the entry still gets it")
            isDone.signal()
        }.start()
        isBuilding.wait()
        registry.evict(groups: [group], for: key)
        mayFinish.signal()
        isDone.wait()

        #expect(!cache.containsEntry(for: key))
    }
}
