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

    /// Every function start whose data area `__unwind_info` names is a
    /// function `llvm-objdump --unwind-info` lists among its LSDA
    /// descriptors, at the same data area — and every descriptor is found.
    @Test func everyDataAreaTheLanguageSpecificDataAreaIndexListsIsFound() throws {
        let (_, images, starts) = try Self.finder()
        let headerAddress = images.images[0].headerAddress
        let expected = try Self.languageSpecificDataAreaDescriptors()
        try #require(expected.count > 10000, "llvm-objdump listed \(expected.count) LSDA descriptors")

        let reader = UnwindTableReader(images: images)
        var found: [UInt32: UInt32] = [:]
        for start in starts {
            guard let location = try reader.languageSpecificDataAreaLocation(ofFunctionAt: start, inImageAt: 0), location.source == .compactUnwind else { continue }
            found[UInt32(start - headerAddress)] = UInt32(location.address - headerAddress)
        }

        let missing = expected.filter { found[$0.key] != $0.value }
        let extra = found.filter { expected[$0.key] == nil }
        #expect(missing.isEmpty, "\(missing.count) of \(expected.count) descriptors not found, such as \(Self.describe(missing.prefix(5)))")
        #expect(extra.isEmpty, "\(extra.count) data areas llvm-objdump does not list, such as \(Self.describe(extra.prefix(5)))")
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
