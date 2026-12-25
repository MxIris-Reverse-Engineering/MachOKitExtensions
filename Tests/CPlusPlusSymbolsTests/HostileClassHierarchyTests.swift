#if os(macOS)
import Foundation
import Testing
import MachOKit
import MachOKitExtensions
import MachOFixtureSupport
import MachODependencies
import CPlusPlusSymbols

/// Class hierarchies no compiler writes: walked for a class's vtables, each
/// would go on for hours or trap. In child processes, with a watchdog.
@Suite
struct HostileClassHierarchyTests {
    /// Sixteen classes of four bases each, every base entry of one pointing
    /// at the next: no class meets itself, but there are 4^15 ways down.
    @Test func basesRepeatedAtEveryLayerAreWalkedWithinALimit() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                do {
                    let layerCount = 16
                    var source = ""
                    for layerIndex in 0 ..< layerCount {
                        let bases = (0 ..< 4).map { "Base\(layerIndex)_\($0)" }
                        source += bases.map { "struct \($0) { virtual void function\($0)(); }; void \($0)::function\($0)() {}\n" }.joined()
                        source += "struct Layer\(layerIndex) : \(bases.joined(separator: ", ")) { void own(); virtual void last\(layerIndex)(); }; void Layer\(layerIndex)::last\(layerIndex)() {}\n"
                    }
                    let library = try FixtureCompiler.shared.dynamicLibrary(named: "RepeatedBases", language: .cPlusPlus, source: source, arguments: ["-arch", "arm64", "-O1"])
                    let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, file in
                        for layerIndex in 0 ..< layerCount - 1 {
                            let next = try HostileClassHierarchyTests.typeInfoAddress(ofClass: "Layer\(layerIndex + 1)", in: file)
                            for entry in try HostileClassHierarchyTests.baseEntries(ofClass: "Layer\(layerIndex)", in: file, bytes: bytes) {
                                // A chained rebase: the target is the low 36
                                // bits, an offset from `__TEXT` at 0.
                                let targetMask: UInt64 = 0xF_FFFF_FFFF
                                CompiledFixtureCopies.write((entry.typeInfoSlot & ~targetMask) | next, at: entry.fileOffset, in: &bytes)
                            }
                        }
                    }
                    return try HostileClassHierarchyTests.readsVirtualTables(ofClass: "Layer0", in: MachOFile(url: copy))
                } catch {
                    return false
                }
            }
        }
    }

    /// A virtual base that lies at `Int.max`, by the vtable, and has a base of
    /// its own further on.
    @Test func aVirtualBaseAtTheLargestOffsetIsWalked() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                do {
                    let library = try FixtureCompiler.shared.dynamicLibrary(
                        named: "DisplacedVirtualBase",
                        language: .cPlusPlus,
                        source: """
                        struct First { virtual void first(); long padding; };
                        struct Second { virtual void second(); };
                        struct Shared : First, Second { virtual void shared(); };
                        struct Complete : virtual Shared { virtual void complete(); };
                        void First::first() {}
                        void Second::second() {}
                        void Shared::shared() {}
                        void Complete::complete() {}
                        """,
                        arguments: ["-arch", "arm64", "-O1"]
                    )
                    let store = CPlusPlusClassIndexStore.shared
                    let original = try MachOFile(url: library)
                    let complete = try #require(store.class(named: "Complete", in: original))
                    let base = try #require(complete.bases.first)
                    let primaryTable = try #require(store.virtualTables(of: complete, in: original).first)
                    guard base.isVirtual, primaryTable.isPrimary else { return false }
                    let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, _ in
                        CompiledFixtureCopies.write(UInt64(Int64.max), at: primaryTable.addressPointOffset + base.offset, in: &bytes)
                    }
                    return try HostileClassHierarchyTests.readsVirtualTables(ofClass: "Complete", in: MachOFile(url: copy))
                } catch {
                    return false
                }
            }
        }
    }

    /// The base's library re-exports the base's type information from a
    /// library numbered 2^63.
    @Test func aReexportFromALibraryNoIntCountsIsNotFollowed() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                do {
                    let pair = try LinkedPair.build()
                    let copy = try CompiledFixtureCopies.patchedCopy(of: pair.base) { bytes, _ in
                        let reexportFlag: [UInt8] = [0x08]
                        let trie = CompiledFixtureCopies.exportTrie(
                            exporting: LinkedPair.typeInfoName,
                            terminal: reexportFlag + CompiledFixtureCopies.unsignedLEB128(1 << 63) + [0]
                        )
                        try CompiledFixtureCopies.replaceExportTrie(with: trie, in: &bytes)
                    }
                    return try HostileClassHierarchyTests.readsVirtualTables(ofClass: "HostileDerived", in: MachOFile(url: pair.derived), dependencySearchPaths: [.machOFile(path: copy.path)])
                } catch {
                    return false
                }
            }
        }
    }

    /// The base's library re-exports itself a hundred times and does not have
    /// the base: every one of them was searched again, four levels down.
    @Test func aLibraryThatReexportsItselfIsSearchedOnce() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                do {
                    let pair = try LinkedPair.build()
                    let copy = try CompiledFixtureCopies.patchedCopy(of: pair.base) { bytes, _ in
                        try CompiledFixtureCopies.replaceExportTrie(with: [0, 0], in: &bytes)
                        // Out of the symbol table too, under another name.
                        let name = Data(LinkedPair.typeInfoName.utf8 + [0])
                        while let range = bytes.range(of: name) {
                            bytes[range.lowerBound + 2] = UInt8(ascii: "Q")
                        }
                        CompiledFixtureCopies.appendLoadCommands(Array(repeating: HostileClassHierarchyTests.reexportCommand(of: LinkedPair.baseInstallName), count: 100), in: &bytes)
                    }
                    return try HostileClassHierarchyTests.readsVirtualTables(ofClass: "HostileDerived", in: MachOFile(url: pair.derived), dependencySearchPaths: [.machOFile(path: copy.path)])
                } catch {
                    return false
                }
            }
        }
    }

    // MARK: - Helpers

    /// `HostileDerived`, whose base is in another library.
    private struct LinkedPair {
        static let typeInfoName = "__ZTI11HostileBase"
        static let baseInstallName = "@rpath/libHostileBase.dylib"

        let base: URL
        let derived: URL

        static func build() throws -> LinkedPair {
            let declaration = "struct __attribute__((visibility(\"default\"))) HostileBase { virtual void first(); virtual void second(); };\n"
            let base = try FixtureCompiler.shared.dynamicLibrary(
                named: "HostileBase",
                language: .cPlusPlus,
                source: declaration + "void HostileBase::first() {}\nvoid HostileBase::second() {}\n",
                arguments: ["-arch", "arm64", "-O1", "-Wl,-headerpad,0x4000"]
            )
            let derived = try FixtureCompiler.shared.dynamicLibrary(
                named: "HostileDerived",
                language: .cPlusPlus,
                source: declaration + "struct HostileDerived : HostileBase { void first() override; };\nvoid HostileDerived::first() {}\n",
                arguments: ["-arch", "arm64", "-O1", base.path]
            )
            return LinkedPair(base: base, derived: derived)
        }
    }

    /// `LC_REEXPORT_DYLIB` of the library installed as `installName`.
    private static func reexportCommand(of installName: String) -> [UInt8] {
        let nameOffset = 24
        let size = (nameOffset + installName.utf8.count + 1 + 7) & ~7
        var command: [UInt8] = []
        for field in [0x8000_001F, UInt32(size), UInt32(nameOffset), 2, 0x1_0000, 0x1_0000] {
            withUnsafeBytes(of: field.littleEndian) { command.append(contentsOf: $0) }
        }
        command += Array(installName.utf8)
        return command + [UInt8](repeating: 0, count: size - command.count)
    }

    private static func readsVirtualTables(ofClass name: String, in file: MachOFile, dependencySearchPaths: [DependencySearchPath] = []) throws -> Bool {
        let store = CPlusPlusClassIndexStore.shared
        let polymorphicClass = try #require(store.class(named: name, in: file))
        return !store.virtualTables(of: polymorphicClass, in: file, dependencySearchPaths: dependencySearchPaths).isEmpty
    }

    private static func typeInfoAddress(ofClass name: String, in file: MachOFile) throws -> UInt64 {
        try #require(file.symbols.first { $0.name == "__ZTI\(name.utf8.count)\(name)" }.map { UInt64($0.offset) })
    }

    /// Where the type information of `name`, a class of several bases, keeps
    /// the pointer to each base's, and what is stored there.
    private static func baseEntries(ofClass name: String, in file: MachOFile, bytes: Data) throws -> [(fileOffset: Int, typeInfoSlot: UInt64)] {
        // __vmi_class_type_info: vtable, name, flags, base count, then a type
        // pointer and an offset word for each base.
        let start = file.resolveOffset(at: try HostileClassHierarchyTests.typeInfoAddress(ofClass: name, in: file))
        let baseCount = bytes[start + 20 ..< start + 24].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        return (0 ..< Int(baseCount)).map { baseIndex in
            let fileOffset = start + 24 + baseIndex * 16
            return (fileOffset, bytes[fileOffset ..< fileOffset + 8].withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) })
        }
    }
}
#endif
