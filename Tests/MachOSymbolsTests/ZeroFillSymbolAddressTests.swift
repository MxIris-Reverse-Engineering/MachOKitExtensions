#if os(macOS)
import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
@_spi(Internals) import MachOAddressResolution
@_spi(Internals) import MachOSymbols
import MachOResolving

/// The address of a zero-filled variable, from the offset the symbol index
/// files it under.
///
/// Such a variable has no bytes in the file, so the index files it under its
/// address. In a library linked at zero that number is also a file offset,
/// usually one inside `__LINKEDIT`, which follows `__DATA` in the file right
/// where `__DATA`'s zero-filled part begins in memory. Read as the file
/// offset, it gave an address in `__LINKEDIT`: in the Lottie framework App
/// Cleaner 10 carries, `contentsGravity`'s ivar offset at 0x1d9ac0 was shown
/// as 0x1edac0. Released in 3.9.0; the kernel's addresses, which that change
/// was tested with, are too high to be file offsets.
@Suite
struct ZeroFillSymbolAddressTests {
    @Test func aZeroFilledVariableKeepsItsAddress() throws {
        let file = try MachOFile(url: Self.library())
        let addressSpace = ImageAddressSpace(of: file)
        let linkEdit = try #require(file.segments64.first { $0.segmentName == "__LINKEDIT" })
        let linkEditFileRange = linkEdit.fileOffset ..< linkEdit.fileOffset + linkEdit.fileSize

        let addressesByName = Dictionary(
            file.symbols.filter { $0.name.hasPrefix("_zeroFilledVariable") }.map { ($0.name, UInt64($0.offset)) },
            uniquingKeysWith: { first, _ in first }
        )
        #expect(addressesByName.count == Self.variableCount)
        #expect(addressesByName.values.contains { linkEditFileRange.contains(Int($0)) }, "no variable's address is a file offset in __LINKEDIT, so this shows nothing")

        for (name, address) in addressesByName {
            let offset = try #require(SymbolIndexStore.shared.offset(ofSymbolNamed: name, in: file))
            #expect(file.address(forOffset: offset) == address, "\(name)")
            #expect(addressSpace.address(forOffset: offset) == address, "\(name)")
        }
    }

    /// Offsets with bytes in the file still map through their segment.
    @Test func anInitializedVariableStillMapsThroughItsSegment() throws {
        let file = try MachOFile(url: Self.library())
        let symbol = try #require(file.symbols.first { $0.name == "_initializedVariable" })
        let offset = try #require(SymbolIndexStore.shared.offset(ofSymbolNamed: "_initializedVariable", in: file))
        #expect(file.address(forOffset: offset) == UInt64(symbol.offset))
        #expect(ImageAddressSpace(of: file).address(forOffset: offset) == UInt64(symbol.offset))
    }

    private static let variableCount = 512

    /// Zero-filled variables of 128 bytes each: 64 KB, more than the page
    /// `__DATA` has in the file, and names enough for a `__LINKEDIT` that
    /// reaches past where they start.
    private static func library() throws -> URL {
        let variables = (0 ..< variableCount).map { "char zeroFilledVariable\($0)[128];" }
        return try FixtureCompiler.shared.dynamicLibrary(
            named: "ZeroFillSymbolAddress",
            language: .c,
            source: (["int initializedVariable = 1;"] + variables).joined(separator: "\n"),
            arguments: ["-arch", "arm64", "-O1"]
        )
    }
}
#endif
