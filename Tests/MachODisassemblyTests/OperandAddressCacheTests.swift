import Foundation
import Testing
import MachOKit
import MachOKitExtensions
@_spi(Internals) import MachOCodeReferences
@_spi(Internals) import MachODisassembly

/// Calls in this Mac's dyld shared cache, read from its files: every call
/// lands somewhere an image or the cache maps — a function, a stub, or a
/// trampoline between images.
@Suite(.enabled(if: FullDyldCache.cachedHost != nil, "this Mac has no dyld shared cache to read"))
struct OperandAddressCacheTests {
    static let coreFoundationPath = "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation"

    /// How many of CoreFoundation's functions the test decodes.
    static let sampledFunctionCount = 100

    /// 100 of CoreFoundation's functions, spread evenly over its function
    /// table (every `count / 100`th start, from the first): a fixed sample,
    /// with no seed to drift.
    @Test func everyCallInASampleOfCoreFoundationLandsSomewhereMapped() throws {
        let cache = try #require(FullDyldCache.cachedHost)
        let images = CodeImageSet.dyldCache(
            cache,
            rules: RuntimeLibraryRules(isRuntimeLibrary: { _ in false }, isRuntimeHelperName: { _ in false }),
            visitingRuntimeLibrarySymbols: { _, _ in }
        )
        let imageIndex = try #require(images.imageIndex(forPath: Self.coreFoundationPath))
        let table = images.transientFunctionTable(ofImageAt: imageIndex)
        try #require(table.starts.count >= Self.sampledFunctionCount)
        let stride = table.starts.count / Self.sampledFunctionCount
        let disassembler = FunctionDisassembler(images: images)

        var callCount = 0
        var unplacedCalls: [String] = []
        for sampleIndex in 0 ..< Self.sampledFunctionCount {
            let start = table.starts[sampleIndex * stride]
            for instruction in try disassembler.instructions(ofFunctionAt: start, in: table) where instruction.mnemonic == "bl" {
                callCount += 1
                guard let operandAddress = instruction.operandAddress, operandAddress.role == .callTarget else {
                    unplacedCalls.append("0x\(String(instruction.address, radix: 16)): no call target")
                    continue
                }
                if case .unmapped = operandAddress.place.content {
                    unplacedCalls.append("0x\(String(instruction.address, radix: 16)): 0x\(String(operandAddress.address, radix: 16)) is unmapped")
                }
            }
        }
        #expect(callCount > 0, "the sample makes no call")
        #expect(unplacedCalls.isEmpty, "\(unplacedCalls.count) of \(callCount) calls:\n\(unplacedCalls.prefix(20).joined(separator: "\n"))")
    }
}
