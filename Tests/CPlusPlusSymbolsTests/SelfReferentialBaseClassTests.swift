#if canImport(Darwin)
import Foundation
import Testing
import MachOKit
import MachOFixtureSupport
import CPlusPlusSymbols

/// A class's base classes are read from its type information as the binary
/// gives them, and in a malformed binary a base may be the class itself.
@Suite
struct SelfReferentialBaseClassTests {
    /// `Derived` has four bases, and in a rewritten copy of the library every
    /// base entry of its type information points back at `Derived`. Walking
    /// the bases of the bases stopped only at a depth of 16 — about 4^16
    /// subobjects. A class met again on its own base chain is now not walked
    /// again. In a child process, with a watchdog, so that a hang fails the
    /// test instead of stalling the run.
    @Test func aClassThatIsItsOwnBaseIsWalkedOnce() async {
        await #expect(processExitsWith: .success) {
            exit(SelfReferentialBaseClassTests.virtualTablesOfAClassThatIsItsOwnBaseAreRead() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    // MARK: - Exit test bodies

    static func virtualTablesOfAClassThatIsItsOwnBaseAreRead() -> Bool {
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(10)) {
            exit(3)
        }
        do {
            let library = try FixtureCompiler.shared.dynamicLibrary(
                named: "SelfReferentialBaseClass",
                language: .cPlusPlus,
                source: """
                struct Base1 { virtual ~Base1(); };
                struct Base2 { virtual ~Base2(); };
                struct Base3 { virtual ~Base3(); };
                struct Base4 { virtual ~Base4(); };
                struct Derived : Base1, Base2, Base3, Base4 { ~Derived() override; };
                Base1::~Base1() {}
                Base2::~Base2() {}
                Base3::~Base3() {}
                Base4::~Base4() {}
                Derived::~Derived() {}
                """,
                arguments: ["-arch", "arm64", "-O1"]
            )
            let copy = try CompiledFixtureCopies.patchedCopy(of: library) { bytes, file in
                let typeInfoAddress = try #require(file.symbols.first { $0.name == "__ZTI7Derived" }.map { UInt64($0.offset) })
                let segment = try #require(file.segments64.first {
                    typeInfoAddress >= UInt64($0.layout.vmaddr) && typeInfoAddress - UInt64($0.layout.vmaddr) < UInt64($0.layout.vmsize)
                })
                let typeInfoFileOffset = Int(UInt64(segment.layout.fileoff) + typeInfoAddress - UInt64(segment.layout.vmaddr))
                // __vmi_class_type_info: vtable, name, flags, base count, then
                // a type pointer and an offset word for each base.
                let baseCount = bytes[typeInfoFileOffset + 20 ..< typeInfoFileOffset + 24].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
                guard baseCount == 4 else { throw CompiledFixtureCopies.Failure(description: "Derived has \(baseCount) bases") }
                for baseIndex in 0 ..< Int(baseCount) {
                    let slotOffset = typeInfoFileOffset + 24 + baseIndex * 16
                    let slot = bytes[slotOffset ..< slotOffset + 8].withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
                    // A chained rebase: the target is the low 36 bits, an
                    // offset from the image's start, which is `__TEXT` at 0.
                    let targetMask: UInt64 = 0xF_FFFF_FFFF
                    CompiledFixtureCopies.write((slot & ~targetMask) | typeInfoAddress, at: slotOffset, in: &bytes)
                }
            }
            let file = try MachOFile(url: copy)
            let store = CPlusPlusClassIndexStore.shared
            guard let derived = store.class(named: "Derived", in: file) else { return false }
            return !store.virtualTables(of: derived, in: file).isEmpty
        } catch {
            return false
        }
    }
}
#endif
