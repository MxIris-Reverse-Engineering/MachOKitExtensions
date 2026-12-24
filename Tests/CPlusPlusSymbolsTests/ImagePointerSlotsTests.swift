import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOReading
import MachOFixtureSupport
import MachOTestingSupport
@testable import CPlusPlusSymbols

/// Reading the pointers of an image's data three ways, checked against the
/// pointers dyld wrote into this process.
@Suite
final class ImagePointerSlotsTests: ClassIndexFixtureTests {
    /// The sections dyld writes only while loading — `__DATA_CONST` and
    /// `__AUTH_CONST` — as offsets the indexes use. The other data sections
    /// may change after loading, so the process need not hold what the file
    /// does.
    private nonisolated static func constantDataRanges(of file: MachOFile) -> [Range<Int>] {
        let sharedRegionStart = file.cache.map { Int($0.mainCacheHeader.sharedRegionStart) }
        return file.sections.filter { $0.segmentName == "__DATA_CONST" || $0.segmentName == "__AUTH_CONST" }.map { section in
            let start = sharedRegionStart.map { section.address - $0 } ?? section.offset
            return start ..< start + section.size
        }
    }

    /// Every pointer of the fixture image's data, read from its file, is the
    /// pointer this process holds at the same place: a rebase points to the
    /// same offset, a bind to the symbol dyld bound.
    @Test func fileSlotsMatchTheProcessForEveryDataPointerOfTheFixtureImage() throws {
        let image = machOImage
        let file = machOFile
        let processSlots = ImagePointerSlots(image: .process(image))
        let fileSlots = ImagePointerSlots(image: .file(file))
        #expect(processSlots.dataSectionRanges == fileSlots.dataSectionRanges)
        let constantRanges = Self.constantDataRanges(of: file)
        var comparedCount = 0
        var mismatches: [String] = []
        fileSlots.forEachDataSlot { offset, content in
            guard constantRanges.contains(where: { $0.contains(offset) }) else { return }
            comparedCount += 1
            let processContent = processSlots.content(atOffset: offset)
            switch content {
            case .internalPointer(let target, _):
                guard case .internalPointer(target, _)? = processContent else {
                    mismatches.append("\(offset): file \(content), process \(String(describing: processContent))")
                    return
                }
            case .boundSymbol(let name, let addend, _):
                guard case .externalAddress(let address)? = processContent else {
                    mismatches.append("\(offset): file \(content), process \(String(describing: processContent))")
                    return
                }
                // dyld bound the slot to the address the symbol has here.
                guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), String(name.dropFirst())),
                      UInt64(UInt(bitPattern: symbol)) & UInt64(InProcessContext.addressMask) == address &- UInt64(addend) else {
                    mismatches.append("\(offset): bound \(name)+\(addend), process holds \(address)")
                    return
                }
            case .externalAddress:
                mismatches.append("\(offset): a standalone file holds an address")
            }
        }
        #expect(comparedCount > 100)
        #expect(mismatches.isEmpty, "\(mismatches.count) of \(comparedCount) differ: \(mismatches.prefix(5))")
    }

    /// JavaScriptCore's constant data in this Mac's dyld shared cache file and
    /// in this process, slot by slot.
    ///
    /// A cache file does not say which of its words are pointers, and reads
    /// every other as one too. dyld does: it writes each pointer anew when it
    /// loads the cache — the file keeps it as an offset — and leaves the rest
    /// as they are. So a slot is a pointer when the process holds another word
    /// there than the file. What the word points to does not tell: two small
    /// integers side by side, 2 and 3, make 0x300000002, which on some boots is
    /// an address of an image.
    private struct CacheSlotComparison {
        /// The slots dyld wrote, by their offset in the cache.
        var comparedOffsets: [Int] = []
        var mismatches: [Int: String] = [:]
        /// The slots the file reads as a pointer and dyld left alone, with the
        /// word they hold.
        var integers: [Int: UInt64] = [:]

        /// `alter` changes what the file is taken to say of a slot.
        init(altering alter: (Int, ImagePointerSlots.Content) -> ImagePointerSlots.Content = { $1 }) throws {
            let path = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/JavaScriptCore"
            let hostCache = try #require(FullDyldCache.cachedHost)
            let file = try #require(hostCache.machOFile(by: .path(path)))
            try #require(dlopen(path, RTLD_NOW) != nil)
            let image = try #require(MachOImage(name: "JavaScriptCore"))
            let sharedRegionStart = UInt64(hostCache.mainCacheHeader.sharedRegionStart)
            let unslidTextAddress = UInt64(try #require(file.segments.first { $0.segmentName == "__TEXT" }).virtualMemoryAddress)
            let slide = UInt64(UInt(bitPattern: image.ptr)) &- unslidTextAddress
            // A cache offset is the unslid address minus the shared region's
            // start; a process offset is from the header.
            let processOffsetDelta = Int(unslidTextAddress - sharedRegionStart)

            let processSlots = ImagePointerSlots(image: .process(image))
            let fileSlots = ImagePointerSlots(image: .file(file))
            let constantRanges = ImagePointerSlotsTests.constantDataRanges(of: file)
            fileSlots.forEachDataSlot { offset, decodedContent in
                guard constantRanges.contains(where: { $0.contains(offset) }),
                      let storedWord = fileSlots.word(atOffset: offset),
                      let processWord = processSlots.word(atOffset: offset - processOffsetDelta)
                else { return }
                guard storedWord != processWord else {
                    integers[offset] = UInt64(bitPattern: processWord)
                    return
                }
                comparedOffsets.append(offset)
                let content = alter(offset, decodedContent)
                let processContent = processSlots.content(atOffset: offset - processOffsetDelta)
                let isSame = switch (content, processContent) {
                case (.internalPointer(let target, _), .internalPointer(let processTarget, _)?): processTarget == target - processOffsetDelta
                case (.externalAddress(let address), .externalAddress(let processAddress)?): processAddress == address &+ slide
                default: false
                }
                if !isSame { mismatches[offset] = "\(offset): cache \(content), process \(String(describing: processContent))" }
            }
        }
    }

    /// The same for JavaScriptCore read out of this Mac's dyld shared cache:
    /// the cache's unslid pointers, moved by the slide, are the process's.
    @Test func cacheSlotsMatchTheProcessForEveryDataPointerOfJavaScriptCore() throws {
        let comparison = try CacheSlotComparison()
        #expect(comparison.comparedOffsets.count > 30_000)
        #expect(comparison.mismatches.isEmpty, "\(comparison.mismatches.count) of \(comparison.comparedOffsets.count) differ: \(comparison.mismatches.values.sorted().prefix(5))")
    }

    /// The comparison sees one pointer among them read wrong, into the image
    /// or out of it, by as little as a slot.
    @Test func aCacheSlotReadWrongIsFound() throws {
        var alteredOffsets: [Int] = []
        var hasAlteredAnInternalPointer = false
        var hasAlteredAnExternalOne = false
        let comparison = try CacheSlotComparison { offset, content in
            switch content {
            case .internalPointer(let target, let topByte) where !hasAlteredAnInternalPointer:
                hasAlteredAnInternalPointer = true
                alteredOffsets.append(offset)
                return .internalPointer(offset: target + 8, topByte: topByte)
            case .externalAddress(let address) where !hasAlteredAnExternalOne:
                hasAlteredAnExternalOne = true
                alteredOffsets.append(offset)
                return .externalAddress(address + 8)
            default:
                return content
            }
        }
        #expect(alteredOffsets.count == 2)
        #expect(comparison.mismatches.keys.sorted() == alteredOffsets.sorted())
    }

    /// JavaScriptCore keeps small integers side by side in its tables. Two of
    /// them make a word that reads as an address, in the file and in this
    /// process: the comparison meets such words, and leaves them out because
    /// dyld did.
    @Test func theComparisonMeetsIntegersThatReadAsAddresses() throws {
        let comparison = try CacheSlotComparison()
        let pairs = comparison.integers.values.filter { (1 ... 0xFFFF).contains($0 >> 32) && $0 & 0xFFFF_FFFF <= 0xFFFF }
        #expect(!pairs.isEmpty, "none among \(comparison.integers.count) words dyld left alone")
    }

    /// `std::exception` of libc++abi, read out of this Mac's dyld shared
    /// cache and from this process, gives the same table.
    @Test func libraryClassOfTheCacheReadsLikeTheProcess() throws {
        let (file, image) = try ProcessImages.cacheFileAndLoadedImage(path: "/usr/lib/libc++abi.dylib")
        let store = CPlusPlusClassIndexStore(symbolStore: .shared)
        for machO in [file as any MachORepresentableWithCache, image] {
            let classes = store.classes(in: machO)
            let exception = try #require(classes.first { $0.qualifiedName == "std::exception" }, "\(classes.count) classes, no std::exception")
            #expect(exception.hasVirtualTable)
            let tables = store.virtualTables(of: exception, in: machO)
            #expect(tables.map { $0.functions.map { $0.name?.baseName } } == [["~exception", "~exception", "what"]])
        }
    }

    @Test func aBindSlotNamesItsSymbolAndLibrary() throws {
        let built = try ClassHierarchyLibraries.built()
        for url in [built.derivedURL, built.legacyDerivedURL] {
            let slots = ImagePointerSlots(image: .file(try HostSlice.machOFile(at: url)))
            var boundNames: [String: String?] = [:]
            slots.forEachDataSlot { _, content in
                if case .boundSymbol(let name, _, let installName) = content {
                    boundNames[name] = installName
                }
            }
            #expect(boundNames["__ZNK7library4Base6secondEv"] == .some("@rpath/libClassHierarchyBase.dylib"), "\(url.lastPathComponent)")
            #expect(boundNames["__ZTIN7library4BaseE"] == .some("@rpath/libClassHierarchyBase.dylib"), "\(url.lastPathComponent)")
        }
    }

    @Test func aWordThatIsNoPointerHasNoContent() throws {
        let file = machOFile
        let image = machOImage
        let left = try #require(CPlusPlusClassIndexStore.shared.class(named: "hierarchy::Left", in: file))
        let table = try #require(CPlusPlusClassIndexStore.shared.virtualTables(of: left, in: file).first)
        // The offset-to-top before the RTTI slot.
        let offsetToTopOffset = table.addressPointOffset - 16
        for slots in [ImagePointerSlots(image: .file(file)), ImagePointerSlots(image: .process(image))] {
            #expect(slots.content(atOffset: offsetToTopOffset) == nil)
            #expect(slots.holdsSmallInteger(atOffset: offsetToTopOffset))
            #expect(slots.word(atOffset: offsetToTopOffset) == 0)
        }
    }
}
