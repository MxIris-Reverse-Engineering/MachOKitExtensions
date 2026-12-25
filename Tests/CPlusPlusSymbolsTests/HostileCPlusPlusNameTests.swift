#if canImport(Darwin)
import Foundation
import Testing
import MachOFixtureSupport
@testable import CPlusPlusSymbols

/// Names no compiler writes but any symbol table can carry, each short and
/// spelled within the mangling's grammar, that cost far more to take apart
/// than their length says. A symbol index parses every name of a binary, so
/// one of them must not take the process down: it is turned away as
/// unparsable. In child processes, with a watchdog — before the fixes they
/// crashed or never finished. Swift Testing runs a test on a 512 KB stack,
/// like the threads that build an index in RuntimeViewer.
@Suite
struct HostileCPlusPlusNameTests {
    /// The parser recurses once per pointer, before there is a tree to
    /// measure.
    @Test func aTypeNestedDeeperThanTheParserCanFollowIsTurnedAway() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit { CPlusPlusSymbolName(mangledName: "__Z1f" + String(repeating: "P", count: 100_000) + "i") == nil }
        }
    }

    /// Every production that can contain itself, nested as deep: some take
    /// several times the stack a pointer does, and the last ones recurse
    /// through calls the parser makes on itself, past the hooks it is limited
    /// through.
    @Test func everyProductionNestedDeeperThanTheParserCanFollowIsTurnedAway() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit(within: 60) {
                let nestings: [(prefix: String, repeated: String)] = [
                    ("__Z", "Z"), ("__Z1f", "4WrapI"), ("__Z1f", "N1AI"), ("__Z1f", "1AIJ"), ("__Z1fI", "J"), ("__Z1f", "K"),
                    ("__Z1f", "FP"), ("__Z1f", "FvP"), ("__Z1f", "M"), ("__Z1f", "M1A"), ("__Z1f", "A1_"), ("__Z1f", "Dv4_"),
                    ("__Z1f", "Dp"), ("__Z1f", "C"), ("__Z1f", "U1x"), ("__Z1f", "U1xIiE"), ("__Z1f", "DTcl"), ("__Z1f", "DTnt"),
                    ("__Z1fI", "Xnt"), ("__Z1fIX", "nt"), ("__Z1fIX", "pl"), ("__Z1fIX", "cvi"), ("__Z1fIX", "tli"), ("__Z1fIXtli", "di1a"),
                    ("__Z1fIX", "il"), ("__Z1fIX", "sz"), ("__Z1fIX", "st"), ("__Z1fIX", "qu"), ("__Z1fIX", "flpl"),
                    ("__Z1fI", "L_Z1gI"), ("__Z1fI", "XL_Z1gI"), ("__ZTV", "N1AI"), ("__ZT", "h0_T"), ("__ZGR", "N1AI"),
                    ("__Zcv", "P"), ("__ZN1fUlTy", "P"),
                    ("__Z1fI", "Tp"), ("__Z1fI", "TtTy"), ("__Z1f", "u1xI"), ("__ZW1M1f", "S_UlTn"),
                ]
                return nestings.allSatisfy { nesting in
                    CPlusPlusSymbolName(mangledName: nesting.prefix + String(repeating: nesting.repeated, count: 100_000)) == nil
                }
            }
        }
    }

    /// Each function pointer type takes the previous one twice, by
    /// substitution: thirty layers, some three hundred bytes, spell out about
    /// 2^30 types.
    @Test func typesThatDoubleAtEveryLayerAreTurnedAway() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit { CPlusPlusSymbolName(mangledName: "__Z1f" + HostileCPlusPlusNameTests.doublingTypes(layerCount: 30)) == nil }
        }
    }

    /// The same types as template arguments of a scope, whose name the index
    /// prints while it is built.
    @Test func aScopeWhoseNameDoublesAtEveryLayerIsTurnedAway() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit { CPlusPlusSymbolName(mangledName: "__ZN1AI" + HostileCPlusPlusNameTests.doublingTypes(layerCount: 30, firstSubstitution: 1) + "E1gEv") == nil }
        }
    }

    /// A long ABI tag on a type that doubles at every layer: the tag is
    /// spelled out with every use, so 919 bytes make 3.4 million.
    @Test func aLongTagOnATypeThatDoublesAtEveryLayerIsTurnedAway() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                var mangledName = "__Z1f1aB800" + String(repeating: "x", count: 800)
                for layerIndex in 0 ..< 11 {
                    let previousType = HostileCPlusPlusNameTests.substitution(layerIndex * 2)
                    mangledName += "PFv\(previousType)\(previousType)E"
                }
                return CPlusPlusSymbolName(mangledName: mangledName) == nil
            }
        }
    }

    /// Forty template arguments of three hundred pointers, each ending in a
    /// reference to the next: the parser takes each, and none is too tall on
    /// its own, but printing the first goes twelve thousand levels down.
    @Test func aChainOfForwardTemplateReferencesIsTurnedAway() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                let argumentCount = 40
                var mangledName = "__ZcvPFvT_"
                for parameterIndex in 0 ..< argumentCount - 1 {
                    mangledName += "T\(parameterIndex)_"
                }
                mangledName += "EI"
                for argumentIndex in 0 ..< argumentCount - 1 {
                    mangledName += String(repeating: "P", count: 300) + HostileCPlusPlusNameTests.substitution(argumentIndex + 1)
                }
                mangledName += "iEv"
                return CPlusPlusSymbolName(mangledName: mangledName) == nil
            }
        }
    }

    /// Pack expansions inside pack expansions: each prints its pattern once
    /// per element, so eighteen layers over three elements print 3^18
    /// patterns, though no node of the tree is shared.
    @Test func packExpansionsNestedInEachOtherAreTurnedAway() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                let layerCount = 18
                let mangledName = "__Z1fIJiiiEEv"
                    + String(repeating: "DpPFvT_", count: layerCount)
                    + "DpT_"
                    + String(repeating: "E", count: layerCount)
                return CPlusPlusSymbolName(mangledName: mangledName) == nil
            }
        }
    }

    /// The same with fold expressions, which make their pack expansion only
    /// while they are printed: the tree holds none.
    @Test func foldExpressionsNestedInEachOtherAreTurnedAway() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                let mangledName = "__ZN1AIJiiiEXfrpl" + String(repeating: "plT_frpl", count: 12) + "plT_T_EE1gEv"
                return CPlusPlusSymbolName(mangledName: mangledName) == nil
            }
        }
    }

    /// A name just within the limits is taken apart on the stack a test runs
    /// on, which is what the limits promise.
    @Test func aNameAsTallAsTheLimitIsTakenApart() async {
        await #expect(processExitsWith: .success) {
            ExitTestWatchdog.exit {
                let scopeCount = 500
                let name = CPlusPlusSymbolName(mangledName: "__ZN" + String(repeating: "1a", count: scopeCount) + "E")
                return name?.scopePath.count == scopeCount - 1 && name?.demangledName.utf8.count == scopeCount * 3 - 2
            }
        }
    }

    /// The limits leave names people write alone: a template nested a
    /// hundred deep, and a type of some length spelled fifty times over.
    @Test func largeButOrdinaryNamesStillParse() throws {
        let nestedTemplates = "__Z1f" + String(repeating: "4WrapI", count: 100) + "i" + String(repeating: "E", count: 100)
        let nested = try #require(CPlusPlusSymbolName(mangledName: nestedTemplates))
        #expect(nested.parameters?.hasPrefix("(Wrap<Wrap<Wrap<") == true)

        // `S6_` is the whole vector type, which names four types.
        let repeated = try #require(CPlusPlusSymbolName(mangledName: "__Z1fN2ns6VectorINS_6StringINS_5TraitEEENS_9AllocatorIS3_EEEE" + String(repeating: "S6_", count: 50)))
        #expect(repeated.parameters?.hasSuffix("ns::Vector<ns::String<ns::Trait>, ns::Allocator<ns::String<ns::Trait>>>)") == true)
        #expect(repeated.parameterTypeReferences.count == 51 * 6)
    }

    // MARK: - Names

    /// `PFvvE`, then layers of `PFv…E` taking the layer before twice.
    /// `firstSubstitution` is the sequence number the first layer's function
    /// type gets.
    static func doublingTypes(layerCount: Int, firstSubstitution: Int = 0) -> String {
        var types = "PFvvE"
        for layerIndex in 0 ..< layerCount {
            // A function type and its pointer each take a number; the
            // pointer is the second of its layer.
            let previousPointer = substitution(firstSubstitution + layerIndex * 2 + 1)
            types += "PFv\(previousPointer)\(previousPointer)E"
        }
        return types
    }

    /// The `sequenceNumber`-th substitution: `S_`, `S0_`, …, `SZ_`, `S10_`.
    static func substitution(_ sequenceNumber: Int) -> String {
        sequenceNumber == 0 ? "S_" : "S" + String(sequenceNumber - 1, radix: 36, uppercase: true) + "_"
    }
}
#endif
