import Foundation
import MachOKit
import AssociatedObject
import OSToolbox

public protocol MachORepresentableWithCache: MachORepresentable, Sendable {
    associatedtype Cache: DyldCacheRepresentable
    associatedtype Identifier: Hashable

    var imagePath: String { get }
    var identifier: Identifier { get }
    var cache: Cache? { get }
    var startOffset: Int { get }
    func resolveOffset(at address: UInt64) -> Int
}

public enum MachOTargetIdentifier: Hashable {
    case image(UnsafeRawPointer)
    case file(String)
    /// A file-backed image keyed additionally by its `LC_UUID`. The same install
    /// path can back *different* binaries — the SwiftUI image of two simulator
    /// runtimes lives at `/System/.../SwiftUI` in both — so keying on the path
    /// alone collides in `SharedCache`-backed per-image caches (the symbol
    /// index, …), letting the second-indexed binary read the first's data. The
    /// linker-assigned UUID is unique per build, so it keeps the keys apart.
    /// Preferred over ``versionedFile`` because two consecutive OS builds can
    /// share the same platform and SDK. An image read from a dyld shared cache
    /// is keyed by ``dyldCacheImage`` instead.
    case uuidFile(path: String, uuid: UUID)
    /// A file-backed image keyed additionally by its `LC_BUILD_VERSION`
    /// (platform + SDK). Fallback for binaries that have no `LC_UUID` load
    /// command; weaker than ``uuidFile`` since two OS builds can report the same
    /// platform and SDK.
    case versionedFile(path: String, platform: UInt32, sdk: UInt32)
    /// An image read from a dyld shared cache, keyed additionally by the UUID
    /// of the cache it was read from. `LC_UUID` cannot tell two caches' copies
    /// of one build apart — SwiftUI is the same binary, UUID included, in the
    /// macOS 13.5 and 13.6 caches — yet each cache places it at its own
    /// addresses, and every offset read through the image belongs to that
    /// cache. Keyed by ``uuidFile``, the two copies shared their per-image
    /// caches, and the copy read second followed the first one's class object
    /// offsets into its own cache. `cacheUUID` is the main cache's, so an image
    /// keeps one identity whether its cache was opened as the main file alone
    /// or with every subcache.
    case dyldCacheImage(path: String, uuid: UUID?, cacheUUID: UUID)
    /// An image read from an enclosing `MH_FILESET` binary (such as a macOS 11+
    /// or iOS 16+ kernelcache), keyed additionally by the outer fileset's UUID
    /// so entries of different kernelcache builds never collide in `SharedCache`.
    case filesetImage(path: String, uuid: UUID?, filesetUUID: UUID?)
}

extension MachOFile {
    public func resolveOffset(at address: UInt64) -> Int {
        if let offset = fileOffset(of: address) {
            return offset.cast()
        } else {
            return Int(bitPattern: UInt(truncatingIfNeeded: stripPointerTags(of: address)))
        }
    }
}

extension MachOImage {
    public func resolveOffset(at address: UInt64) -> Int {
        Int(stripPointerTags(of: address)) - Int(bitPattern: ptr)
    }
}

extension MachOFile: MachORepresentableWithCache, @unchecked @retroactive Sendable {
    /// Guards the one store of ``identifier``'s value. It holds no value of
    /// its own: the value is an association of each file.
    private static let identifierStoreLock = Mutex(())

    @AssociatedObject(.retain(.nonatomic))
    private var storedIdentifier: MachOTargetIdentifier?

    /// Computed on the first read and stored once for this `MachOFile`
    /// instance.
    ///
    /// Every `SharedCache` lookup reads it, so every read after the first is
    /// one lock-free association lookup. That is safe because the value is
    /// stored once, under a lock, and never replaced: the association's
    /// nonatomic getter hands it out unretained, and nothing releases it while
    /// the file lives. Stored without the lock, threads racing on a fresh file
    /// each stored their own value, and one reader could be handed a value
    /// another's store had just released — on arm64e the isa check traps.
    public var identifier: MachOTargetIdentifier {
        if let storedIdentifier {
            return storedIdentifier
        }
        let computedIdentifier = makeIdentifier()
        // The identifier is not `Sendable` (`.image` holds a pointer), so the
        // lock hands back only the value an earlier store left, and this
        // thread's own value is returned outside it.
        let earlierIdentifier: MachOTargetIdentifier? = Self.identifierStoreLock.withLock { _ in
            if let storedIdentifier {
                return storedIdentifier
            }
            storedIdentifier = computedIdentifier
            return nil
        }
        return earlierIdentifier ?? computedIdentifier
    }

    /// Reads the load commands **once** and derives the cache identity from the
    /// strongest discriminator available: for an image read from a dyld shared
    /// cache, the cache it was read from plus its `LC_UUID`; otherwise
    /// `LC_UUID` (unique per build), then `LC_BUILD_VERSION` (platform + SDK),
    /// then the bare install path. The result is stored by ``identifier``
    /// because it is read on every `SharedCache` lookup and `loadCommands`
    /// performs file I/O.
    private func makeIdentifier() -> MachOTargetIdentifier {
        let loadCommands = loadCommands
        let uuid = loadCommands.info(of: LoadCommand.uuid)?.uuid
        if let cache {
            return .dyldCacheImage(path: imagePath, uuid: uuid, cacheUUID: cache.mainCacheHeader.uuid)
        }
        if let fileset {
            let filesetUUID = fileset.loadCommands.info(of: LoadCommand.uuid)?.uuid
            // When the outer fileset has no LC_UUID (e.g. stripped or synthetic
            // filesets), qualify `path` with the outer file's path so distinct
            // fileset files on disk never collide in `SharedCache`.
            let qualifiedPath = filesetUUID == nil ? "\(fileset.url.path)#\(imagePath)" : imagePath
            return .filesetImage(path: qualifiedPath, uuid: uuid, filesetUUID: filesetUUID)
        }
        if let uuid {
            return .uuidFile(path: imagePath, uuid: uuid)
        }
        if let buildVersionCommand = loadCommands.buildVersionCommand {
            return .versionedFile(path: imagePath, platform: buildVersionCommand.layout.platform, sdk: buildVersionCommand.layout.sdk)
        }
        return .file(imagePath)
    }

    public var startOffset: Int {
        if let cache {
            headerStartOffsetInCache + cache.fileStartOffset.cast()
        } else {
            headerStartOffset
        }
    }
}

extension MachOImage: MachORepresentableWithCache, @unchecked @retroactive Sendable {
    public var imagePath: String {
        path ?? ""
    }

    public var identifier: MachOTargetIdentifier {
        .image(ptr)
    }

    public var cache: DyldCacheLoaded? {
        // The cache builder flags every image it links into the cache. The load
        // address is no evidence either way: an image outside the cache that is
        // loaded once the process has mapped enough memory sits above
        // `sharedRegionStart` too.
        guard header.isInDyldCache else { return nil }
        return DyldCacheLoaded.cachedCurrent
    }

    public var startOffset: Int {
        if let cache {
            return cache.mainCacheHeader.sharedRegionStart.cast()
        } else {
            return 0
        }
    }
}

extension MachORepresentableWithCache {
    /// The unslid address `offset` stands for. Every offset has one: an
    /// offset below zero — which a relative pointer reaching before the image
    /// gives in a malformed binary — lies that far before the image's start,
    /// and the sum wraps as the address space does. It used to convert the
    /// offset or the sum to an unsigned value first and trap
    /// (MachOSwiftSection review adjudication A50).
    public func address(forOffset offset: Int) -> UInt64 {
        let unsignedOffset = UInt64(bitPattern: Int64(offset))
        if let machOImage = asMachOImage, let cache = machOImage.cache, let slide = cache.slide {
            return UInt64(UInt(bitPattern: machOImage.ptr)) &- UInt64(bitPattern: Int64(slide)) &+ unsignedOffset
        } else if let cache {
            return cache.mainCacheHeader.sharedRegionStart &+ unsignedOffset
        } else {
            if let machOFile = asMachOFile {
                if machOFile.is64Bit {
                    let segments = machOFile.segments64
                    if offset >= 0 {
                        for segment in segments {
                            let fileStart = segment.unsignedFileOffset
                            let fileSize = segment.unsignedFileSize
                            if unsignedOffset >= fileStart, unsignedOffset - fileStart < fileSize {
                                return segment.unsignedVirtualMemoryAddress &+ (unsignedOffset - fileStart)
                            }
                        }
                    }
                    // Zero-fill BSS tail (e.g. __DATA,__bss / __common where vmsize > filesize):
                    // SymbolValueOffsetConverter retains raw virtual addresses for BSS symbols
                    // so they never collide with the next file-backed segment's file offsets.
                    // Skip __PAGEZERO (vmaddr = 0, vmsize = 4 GiB, filesize = 0) so out-of-file
                    // offsets on 64-bit executables still fall through to preferredLoadAddress + offset.
                    for segment in segments where segment.segmentName != "__PAGEZERO" && segment.unsignedVirtualMemorySize > segment.unsignedFileSize {
                        let virtualStart = segment.unsignedVirtualMemoryAddress
                        if unsignedOffset >= virtualStart {
                            let delta = unsignedOffset - virtualStart
                            if delta >= segment.unsignedFileSize, delta < segment.unsignedVirtualMemorySize {
                                return unsignedOffset
                            }
                        }
                    }
                } else {
                    let segments = machOFile.segments32
                    if offset >= 0 {
                        for segment in segments {
                            let fileStart = segment.unsignedFileOffset
                            let fileSize = segment.unsignedFileSize
                            if unsignedOffset >= fileStart, unsignedOffset - fileStart < fileSize {
                                return segment.unsignedVirtualMemoryAddress &+ (unsignedOffset - fileStart)
                            }
                        }
                    }
                    for segment in segments where segment.segmentName != "__PAGEZERO" && segment.unsignedVirtualMemorySize > segment.unsignedFileSize {
                        let virtualStart = segment.unsignedVirtualMemoryAddress
                        if unsignedOffset >= virtualStart {
                            let delta = unsignedOffset - virtualStart
                            if delta >= segment.unsignedFileSize, delta < segment.unsignedVirtualMemorySize {
                                return unsignedOffset
                            }
                        }
                    }
                }
            }
            return (preferredLoadAddress ?? 0) &+ unsignedOffset
        }
    }

    public func addressString(forOffset offset: Int) -> String {
        String(address(forOffset: offset), radix: 16, uppercase: true)
    }
}
