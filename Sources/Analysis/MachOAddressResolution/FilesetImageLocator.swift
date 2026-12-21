import Foundation
import MachOKit
import MachOKitExtensions
import OSToolbox

/// Finds, inside an `MH_FILESET` binary (such as a macOS 11+ or iOS 16+
/// kernelcache), which embedded image owns an unslid virtual address and
/// whether an address lies in executable code.
///
/// Unlike a dyld shared cache, a fileset image's `__TEXT`, `__TEXT_EXEC`,
/// `__DATA_CONST`, and `__DATA` segments are interleaved across the whole
/// fileset rather than laid out contiguously by image, so locating an address
/// requires indexing every child image's non-`__LINKEDIT` segments once.
/// Child `MachOFile` instances opened during indexing are retained and reused
/// so every caller shares their `SharedCache` entries.
@_spi(Internals) public final class FilesetImageLocator: Sendable {
    private struct SegmentRangeEntry: Sendable {
        let range: Range<UInt64>
        let bundleIdentifier: String
    }

    private struct BuiltIndex: Sendable {
        let segmentRanges: [SegmentRangeEntry]
        let prefixMaximumUpperBounds: [UInt64]
        let executableRanges: [Range<UInt64>]
    }

    private struct State: Sendable {
        var openedImagesByBundleIdentifier: [String: MachOFile] = [:]
        var builtIndex: BuiltIndex?
    }

    /// The outer `MH_FILESET` binary this locator indexes.
    @_spi(Internals) public let fileset: MachOFile

    /// Every fileset entry's bundle identifier, in load-command order.
    @_spi(Internals) public let bundleIdentifiers: [String]

    private let entriesByBundleIdentifier: [String: FilesetEntryCommand]
    private let state: Mutex<State>

    /// Creates a locator for the fileset enclosing `machO`, or for `machO`
    /// itself when `machO` is an `MH_FILESET`. Returns `nil` for standalone
    /// and dyld-shared-cache files.
    @_spi(Internals) public init?(filesetOf machO: MachOFile) {
        let outerFileset: MachOFile
        if let parent = machO.fileset {
            outerFileset = parent
        } else if machO.header.fileType == .fileset {
            outerFileset = machO
        } else {
            return nil
        }

        let entries = outerFileset.filesetEntries
        guard !entries.isEmpty else { return nil }

        var identifiers: [String] = []
        identifiers.reserveCapacity(entries.count)
        var byIdentifier: [String: FilesetEntryCommand] = [:]
        byIdentifier.reserveCapacity(entries.count)
        for entry in entries {
            let identifier = entry.entryId(in: outerFileset)
            guard !identifier.isEmpty else { continue }
            identifiers.append(identifier)
            if byIdentifier[identifier] == nil {
                byIdentifier[identifier] = entry
            }
        }
        guard !identifiers.isEmpty else { return nil }

        var initialState = State()
        if machO.isLoadedFromFileset, !machO.imagePath.isEmpty {
            initialState.openedImagesByBundleIdentifier[machO.imagePath] = machO
        }

        self.fileset = outerFileset
        self.bundleIdentifiers = identifiers
        self.entriesByBundleIdentifier = byIdentifier
        self.state = Mutex(initialState)
    }

    /// The embedded `MachOFile` for `bundleIdentifier`, opened lazily and
    /// cached for reuse across queries.
    @_spi(Internals) public func image(forBundleIdentifier bundleIdentifier: String) -> MachOFile? {
        if let existing = state.withLock({ $0.openedImagesByBundleIdentifier[bundleIdentifier] }) {
            return existing
        }
        guard let entry = entriesByBundleIdentifier[bundleIdentifier],
              let opened = try? fileset.filesetMachOFile(for: entry) else {
            return nil
        }
        return state.withLock { state in
            if let existing = state.openedImagesByBundleIdentifier[bundleIdentifier] {
                return existing
            }
            state.openedImagesByBundleIdentifier[bundleIdentifier] = opened
            return opened
        }
    }

    /// The bundle identifier of the embedded image owning `address`, or `nil`
    /// if no non-`__LINKEDIT` child segment covers it.
    @_spi(Internals) public func bundleIdentifier(containing address: UInt64) -> String? {
        let index = ensureBuiltIndex()
        let entries = index.segmentRanges
        guard !entries.isEmpty else { return nil }

        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].range.lowerBound <= address {
                low = middle + 1
            } else {
                high = middle
            }
        }
        var probe = low - 1
        while probe >= 0 && index.prefixMaximumUpperBounds[probe] > address {
            if entries[probe].range.contains(address) {
                return entries[probe].bundleIdentifier
            }
            probe -= 1
        }
        return nil
    }

    /// The embedded `MachOFile` owning `address`, if any.
    @_spi(Internals) public func image(containing address: UInt64) -> MachOFile? {
        guard let identifier = bundleIdentifier(containing: address) else { return nil }
        return image(forBundleIdentifier: identifier)
    }

    /// Whether `address` lies inside any executable code range of any embedded
    /// image in the fileset (including `__TEXT_EXEC`, `__TEXT_BOOT_EXEC`, and
    /// `__KLD`).
    @_spi(Internals) public func isCode(_ address: UInt64) -> Bool {
        let ranges = ensureBuiltIndex().executableRanges
        guard !ranges.isEmpty else { return false }
        var low = 0
        var high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].lowerBound <= address {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low > 0 else { return false }
        return ranges[low - 1].contains(address)
    }

    private func ensureBuiltIndex() -> BuiltIndex {
        if let existing = state.withLock({ $0.builtIndex }) {
            return existing
        }
        var segmentRanges: [SegmentRangeEntry] = []
        var rawExecutableRanges: [Range<UInt64>] = []
        segmentRanges.reserveCapacity(bundleIdentifiers.count * 4)
        rawExecutableRanges.reserveCapacity(bundleIdentifiers.count * 2)

        for identifier in bundleIdentifiers {
            guard let child = image(forBundleIdentifier: identifier) else { continue }
            if child.is64Bit {
                for segment in child.segments64 {
                    guard segment.segmentName != "__LINKEDIT",
                          segment.segmentName != "__PAGEZERO",
                          segment.unsignedVirtualMemorySize > 0,
                          case (let end, false) = segment.unsignedVirtualMemoryAddress.addingReportingOverflow(segment.unsignedVirtualMemorySize) else {
                        continue
                    }
                    segmentRanges.append(SegmentRangeEntry(
                        range: segment.unsignedVirtualMemoryAddress ..< end,
                        bundleIdentifier: identifier
                    ))
                }
            } else {
                for segment in child.segments32 {
                    guard segment.segmentName != "__LINKEDIT",
                          segment.segmentName != "__PAGEZERO",
                          segment.unsignedVirtualMemorySize > 0,
                          case (let end, false) = segment.unsignedVirtualMemoryAddress.addingReportingOverflow(segment.unsignedVirtualMemorySize) else {
                        continue
                    }
                    segmentRanges.append(SegmentRangeEntry(
                        range: segment.unsignedVirtualMemoryAddress ..< end,
                        bundleIdentifier: identifier
                    ))
                }
            }
            rawExecutableRanges.append(contentsOf: ImageAddressSpace(of: child).executableRanges)
        }

        segmentRanges.sort { ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound) }
        var prefixMaximumUpperBounds: [UInt64] = []
        prefixMaximumUpperBounds.reserveCapacity(segmentRanges.count)
        var runningMaximum: UInt64 = 0
        for entry in segmentRanges {
            if entry.range.upperBound > runningMaximum {
                runningMaximum = entry.range.upperBound
            }
            prefixMaximumUpperBounds.append(runningMaximum)
        }

        let mergedExecutableRanges = Self.mergeRanges(rawExecutableRanges)
        let built = BuiltIndex(
            segmentRanges: segmentRanges,
            prefixMaximumUpperBounds: prefixMaximumUpperBounds,
            executableRanges: mergedExecutableRanges
        )
        return state.withLock { state in
            if let existing = state.builtIndex {
                return existing
            }
            state.builtIndex = built
            return built
        }
    }

    private static func mergeRanges(_ ranges: [Range<UInt64>]) -> [Range<UInt64>] {
        guard !ranges.isEmpty else { return [] }
        let sorted = ranges.sorted { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }
        var merged: [Range<UInt64>] = [sorted[0]]
        for range in sorted.dropFirst() {
            let lastIndex = merged.count - 1
            if range.lowerBound <= merged[lastIndex].upperBound {
                merged[lastIndex] = merged[lastIndex].lowerBound ..< max(merged[lastIndex].upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
