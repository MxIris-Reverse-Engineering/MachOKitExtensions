import Foundation
import Testing
import MachOKit
import MachOKitExtensions
@_spi(Internals) import MachOAddressResolution
import MachOFixtureSupport

/// The slots a file without chained fixups binds lazily.
///
/// A file linked for macOS 11 or earlier describes its fixups with the
/// `LC_DYLD_INFO(_ONLY)` opcode streams, and the stubs its code calls
/// another image's functions through load their target from a
/// `__la_symbol_ptr` slot that only the lazy-bind stream names — the bind
/// stream does not mention it, and the rebase stream points it at the
/// image's own stub helper. Read without that stream, such a stub reached
/// no name: the accessor-thunk reader could not tell `swift_getWitnessTable`
/// in UTM, nor the cross references or the disassembly annotations any
/// imported function of such an app.
@Suite("Slots bound through the lazy-bind stream")
struct LazyBindSlotTests {
    @Test("The fixture binds its imports lazily, through LC_DYLD_INFO")
    func fixtureBindsItsImportsLazily() throws {
        let machO = try LazyBindLibrary.machOFile()
        #expect(machO.dyldChainedFixups == nil)
        let lazilyBoundNames = Set(machO.lazyBindingSymbols.map(\.symbolName))
        #expect(lazilyBoundNames.isSuperset(of: LazyBindLibrary.importedFunctionNames + [LazyBindLibrary.selfBoundFunctionName]))
    }

    @Test("A lazily bound slot is named by the slot resolver", arguments: LazyBindLibrary.importedFunctionNames)
    func lazilyBoundSlotIsNamed(symbolName: String) throws {
        let machO = try LazyBindLibrary.machOFile()
        let resolver = SlotResolver(machO: machO)
        let slotAddress = try LazyBindLibrary.lazySlotAddress(of: symbolName, in: machO)
        #expect(resolver.content(ofSlotAt: slotAddress) == .boundSymbol(symbolName))
        #expect(resolver.boundSymbolName(ofSlotAt: slotAddress) == symbolName)
        let slotOffset = try #require(resolver.addressSpace.offset(forAddress: slotAddress))
        #expect(machO.isBind(fileOffset: slotOffset))
        // Bound into libSystem, not into the image itself.
        #expect(machO.resolveSelfBind(fileOffset: slotOffset) == nil)
    }

    /// A dylib linked `-interposable` calls its own exported function through
    /// a stub too, bound lazily to `BIND_SPECIAL_DYLIB_SELF`: the library
    /// ordinal a lazy-bind record sets must reach the index as well as the
    /// name.
    @Test("A lazy bind to the image itself resolves to its own export")
    func lazySelfBindResolvesToTheExport() throws {
        let machO = try LazyBindLibrary.machOFile()
        let resolver = SlotResolver(machO: machO)
        let symbolName = LazyBindLibrary.selfBoundFunctionName
        let slotAddress = try LazyBindLibrary.lazySlotAddress(of: symbolName, in: machO)
        #expect(resolver.content(ofSlotAt: slotAddress) == .boundSymbol(symbolName))
        let slotOffset = try #require(resolver.addressSpace.offset(forAddress: slotAddress))
        let symbol = try #require(machO.symbols.first { $0.name == symbolName }, "no \(symbolName) in the symbol table")
        #expect(machO.resolveSelfBind(fileOffset: slotOffset) == UInt64(symbol.offset))
    }

    @Test("Every stub of the fixture names the function it calls")
    func everyStubIsNamed() throws {
        let machO = try LazyBindLibrary.machOFile()
        let stubs = try LazyBindStubs(of: machO)
        #expect(Set(stubs.namesByStubAddress.values) == Set(LazyBindLibrary.importedFunctionNames + [LazyBindLibrary.selfBoundFunctionName]))
        #expect(stubs.unnamedStubAddresses.isEmpty, "unnamed stubs at \(stubs.unnamedStubAddresses.map { String($0, radix: 16) })")
    }
}

/// The same reading over apps installed on this Mac that were linked for an
/// older macOS: every lazily bound slot MachOKit decodes is named, and every
/// stub reaches a name.
@Suite("Lazily bound slots of installed apps")
struct InstalledAppLazyBindTests {
    static let linearMousePath = "/Applications/LinearMouse.app/Contents/MacOS/LinearMouse"
    static let utmPath = "/Applications/UTM.app/Contents/MacOS/UTM"

    /// The host slice of the file at `path`, when the file exists and that
    /// slice binds lazily — an update relinked with chained fixups is no
    /// longer the case this reads.
    static func lazilyBindingSlice(at path: String) -> MachOFile? {
        guard FileManager.default.fileExists(atPath: path),
              let machO = try? HostSlice.machOFile(at: URL(fileURLWithPath: path)),
              machO.dyldChainedFixups == nil,
              !machO.lazyBindingSymbols.isEmpty
        else { return nil }
        return machO
    }

    @Test(.enabled(if: lazilyBindingSlice(at: linearMousePath) != nil, "needs LinearMouse linked with lazy binds"))
    func everyLazySlotOfLinearMouseIsNamed() throws {
        try expectEveryLazySlotIsNamed(in: #require(Self.lazilyBindingSlice(at: Self.linearMousePath)))
    }

    @Test(.enabled(if: lazilyBindingSlice(at: utmPath) != nil, "needs UTM linked with lazy binds"))
    func everyLazySlotOfUTMIsNamed() throws {
        try expectEveryLazySlotIsNamed(in: #require(Self.lazilyBindingSlice(at: Self.utmPath)))
    }

    private func expectEveryLazySlotIsNamed(in machO: MachOFile) throws {
        let resolver = SlotResolver(machO: machO)
        var misreadSlots: [String] = []
        var comparedSlotCount = 0
        for binding in machO.lazyBindingSymbols where binding.type == .pointer {
            let slotAddress = try LazyBindLibrary.slotAddress(of: binding, in: machO)
            comparedSlotCount += 1
            let content = resolver.content(ofSlotAt: slotAddress)
            if content != .boundSymbol(binding.symbolName) {
                misreadSlots.append("\(String(slotAddress, radix: 16)): \(binding.symbolName) read as \(String(describing: content))")
            }
        }
        #expect(comparedSlotCount > 0)
        #expect(misreadSlots.isEmpty, "\(misreadSlots.count) of \(comparedSlotCount) lazy slots misread, first: \(misreadSlots.prefix(3))")

        let stubs = try LazyBindStubs(of: machO)
        #expect(!stubs.namesByStubAddress.isEmpty)
        #expect(stubs.unnamedStubAddresses.isEmpty, "\(stubs.unnamedStubAddresses.count) of \(stubs.stubCount) stubs unnamed, first: \(stubs.unnamedStubAddresses.prefix(3).map { String($0, radix: 16) })")
    }
}

/// Each stub in a file's `__TEXT,__stubs`, followed one hop to the slot it
/// loads, and what the slot resolver names there.
struct LazyBindStubs {
    var namesByStubAddress: [UInt64: String] = [:]
    var unnamedStubAddresses: [UInt64] = []
    var stubCount = 0

    init(of machO: MachOFile) throws {
        let stubsSection = try #require(machO.sections64.first { $0.segmentName == "__TEXT" && $0.sectionName == "__stubs" }, "no __TEXT,__stubs")
        let stubSize = try #require(stubsSection.stubSize.flatMap { $0 > 0 ? $0 : nil }, "__stubs has no stub size")
        let addressSpace = ImageAddressSpace(of: machO)
        let stubResolver = StubChainResolver(machO: machO, addressSpace: addressSpace)
        let slotResolver = SlotResolver(machO: machO, addressSpace: addressSpace)
        for stubAddress in stride(from: UInt64(stubsSection.address), to: UInt64(stubsSection.address + stubsSection.size), by: stubSize) {
            stubCount += 1
            guard case .slotLoad(_, let slotAddress)? = stubResolver.hop(at: stubAddress),
                  let name = slotResolver.boundSymbolName(ofSlotAt: slotAddress)
            else {
                unnamedStubAddresses.append(stubAddress)
                continue
            }
            namesByStubAddress[stubAddress] = name
        }
    }
}

enum LazyBindLibrary {
    /// The functions the fixture calls in libSystem.
    static let importedFunctionNames = ["_malloc", "_free", "_puts"]
    /// The fixture's own export it calls through a stub, being `-interposable`.
    static let selfBoundFunctionName = "_lazySelfTarget"

    static let source = """
    #include <stdio.h>
    #include <stdlib.h>

    __attribute__((visibility("default"), noinline)) int lazySelfTarget(int value) { return value * 3; }

    __attribute__((visibility("default"))) int callsLazilyBoundFunctions(const char *text) {
        void *buffer = malloc(16);
        free(buffer);
        return puts(text) + lazySelfTarget(2);
    }
    """

    /// A fresh `MachOFile` per call, so no test sees another's caches. A
    /// macOS 11 deployment target predates chained fixups: the linker writes
    /// `LC_DYLD_INFO_ONLY` and binds every imported function lazily.
    static func machOFile() throws -> MachOFile {
        let libraryURL = try FixtureCompiler.shared.dynamicLibrary(
            named: "LazyBind",
            language: .c,
            source: source,
            arguments: ["-O0", "-Wl,-interposable", "-Wl,-no_fixup_chains", "-mmacosx-version-min=11.0"]
        )
        return try HostSlice.machOFile(at: libraryURL)
    }

    /// The unslid address of the slot MachOKit's own reading of the
    /// lazy-bind stream binds to `symbolName`.
    static func lazySlotAddress(of symbolName: String, in machO: MachOFile) throws -> UInt64 {
        let binding = try #require(machO.lazyBindingSymbols.first { $0.symbolName == symbolName }, "no lazy bind of \(symbolName)")
        return try slotAddress(of: binding, in: machO)
    }

    static func slotAddress(of binding: BindingSymbol, in machO: MachOFile) throws -> UInt64 {
        let segments = machO.segments
        let segmentIndex = Int(binding.segmentIndex)
        try #require(segments.indices.contains(segmentIndex), "segment \(segmentIndex) of \(binding.symbolName) is out of range")
        return UInt64(segments[segmentIndex].virtualMemoryAddress) &+ UInt64(binding.segmentOffset)
    }
}
