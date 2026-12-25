#if canImport(Darwin)
import Foundation
import Testing
@_spi(Support) import MachOKit
import MachOKitC
import MachOKitExtensions
import MachOFixtureSupport
import MachOReading
import MachOSymbols

/// A dyld shared cache whose header places its region where no sum or
/// difference with it fits: the addresses made from it trapped. Each test
/// reads a small cache made by hand, in a child process.
@Suite
struct HostileCacheHeaderTests {
    /// A mapping without slide information answers a rebase with the word as
    /// it is stored, and a small one lies below the region.
    @Test func aWordBelowTheRegionIsNoRebase() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                HostileCacheHeaderTests.readsImage(ofCacheAt: 0x1_8000_0000) { image in
                    image.resolveRebase(fileOffset: HostileCacheHeaderTests.smallWordOffset) == nil
                }
            }
        }
    }

    /// The region starts 64 KB below the top of the address space.
    @Test func anOffsetPastTheTopOfTheAddressSpaceIsOutsideTheCache() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                HostileCacheHeaderTests.readsImage(ofCacheAt: UInt64.max - 0xFFFF) { image in
                    let read: UInt32? = try? image.readElement(offset: 0x20000)
                    return read == nil
                }
            }
        }
    }

    @Test func anImageOfACacheAtTheTopOfTheAddressSpaceIsIndexed() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                HostileCacheHeaderTests.readsImage(ofCacheAt: UInt64.max - 0xFFFF) { image in
                    _ = image.startOffset
                    return SymbolIndexStore.shared.offset(ofSymbolNamed: "_missing", in: image) == nil
                }
            }
        }
    }

    /// A subcache that says its region starts below the main cache's.
    @Test func aSubcacheBelowItsMainCacheHasAStartOffset() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                do {
                    let mainCache = try DyldCache(url: HostileCacheHeaderTests.cacheFile(regionStart: 0x1_8000_0000))
                    let subcache = try DyldCache(subcacheUrl: HostileCacheHeaderTests.cacheFile(regionStart: 0x1000_0000), mainCacheHeader: mainCache.header)
                    guard let image = subcache.machOFiles().first(where: { _ in true }) else { return false }
                    return image.startOffset < 0
                } catch {
                    return false
                }
            }
        }
    }

    // MARK: - A cache of one image

    private static let imageFileOffset = 0x4000
    private static let smallWordOffset = 0x5000
    private static let fileSize = 0x8000

    private static func readsImage(ofCacheAt regionStart: UInt64, _ body: (MachOFile) -> Bool) -> Bool {
        do {
            let cache = try DyldCache(url: cacheFile(regionStart: regionStart))
            guard let image = cache.machOFiles().first(where: { _ in true }) else { return false }
            return body(image)
        } catch {
            return false
        }
    }

    private static func cacheFile(regionStart: UInt64) throws -> URL {
        var bytes = Data(count: fileSize)
        func write(_ value: some FixedWidthInteger, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(offset ..< offset + $0.count, with: $0) }
        }
        func write(_ text: String, at offset: Int) {
            bytes.replaceSubrange(offset ..< offset + text.utf8.count, with: text.utf8)
        }
        func writeHeaderField(_ value: some FixedWidthInteger, at field: PartialKeyPath<dyld_cache_header>) throws {
            write(value, at: try #require(MemoryLayout<dyld_cache_header>.offset(of: field)))
        }
        // The header ends where the mappings begin, which is how a reader
        // tells which fields it has. This one ends before the CPU, which the
        // magic then gives.
        let mappingOffset: UInt32 = 0x228
        let slideMappingOffset: UInt32 = 0x260
        let imagesOffset: UInt32 = 0x500
        let imagePathOffset: UInt32 = 0x600
        write("dyld_v1  arm64e", at: 0)
        try writeHeaderField(mappingOffset, at: \.mappingOffset)
        try writeHeaderField(UInt32(1), at: \.mappingCount)
        try writeHeaderField(slideMappingOffset, at: \.mappingWithSlideOffset)
        try writeHeaderField(UInt32(1), at: \.mappingWithSlideCount)
        try writeHeaderField(imagesOffset, at: \.imagesOffset)
        try writeHeaderField(UInt32(1), at: \.imagesCount)
        try writeHeaderField(regionStart, at: \.sharedRegionStart)
        try writeHeaderField(UInt64(fileSize), at: \.sharedRegionSize)
        // Address, size and file offset of the one mapping, listed twice; the
        // second time without slide information.
        for offset in [Int(mappingOffset), Int(slideMappingOffset)] {
            write(regionStart, at: offset)
            write(UInt64(fileSize), at: offset + 8)
        }
        write(regionStart + UInt64(imageFileOffset), at: Int(imagesOffset))
        write(imagePathOffset, at: Int(imagesOffset) + 24)
        write("/usr/lib/libhostile.dylib", at: Int(imagePathOffset))
        // mach_header_64: arm64e, MH_DYLIB, one command, in the cache.
        for (index, field) in [0xFEED_FACF, 0x0100_000C, 0x8000_0002, 6, 1, 72, 0x8000_0000, 0].enumerated() as EnumeratedSequence<[UInt32]> {
            write(field, at: imageFileOffset + index * 4)
        }
        // LC_SEGMENT_64 __TEXT.
        let command = imageFileOffset + 32
        write(UInt32(0x19), at: command)
        write(UInt32(72), at: command + 4)
        write("__TEXT", at: command + 8)
        write(regionStart + UInt64(imageFileOffset), at: command + 24)
        write(UInt64(0x4000), at: command + 32)
        write(UInt64(imageFileOffset), at: command + 40)
        write(UInt64(0x4000), at: command + 48)
        write(UInt64(0x10), at: smallWordOffset)
        let file = try FixtureTemporaryDirectory.makeDirectory(named: "HostileCacheHeader").appendingPathComponent("dyld_shared_cache_arm64e")
        try bytes.write(to: file)
        return file
    }
}
#endif
