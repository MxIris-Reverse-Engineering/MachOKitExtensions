import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import MachOUnwindTables

/// The reader against LLVM's own readers of the same tables, over every
/// function of this Mac's Finder — an Objective-C app of tens of thousands of
/// functions, about seventeen thousand with a language-specific data area.
///
/// The arm64e slice is read: `llvm-objdump --arch=arm64e` and
/// `llvm-dwarfdump --arch=arm64e` read that one too.
@Suite(.enabled(if: FinderBinary.exists, "this Mac has no Finder to read"))
struct UnwindTableAgreementTests {
    static let finderPath = FinderBinary.path

    /// Finder's arm64e slice, the only image of a fresh image set, and the
    /// starts of its functions.
    static func finder() throws -> (machO: MachOFile, images: CodeImageSet, starts: [UInt64]) {
        guard case .fat(let fatFile) = try File.loadFromFile(url: URL(fileURLWithPath: finderPath)) else {
            throw FixtureLookupError(description: "Finder is no fat file")
        }
        let slices = try fatFile.machOFiles()
        guard let machO = slices.first(where: { slice in
            if case .arm64(.arm64e)? = slice.header.cpuSubType { true } else { false }
        }) else {
            throw FixtureLookupError(description: "Finder has no arm64e slice")
        }
        let images = CodeImageSet.files(
            [machO],
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        return (machO, images, images.transientFunctionTable(ofImageAt: 0).starts)
    }

    /// Every function start the reader finds a data area for is a function
    /// `llvm-objdump --unwind-info` lists among its LSDA descriptors, at the
    /// same data area — and every descriptor is found.
    @Test func everyDataAreaTheLanguageSpecificDataAreaIndexListsIsFound() throws {
        let (_, images, starts) = try Self.finder()
        let headerAddress = images.images[0].headerAddress
        let expected = try Self.languageSpecificDataAreaDescriptors()
        try #require(expected.count > 10000, "llvm-objdump listed \(expected.count) LSDA descriptors")

        let reader = UnwindTableReader(images: images)
        var found: [UInt32: UInt32] = [:]
        for start in starts {
            // A DWARF-mode function is listed too, and read from its entry.
            guard let location = try reader.languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0) else { continue }
            found[UInt32(start - headerAddress)] = UInt32(location.address - headerAddress)
        }

        let missing = expected.filter { found[$0.key] != $0.value }
        let extra = found.filter { expected[$0.key] == nil }
        #expect(missing.isEmpty, "\(missing.count) of \(expected.count) descriptors not found, such as \(Self.describe(missing.prefix(5)))")
        #expect(extra.isEmpty, "\(extra.count) data areas llvm-objdump does not list, such as \(Self.describe(extra.prefix(5)))")
    }

    /// Every frame description entry `llvm-dwarfdump --eh-frame` lists with
    /// an LSDA address is a function the reader finds that data area for,
    /// and none listed without one gets a data area from its entry.
    ///
    /// In Finder every entry with an LSDA belongs to a function compact
    /// unwind also describes, its LSDA in the index too; the 178 functions
    /// unwound through DWARF carry none. So this pins the agreement of the
    /// two tables and that every DWARF-mode entry reads without error; an
    /// entry's own LSDA pointer is read in `FrameDescriptionEntryTests`.
    @Test func everyDataAreaAFrameDescriptionEntryNamesIsFound() throws {
        let (_, images, _) = try Self.finder()
        let entries = try Self.frameDescriptionEntries()
        let withDataArea = entries.filter { $0.languageSpecificDataArea != nil }
        try #require(withDataArea.count > 100, "llvm-dwarfdump listed \(withDataArea.count) entries with an LSDA")

        let reader = UnwindTableReader(images: images)
        var mismatches: [String] = []
        for entry in entries {
            let location = try reader.languageSpecificDataAreaLocation(ofFunctionAt: entry.functionStart, inImageAt: 0)
            if let expected = entry.languageSpecificDataArea {
                if location?.address != expected {
                    mismatches.append("0x\(String(entry.functionStart, radix: 16)): expected 0x\(String(expected, radix: 16)), found \(location.map { "0x\(String($0.address, radix: 16)) from \($0.source)" } ?? "none")")
                }
            } else if location?.source == .frameDescriptionEntry {
                mismatches.append("0x\(String(entry.functionStart, radix: 16)): no LSDA listed, found one")
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) of \(entries.count) entries (\(withDataArea.count) with an LSDA):\n\(mismatches.prefix(10).joined(separator: "\n"))")
    }

    // MARK: - LLVM's listings

    /// The LSDA descriptors `llvm-objdump --unwind-info` prints: function
    /// offset to data area offset, both from the Mach header.
    static func languageSpecificDataAreaDescriptors() throws -> [UInt32: UInt32] {
        let listing = try DeveloperTool.output(of: ["llvm-objdump", "--arch=arm64e", "--unwind-info", finderPath])
        let descriptor = try Regex(#"function offset=0x([0-9a-f]+), LSDA offset=0x([0-9a-f]+)"#)
        var descriptors: [UInt32: UInt32] = [:]
        var isInDescriptors = false
        for line in listing.split(separator: "\n") {
            if line.contains("LSDA descriptors:") {
                isInDescriptors = true
                continue
            }
            if line.contains("Second level indices:") { break }
            guard isInDescriptors, let match = line.firstMatch(of: descriptor),
                  let functionOffset = UInt32(match.output[1].substring ?? "", radix: 16),
                  let dataAreaOffset = UInt32(match.output[2].substring ?? "", radix: 16)
            else { continue }
            descriptors[functionOffset] = dataAreaOffset
        }
        return descriptors
    }

    /// The frame description entries `llvm-dwarfdump --eh-frame` prints:
    /// each one's first address and the LSDA address it lists, if any.
    static func frameDescriptionEntries() throws -> [(functionStart: UInt64, languageSpecificDataArea: UInt64?)] {
        let listing = try DeveloperTool.output(of: ["llvm-dwarfdump", "--arch=arm64e", "--eh-frame", finderPath])
        let entryHeader = try Regex(#" FDE cie=[0-9a-f]+ pc=([0-9a-f]+)\.\.\."#)
        let dataAreaLine = try Regex(#"^\s*LSDA Address: ([0-9a-f]+)"#)
        var entries: [(functionStart: UInt64, languageSpecificDataArea: UInt64?)] = []
        for line in listing.split(separator: "\n") {
            if let match = line.firstMatch(of: entryHeader), let functionStart = UInt64(match.output[1].substring ?? "", radix: 16) {
                entries.append((functionStart, nil))
            } else if let match = line.firstMatch(of: dataAreaLine), !entries.isEmpty, entries[entries.count - 1].languageSpecificDataArea == nil {
                entries[entries.count - 1].languageSpecificDataArea = UInt64(match.output[1].substring ?? "", radix: 16)
            }
        }
        return entries
    }

    static func describe(_ pairs: some Sequence<(key: UInt32, value: UInt32)>) -> String {
        pairs.map { "function 0x\(String($0.key, radix: 16)) -> 0x\(String($0.value, radix: 16))" }.joined(separator: ", ")
    }
}

/// This Mac's Finder, named outside the suite whose trait asks whether it
/// exists: a trait cannot read a member of the type it is attached to.
enum FinderBinary {
    static let path = "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"

    static var exists: Bool {
        FileManager.default.fileExists(atPath: path)
    }
}
