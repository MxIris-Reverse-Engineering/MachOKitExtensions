import Foundation
import Testing
import MachOKit
@testable import MachOKitExtensions
import MachOSymbols
@testable import CPlusPlusSymbols

@Suite("CPlusPlusClassProviderTests")
struct CPlusPlusClassProviderTests {
    private static let outerTextAddress: UInt64 = 0xFFFF_FE00_0700_4000
    private static let kernelTextAddress: UInt64 = 0xFFFF_FE00_0700_8000
    private static let kernelTextFileOffset: UInt64 = 0x4000
    private static let kernelTextExecAddress: UInt64 = 0xFFFF_FE00_0700_C000
    private static let kernelTextExecFileOffset: UInt64 = 0x8000
    private static let driverTextAddress: UInt64 = 0xFFFF_FE00_0701_0000
    private static let driverTextFileOffset: UInt64 = 0xC000
    private static let driverTextExecAddress: UInt64 = 0xFFFF_FE00_0701_4000
    private static let driverTextExecFileOffset: UInt64 = 0x10000
    private static let dataConstAddress: UInt64 = 0xFFFF_FE00_0701_8000
    private static let dataConstFileOffset: UInt64 = 0x14000
    private static let dataConstSize: UInt64 = 0x8000
    private static let dataAddress: UInt64 = 0xFFFF_FE00_0702_0000
    private static let dataFileOffset: UInt64 = 0x1C000
    private static let dataFileSize: UInt64 = 0x4000
    private static let dataVirtualMemorySize: UInt64 = 0x8000
    private static let linkEditAddress: UInt64 = 0xFFFF_FE00_0702_8000
    private static let linkEditFileOffset: UInt64 = 0x20000
    private static let linkEditFileSize: UInt64 = 0x1000

    private static let kernelReleaseFunctionAddress: UInt64 = kernelTextExecAddress + 0x100
    private static let kernelReleaseFunctionOffset: Int = Int(kernelTextExecFileOffset + 0x100)
    private static let kernelMetaClassBSSAddress: UInt64 = dataAddress + 0x5040
    private static let kernelMetaClassBSSOffset: Int = Int(bitPattern: UInt(kernelMetaClassBSSAddress))
    private static let kernelSubClassMetaClassAddress: UInt64 = dataAddress + 0x5080
    private static let kernelSubClassMetaClassOffset: Int = Int(bitPattern: UInt(kernelSubClassMetaClassAddress))

    private static let driverStartFunctionAddress: UInt64 = driverTextExecAddress + 0x200
    private static let driverStartFunctionOffset: Int = Int(driverTextExecFileOffset + 0x200)
    private static let driverMetaClassOffset: Int = Int(dataConstFileOffset + 0x4200)
    private static let driverVirtualTableAddressPointOffset: Int = Int(dataConstFileOffset + 0x4010)
    private static let driverMetaVirtualTableAddressPointOffset: Int = Int(dataConstFileOffset + 0x4080)
    private static let driverRawHelperVirtualTableAddressPointOffset: Int = Int(dataConstFileOffset + 0x4100)

    /// - Parameter dataConstAddressShift: How much further from the header than
    ///   in the file `__DATA_CONST` lies in memory, as it does behind a segment
    ///   that ends in zero-fill memory.
    private static func makeSyntheticKernelFileset(dataConstAddressShift: UInt64 = 0) -> Data {
        var bytes = [UInt8](repeating: 0, count: Int(linkEditFileOffset + linkEditFileSize))

        func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + index] = byte
                }
            }
        }

        func writeString(_ string: String, at offset: Int) {
            for (index, byte) in string.utf8.enumerated() {
                bytes[offset + index] = byte
            }
        }

        func writeSegment64(
            named name: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32,
            sections: [(name: String, address: UInt64, size: UInt64, offset: UInt32, flags: UInt32)] = []
        ) -> Int {
            let commandSize = 72 + sections.count * 80
            write(UInt32(0x19), at: offset)
            write(UInt32(commandSize), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
            write(UInt32(sections.count), at: offset + 64)

            var sectionCursor = offset + 72
            for section in sections {
                writeString(section.name, at: sectionCursor)
                writeString(name, at: sectionCursor + 16)
                write(section.address, at: sectionCursor + 32)
                write(section.size, at: sectionCursor + 40)
                write(section.offset, at: sectionCursor + 48)
                write(UInt32(3), at: sectionCursor + 52)
                write(section.flags, at: sectionCursor + 64)
                sectionCursor += 80
            }
            return commandSize
        }

        func writeFilesetEntry(
            identifier: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            fileOffset: UInt64
        ) -> Int {
            let alignedSize = (32 + identifier.utf8.count + 1 + 7) & ~7
            write(UInt32(0x8000_0035), at: offset)
            write(UInt32(alignedSize), at: offset + 4)
            write(virtualMemoryAddress, at: offset + 8)
            write(fileOffset, at: offset + 16)
            write(UInt32(32), at: offset + 24)
            writeString(identifier, at: offset + 32)
            return alignedSize
        }

        // Symbol table and string table in __LINKEDIT
        let kernelSymbolTableOffset = Int(linkEditFileOffset)
        let driverSymbolTableOffset = Int(linkEditFileOffset) + 16
        let stringTableOffset = Int(linkEditFileOffset) + 0x40
        let fixupsOffset = Int(linkEditFileOffset) + 0x100

        let kernelReleaseSymbol = "__ZN8OSObject7releaseEv"
        let driverStartSymbol = "__ZN15SyntheticDriver5startEv"
        let kernelStringIndex = 1
        let driverStringIndex = kernelStringIndex + kernelReleaseSymbol.utf8.count + 1
        writeString(kernelReleaseSymbol, at: stringTableOffset + kernelStringIndex)
        writeString(driverStartSymbol, at: stringTableOffset + driverStringIndex)
        let stringTableSize = driverStringIndex + driverStartSymbol.utf8.count + 1

        write(UInt32(kernelStringIndex), at: kernelSymbolTableOffset)
        write(UInt8(0x0F), at: kernelSymbolTableOffset + 4)
        write(UInt8(1), at: kernelSymbolTableOffset + 5)
        write(kernelReleaseFunctionAddress, at: kernelSymbolTableOffset + 8)

        write(UInt32(driverStringIndex), at: driverSymbolTableOffset)
        write(UInt8(0x0F), at: driverSymbolTableOffset + 4)
        write(UInt8(1), at: driverSymbolTableOffset + 5)
        write(driverStartFunctionAddress, at: driverSymbolTableOffset + 8)

        // Chained fixups on page 1 of __DATA_CONST (driver's vtable slots at 0x18010 and 0x18018):
        //   slot 0 at 0x18010 -> kernelReleaseFunctionAddress (external to driver)
        //   slot 1 at 0x18018 -> driverStartFunctionAddress (internal to driver)
        write(UInt32(0), at: fixupsOffset + 0)
        write(UInt32(32), at: fixupsOffset + 4)
        write(UInt32(128), at: fixupsOffset + 8)
        write(UInt32(128), at: fixupsOffset + 12)
        write(UInt32(0), at: fixupsOffset + 16)
        write(UInt32(1), at: fixupsOffset + 20)
        write(UInt32(0), at: fixupsOffset + 24)

        let startsInImageOffset = fixupsOffset + 32
        write(UInt32(4), at: startsInImageOffset + 0)
        write(UInt32(0), at: startsInImageOffset + 4)
        write(UInt32(24), at: startsInImageOffset + 8)
        write(UInt32(0), at: startsInImageOffset + 12)
        write(UInt32(0), at: startsInImageOffset + 16)

        let segmentStartsOffset = startsInImageOffset + 24
        write(UInt32(26), at: segmentStartsOffset + 0)
        write(UInt16(0x4000), at: segmentStartsOffset + 4)
        write(UInt16(8), at: segmentStartsOffset + 6) // DYLD_CHAINED_PTR_64_KERNEL_CACHE
        write(dataConstFileOffset + dataConstAddressShift, at: segmentStartsOffset + 8)
        write(UInt32(0), at: segmentStartsOffset + 16)
        write(UInt16(2), at: segmentStartsOffset + 20)
        write(UInt16(0xFFFF), at: segmentStartsOffset + 22)
        write(UInt16(0x10), at: segmentStartsOffset + 24) // page 1 offset 0x18010

        let kernelReleaseRuntimeOffset = kernelReleaseFunctionAddress - outerTextAddress
        let driverStartRuntimeOffset = driverStartFunctionAddress - outerTextAddress
        // next = 2 (stride 4 -> +8 bytes)
        write((kernelReleaseRuntimeOffset & 0x3FFF_FFFF) | (UInt64(2) << 51), at: driverVirtualTableAddressPointOffset)
        write(driverStartRuntimeOffset & 0x3FFF_FFFF, at: driverVirtualTableAddressPointOffset + 8)

        // Outer header + load commands
        var cursor = 32
        cursor += writeSegment64(
            named: "__TEXT",
            at: cursor,
            virtualMemoryAddress: outerTextAddress,
            virtualMemorySize: 0x14000,
            fileOffset: 0,
            fileSize: 0x14000,
            protection: 5
        )
        cursor += writeSegment64(
            named: "__DATA_CONST",
            at: cursor,
            virtualMemoryAddress: dataConstAddress + dataConstAddressShift,
            virtualMemorySize: dataConstSize,
            fileOffset: dataConstFileOffset,
            fileSize: dataConstSize,
            protection: 3
        )
        cursor += writeSegment64(
            named: "__DATA",
            at: cursor,
            virtualMemoryAddress: dataAddress,
            virtualMemorySize: dataVirtualMemorySize,
            fileOffset: dataFileOffset,
            fileSize: dataFileSize,
            protection: 3
        )
        cursor += writeSegment64(
            named: "__LINKEDIT",
            at: cursor,
            virtualMemoryAddress: linkEditAddress,
            virtualMemorySize: linkEditFileSize,
            fileOffset: linkEditFileOffset,
            fileSize: linkEditFileSize,
            protection: 1
        )
        write(UInt32(0x8000_0034), at: cursor) // LC_DYLD_CHAINED_FIXUPS
        write(UInt32(16), at: cursor + 4)
        write(UInt32(fixupsOffset), at: cursor + 8)
        write(UInt32(160), at: cursor + 12)
        cursor += 16
        cursor += writeFilesetEntry(
            identifier: "com.apple.kernel",
            at: cursor,
            virtualMemoryAddress: kernelTextAddress,
            fileOffset: kernelTextFileOffset
        )
        cursor += writeFilesetEntry(
            identifier: "com.apple.driver.SyntheticDriver",
            at: cursor,
            virtualMemoryAddress: driverTextAddress,
            fileOffset: driverTextFileOffset
        )

        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0xC000_0002), at: 8)
        write(UInt32(0xC), at: 12)
        write(UInt32(7), at: 16)
        write(UInt32(cursor - 32), at: 20)

        func writeChild(
            at entryOffset: Int,
            fileType: UInt32,
            textAddress: UInt64,
            textFileOffset: UInt64,
            textExecAddress: UInt64,
            textExecFileOffset: UInt64,
            dataConstSliceAddress: UInt64,
            dataConstSliceFileOffset: UInt64,
            includeDataSegment: Bool,
            symbolTableOffset: Int
        ) {
            var childCursor = entryOffset + 32
            var commandCount: UInt32 = 0
            childCursor += writeSegment64(
                named: "__TEXT",
                at: childCursor,
                virtualMemoryAddress: textAddress,
                virtualMemorySize: 0x4000,
                fileOffset: textFileOffset,
                fileSize: 0x4000,
                protection: 5
            )
            commandCount += 1
            childCursor += writeSegment64(
                named: "__TEXT_EXEC",
                at: childCursor,
                virtualMemoryAddress: textExecAddress,
                virtualMemorySize: 0x4000,
                fileOffset: textExecFileOffset,
                fileSize: 0x4000,
                protection: 5,
                sections: [
                    (name: "__text", address: textExecAddress, size: 0x1000, offset: UInt32(textExecFileOffset), flags: 0x8000_0400),
                ]
            )
            commandCount += 1
            childCursor += writeSegment64(
                named: "__DATA_CONST",
                at: childCursor,
                virtualMemoryAddress: dataConstSliceAddress,
                virtualMemorySize: 0x4000,
                fileOffset: dataConstSliceFileOffset,
                fileSize: 0x4000,
                protection: 3,
                sections: [
                    (name: "__const", address: dataConstSliceAddress, size: 0x1000, offset: UInt32(dataConstSliceFileOffset), flags: 0),
                ]
            )
            commandCount += 1
            if includeDataSegment {
                childCursor += writeSegment64(
                    named: "__DATA",
                    at: childCursor,
                    virtualMemoryAddress: dataAddress,
                    virtualMemorySize: dataVirtualMemorySize,
                    fileOffset: dataFileOffset,
                    fileSize: dataFileSize,
                    protection: 3
                )
                commandCount += 1
            }
            childCursor += writeSegment64(
                named: "__LINKEDIT",
                at: childCursor,
                virtualMemoryAddress: linkEditAddress,
                virtualMemorySize: linkEditFileSize,
                fileOffset: linkEditFileOffset,
                fileSize: linkEditFileSize,
                protection: 1
            )
            commandCount += 1
            write(UInt32(0x2), at: childCursor) // LC_SYMTAB
            write(UInt32(24), at: childCursor + 4)
            write(UInt32(symbolTableOffset), at: childCursor + 8)
            write(UInt32(1), at: childCursor + 12)
            write(UInt32(stringTableOffset), at: childCursor + 16)
            write(UInt32(stringTableSize), at: childCursor + 20)
            childCursor += 24
            commandCount += 1

            write(UInt32(0xFEED_FACF), at: entryOffset + 0)
            write(UInt32(0x0100_000C), at: entryOffset + 4)
            write(UInt32(0xC000_0002), at: entryOffset + 8)
            write(fileType, at: entryOffset + 12)
            write(commandCount, at: entryOffset + 16)
            write(UInt32(childCursor - (entryOffset + 32)), at: entryOffset + 20)
        }

        writeChild(
            at: Int(kernelTextFileOffset),
            fileType: 0x2,
            textAddress: kernelTextAddress,
            textFileOffset: kernelTextFileOffset,
            textExecAddress: kernelTextExecAddress,
            textExecFileOffset: kernelTextExecFileOffset,
            dataConstSliceAddress: dataConstAddress + dataConstAddressShift,
            dataConstSliceFileOffset: dataConstFileOffset,
            includeDataSegment: true,
            symbolTableOffset: kernelSymbolTableOffset
        )
        writeChild(
            at: Int(driverTextFileOffset),
            fileType: 0xB,
            textAddress: driverTextAddress,
            textFileOffset: driverTextFileOffset,
            textExecAddress: driverTextExecAddress,
            textExecFileOffset: driverTextExecFileOffset,
            dataConstSliceAddress: dataConstAddress + dataConstAddressShift + 0x4000,
            dataConstSliceFileOffset: dataConstFileOffset + 0x4000,
            includeDataSegment: false,
            symbolTableOffset: driverSymbolTableOffset
        )

        return Data(bytes)
    }

    private struct SyntheticKernelClassProvider: CPlusPlusClassProviding {
        static let ioKitKind = CPlusPlusClass.MetadataKind(rawValue: "IOKitMetaClass")

        let identifier: String

        func supplementalClasses(
            in machO: any MachORepresentableWithCache,
            symbolStore: CPlusPlusSymbolIndexStore
        ) -> [CPlusPlusSupplementalClass] {
            if machO.imagePath == "com.apple.kernel" {
                return [
                    CPlusPlusSupplementalClass(
                        qualifiedName: "OSObject",
                        scopePath: ["OSObject"],
                        baseName: "OSObject",
                        mangledTypeName: "8OSObject",
                        primaryOffset: CPlusPlusClassProviderTests.kernelMetaClassBSSOffset,
                        metadataKind: Self.ioKitKind,
                        instanceSize: 16,
                        virtualTables: [
                            CPlusPlusSupplementalVirtualTable(
                                addressPointOffset: Int(CPlusPlusClassProviderTests.dataConstFileOffset + 0x10),
                                offsetToTop: 0,
                                slots: [
                                    .function(offset: CPlusPlusClassProviderTests.kernelReleaseFunctionOffset),
                                ]
                            ),
                        ]
                    ),
                    CPlusPlusSupplementalClass(
                        qualifiedName: "IOService",
                        scopePath: ["IOService"],
                        baseName: "IOService",
                        mangledTypeName: "9IOService",
                        primaryOffset: CPlusPlusClassProviderTests.kernelSubClassMetaClassOffset,
                        metadataKind: Self.ioKitKind,
                        instanceSize: 96,
                        bases: [
                            CPlusPlusSupplementalClass.Base(
                                qualifiedName: "OSObject",
                                mangledTypeName: "8OSObject",
                                target: .sameImage(offset: CPlusPlusClassProviderTests.kernelMetaClassBSSOffset)
                            ),
                        ],
                        virtualTables: [
                            CPlusPlusSupplementalVirtualTable(
                                addressPointOffset: Int(CPlusPlusClassProviderTests.dataConstFileOffset + 0x80),
                                offsetToTop: 0,
                                slots: [
                                    .function(offset: CPlusPlusClassProviderTests.kernelReleaseFunctionOffset),
                                ]
                            ),
                        ]
                    ),
                ]
            }
            if machO.imagePath == "com.apple.driver.SyntheticDriver" {
                return [
                    CPlusPlusSupplementalClass(
                        qualifiedName: "SyntheticDriver",
                        scopePath: ["SyntheticDriver"],
                        baseName: "SyntheticDriver",
                        mangledTypeName: "15SyntheticDriver",
                        primaryOffset: CPlusPlusClassProviderTests.driverMetaClassOffset,
                        metadataKind: Self.ioKitKind,
                        instanceSize: 128,
                        bases: [
                            CPlusPlusSupplementalClass.Base(
                                qualifiedName: "OSObject",
                                mangledTypeName: "8OSObject",
                                target: .externalAddress(CPlusPlusClassProviderTests.kernelMetaClassBSSAddress)
                            ),
                        ],
                        virtualTables: [
                            CPlusPlusSupplementalVirtualTable(
                                addressPointOffset: CPlusPlusClassProviderTests.driverVirtualTableAddressPointOffset,
                                offsetToTop: 0,
                                slots: [
                                    .otherImage(address: CPlusPlusClassProviderTests.kernelReleaseFunctionAddress),
                                    .function(offset: CPlusPlusClassProviderTests.driverStartFunctionOffset),
                                ]
                            ),
                        ]
                    ),
                    CPlusPlusSupplementalClass(
                        qualifiedName: "SyntheticDriver::MetaClass",
                        scopePath: ["SyntheticDriver", "MetaClass"],
                        baseName: "MetaClass",
                        mangledTypeName: "N15SyntheticDriver9MetaClassE",
                        primaryOffset: CPlusPlusClassProviderTests.driverMetaVirtualTableAddressPointOffset,
                        metadataKind: Self.ioKitKind,
                        instanceSize: nil,
                        virtualTables: []
                    ),
                    CPlusPlusSupplementalClass(
                        qualifiedName: "RawHelper",
                        scopePath: ["RawHelper"],
                        baseName: "RawHelper",
                        mangledTypeName: "9RawHelper",
                        primaryOffset: CPlusPlusClassProviderTests.driverRawHelperVirtualTableAddressPointOffset,
                        metadataKind: .virtualTableSymbol,
                        instanceSize: nil,
                        virtualTables: [
                            CPlusPlusSupplementalVirtualTable(
                                addressPointOffset: CPlusPlusClassProviderTests.driverRawHelperVirtualTableAddressPointOffset,
                                offsetToTop: 0,
                                slots: [
                                    .function(offset: CPlusPlusClassProviderTests.driverStartFunctionOffset),
                                ]
                            ),
                        ]
                    ),
                ]
            }
            return []
        }
    }

    @Test func providerRegistryInvalidatesCacheAndResolvesCrossFilesetVirtualFunctions() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CPlusPlusClassProviderTests-\(UUID().uuidString)")
        try Self.makeSyntheticKernelFileset().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let fileset = try MachOFile(url: url)
        let children = try fileset.filesetMachOFiles()
        let kernel = try #require(children.first)
        let driver = try #require(children.last)

        let registry = CPlusPlusClassProviderRegistry()
        let store = CPlusPlusClassIndexStore(symbolStore: .shared, providerRegistry: registry)

        // Before provider registration: no RTTI classes exist in the -fno-rtti kernel fileset.
        #expect(store.classes(in: driver).isEmpty)
        #expect(store.contains(in: driver))

        // Register provider (and verify duplicate registration with the same identifier is ignored).
        registry.register(SyntheticKernelClassProvider(identifier: "com.test.kernelcache"))
        registry.register(SyntheticKernelClassProvider(identifier: "com.test.kernelcache"))
        #expect(registry.registeredIdentifiers == ["com.test.kernelcache"])

        // Generation bumped: cached empty index is invalidated automatically on next query.
        let driverClasses = store.classes(in: driver)
        #expect(driverClasses.map(\.qualifiedName) == ["RawHelper", "SyntheticDriver", "SyntheticDriver::MetaClass"])

        let syntheticDriver = try #require(store.class(named: "SyntheticDriver", in: driver))
        #expect(syntheticDriver.metadataKind == SyntheticKernelClassProvider.ioKitKind)
        #expect(syntheticDriver.instanceSize == 128)
        #expect(syntheticDriver.bases.count == 1)
        #expect(syntheticDriver.bases[0].qualifiedName == "OSObject")
        #expect(syntheticDriver.bases[0].location == .otherImage(installName: "com.apple.kernel"))

        let rawHelper = try #require(store.class(named: "RawHelper", in: driver))
        #expect(rawHelper.metadataKind == .virtualTableSymbol)
        #expect(rawHelper.instanceSize == nil)

        // Same-image derivedClasses query works for supplemental classes.
        let osObject = try #require(store.class(named: "OSObject", in: kernel))
        let kernelDerived = store.derivedClasses(of: osObject, in: kernel)
        #expect(kernelDerived.map(\.qualifiedName) == ["IOService"])

        // Cross-fileset virtual function naming resolves inherited OSObject::release() across images.
        let virtualTables = store.virtualTables(of: syntheticDriver, in: driver)
        #expect(virtualTables.count == 1)
        let functions = virtualTables[0].functions
        #expect(functions.count == 2)
        #expect(functions[0].name?.demangledName == "OSObject::release()")
        #expect(functions[0].baseFunction?.className == "OSObject")
        #expect(functions[0].baseFunction?.isInherited == true)
        #expect(functions[1].name?.demangledName == "SyntheticDriver::start()")
        #expect(functions[1].baseFunction == nil)
    }

    private struct FixedSymbolProvider: SupplementalSymbolProviding {
        let identifier = "com.test.supplemental-symbols"
        let symbols: [SupplementalSymbol]

        func supplementalSymbols(for machO: MachOFile) -> [SupplementalSymbol] {
            machO.imagePath == "com.apple.kernel" ? symbols : []
        }
    }

    /// The synthetic kernel, whose own table names only `OSObject::release()`,
    /// and a store that also asks for `symbols`.
    private static func withKernel(supplementing symbols: [SupplementalSymbol], _ body: (MachOFile, CPlusPlusSymbolIndexStore) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SupplementalSymbolTests-\(UUID().uuidString)")
        try makeSyntheticKernelFileset().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let kernel = try #require(try MachOFile(url: url).filesetMachOFiles().first)
        let registry = SupplementalSymbolProviderRegistry()
        registry.register(FixedSymbolProvider(symbols: symbols))
        registry.register(FixedSymbolProvider(symbols: [SupplementalSymbol(name: "__Z7ignoredv", address: kernelTextExecAddress)]))
        #expect(registry.registeredIdentifiers == ["com.test.supplemental-symbols"])
        try body(kernel, CPlusPlusSymbolIndexStore(supplementalSymbolProviders: registry))
    }

    @Test func supplementalSymbolsAreFoundByNameAddressAndScope() throws {
        let startAddress = Self.kernelReleaseFunctionAddress + 0x40
        let startOffset = Self.kernelReleaseFunctionOffset + 0x40
        try Self.withKernel(supplementing: [
            SupplementalSymbol(name: "__ZN9IOService5startEPS_", address: startAddress),
            // In the zero-fill tail of `__DATA`, which no file offset reaches.
            SupplementalSymbol(name: "__ZN9IOService10gMetaClassE", address: Self.kernelSubClassMetaClassAddress),
        ]) { kernel, store in
            #expect(store.symbol(named: "__ZN9IOService5startEPS_", in: kernel)?.offset == startOffset)
            #expect(store.symbols(for: startOffset, in: kernel).map(\.name.demangledName) == ["IOService::start(IOService*)"])
            let scope = try #require(store.scope(named: "IOService", in: kernel))
            #expect(Set(store.members(of: scope, in: kernel).map(\.name.baseName)) == ["start", "gMetaClass"])
            #expect(store.symbols(for: Self.kernelSubClassMetaClassOffset, in: kernel).map(\.name.baseName) == ["gMetaClass"])
            // The image's own symbol is still there.
            #expect(store.symbol(named: "__ZN8OSObject7releaseEv", in: kernel)?.offset == Self.kernelReleaseFunctionOffset)
            #expect(store.symbol(named: "__Z7ignoredv", in: kernel) == nil)
        }
    }

    @Test func anAddressTheImageNamesKeepsItsOwnName() throws {
        try Self.withKernel(supplementing: [
            SupplementalSymbol(name: "__ZN8OSObject5aliasEv", address: Self.kernelReleaseFunctionAddress),
        ]) { kernel, store in
            #expect(store.symbols(for: Self.kernelReleaseFunctionOffset, in: kernel).map(\.name.demangledName) == ["OSObject::release()"])
            #expect(store.symbol(named: "__ZN8OSObject5aliasEv", in: kernel) == nil)
        }
    }

    /// Two files' `static` functions can share a name, and a name keeps the
    /// offset it was filed under last: the image's own must be that one.
    @Test func aSupplementalSymbolNeverMovesTheImagesOwnOfTheSameName() throws {
        try Self.withKernel(supplementing: [
            SupplementalSymbol(name: "__ZN8OSObject7releaseEv", address: Self.kernelReleaseFunctionAddress + 0x80),
        ]) { kernel, store in
            #expect(store.symbol(named: "__ZN8OSObject7releaseEv", in: kernel)?.offset == Self.kernelReleaseFunctionOffset)
            #expect(store.symbols(for: Self.kernelReleaseFunctionOffset, in: kernel).map(\.name.demangledName) == ["OSObject::release()"])
        }
    }

    @Test func anImageWithoutSupplementalSymbolsIndexesAsBefore() throws {
        try Self.withKernel(supplementing: []) { kernel, store in
            #expect(store.childScopes(of: .global, in: kernel).map(\.qualifiedName) == ["OSObject"])
            #expect(store.members(of: .global, in: kernel).isEmpty)
        }
    }

    /// `Base` declares three slots none of whose implementations a symbol
    /// names; `Derived`, in the other image, keeps, overrides and inherits
    /// them, and adds one a symbol does name.
    private struct DeclaringClassProvider: CPlusPlusClassProviding {
        let identifier = "com.test.declared-names"

        func supplementalClasses(in machO: any MachORepresentableWithCache, symbolStore: CPlusPlusSymbolIndexStore) -> [CPlusPlusSupplementalClass] {
            let unnamedFunctionOffset = CPlusPlusClassProviderTests.kernelReleaseFunctionOffset + 0x40
            let unnamedFunctionAddress = CPlusPlusClassProviderTests.kernelReleaseFunctionAddress + 0x40
            if machO.imagePath == "com.apple.kernel" {
                return [
                    CPlusPlusSupplementalClass(
                        qualifiedName: "Base",
                        scopePath: ["Base"],
                        baseName: "Base",
                        mangledTypeName: "4Base",
                        primaryOffset: CPlusPlusClassProviderTests.kernelMetaClassBSSOffset,
                        metadataKind: SyntheticKernelClassProvider.ioKitKind,
                        virtualTables: [
                            CPlusPlusSupplementalVirtualTable(
                                addressPointOffset: Int(CPlusPlusClassProviderTests.dataConstFileOffset + 0x10),
                                offsetToTop: 0,
                                slots: [.function(offset: unnamedFunctionOffset), .pureVirtual, .function(offset: CPlusPlusClassProviderTests.kernelReleaseFunctionOffset)],
                                declaredFunctionNames: [0: "__ZN4Base4keptEv", 1: "__ZN4Base4pureEv", 2: "__ZN4Base5wrongEv"]
                            ),
                        ]
                    ),
                ]
            }
            return [
                CPlusPlusSupplementalClass(
                    qualifiedName: "Derived",
                    scopePath: ["Derived"],
                    baseName: "Derived",
                    mangledTypeName: "7Derived",
                    primaryOffset: CPlusPlusClassProviderTests.driverMetaClassOffset,
                    metadataKind: SyntheticKernelClassProvider.ioKitKind,
                    bases: [.init(qualifiedName: "Base", mangledTypeName: "4Base", target: .externalAddress(CPlusPlusClassProviderTests.kernelMetaClassBSSAddress))],
                    virtualTables: [
                        CPlusPlusSupplementalVirtualTable(
                            addressPointOffset: CPlusPlusClassProviderTests.driverVirtualTableAddressPointOffset,
                            offsetToTop: 0,
                            slots: [
                                .otherImage(address: unnamedFunctionAddress),
                                .function(offset: CPlusPlusClassProviderTests.driverStartFunctionOffset + 0x40),
                                .otherImage(address: CPlusPlusClassProviderTests.kernelReleaseFunctionAddress),
                                .function(offset: CPlusPlusClassProviderTests.driverStartFunctionOffset),
                            ]
                        ),
                    ]
                ),
            ]
        }
    }

    @Test func declaredNamesFillSlotsNoSymbolNamesHereAndInDerivedClasses() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CPlusPlusDeclaredNameTests-\(UUID().uuidString)")
        try Self.makeSyntheticKernelFileset().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let children = try MachOFile(url: url).filesetMachOFiles()
        let kernel = try #require(children.first)
        let driver = try #require(children.last)
        let registry = CPlusPlusClassProviderRegistry()
        registry.register(DeclaringClassProvider())
        let store = CPlusPlusClassIndexStore(symbolStore: CPlusPlusSymbolIndexStore(supplementalSymbolProviders: .init()), providerRegistry: registry)

        let base = try #require(store.class(named: "Base", in: kernel))
        let baseFunctions = try #require(store.virtualTables(of: base, in: kernel).first).functions
        #expect(baseFunctions.map { $0.name?.demangledName } == ["Base::kept()", "Base::pure()", "OSObject::release()"])
        #expect(baseFunctions.map(\.isNameInferred) == [true, true, false])
        // The symbol at the implementation settles the name: nothing is left
        // to declare.
        #expect(baseFunctions[2].declaredName == nil)
        #expect(baseFunctions[0].symbolName == nil)

        let derived = try #require(store.class(named: "Derived", in: driver))
        let derivedFunctions = try #require(store.virtualTables(of: derived, in: driver).first).functions
        #expect(derivedFunctions.map { $0.name?.demangledName } == ["Base::kept()", "Base::pure()", "OSObject::release()", "SyntheticDriver::start()"])
        #expect(derivedFunctions.map(\.isNameInferred) == [true, true, false, false])
        #expect(derivedFunctions.map { $0.baseFunction?.isInherited } == [true, false, true, nil])
    }

    @Test("A fileset child's data slots are decoded page by page, at their file offsets", arguments: [UInt64(0), 0x10_0000])
    func imagePointerSlotsDecodesFilesetChildDataSectionPagesLocally(dataConstAddressShift: UInt64) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImagePointerSlotsFilesetTests-\(UUID().uuidString)")
        try Self.makeSyntheticKernelFileset(dataConstAddressShift: dataConstAddressShift).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let fileset = try MachOFile(url: url)
        let children = try fileset.filesetMachOFiles()
        let driver = try #require(children.last)

        let slots = ImagePointerSlots(image: .file(driver))
        #expect(slots.isFilesetImage)
        #expect(slots.isExecutable(offset: Self.driverStartFunctionOffset))
        #expect(!slots.isExecutable(offset: Self.driverVirtualTableAddressPointOffset))

        var seenSlots: [(Int, ImagePointerSlots.Content)] = []
        slots.forEachDataSlot { offset, content in
            seenSlots.append((offset, content))
        }
        #expect(seenSlots.count == 2)
        #expect(seenSlots[0].0 == Self.driverVirtualTableAddressPointOffset)
        #expect(seenSlots[0].1 == .externalAddress(Self.kernelReleaseFunctionAddress))
        #expect(seenSlots[1].0 == Self.driverVirtualTableAddressPointOffset + 8)
        #expect(seenSlots[1].1 == .internalPointer(offset: Self.driverStartFunctionOffset, topByte: 0))

        #expect(!slots.holdsSmallInteger(atOffset: Self.driverVirtualTableAddressPointOffset))
        #expect(slots.holdsSmallInteger(atOffset: Self.driverVirtualTableAddressPointOffset - 8))
    }

    @Test func siblingFilesetImagesShareSingleLocatorInstance() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedLocatorFilesetTests-\(UUID().uuidString)")
        try Self.makeSyntheticKernelFileset().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let fileset = try MachOFile(url: url)
        let children = try fileset.filesetMachOFiles()
        let kernel = try #require(children.first)
        let driver = try #require(children.last)

        let cache = LocatorCache()
        let kernelLocator = cache.locator(for: .file(kernel), dependencySearchPaths: [])
        let driverLocator = cache.locator(for: .file(driver), dependencySearchPaths: nil)
        let outerLocator = cache.locator(for: .file(fileset), dependencySearchPaths: nil)
        #expect(kernelLocator === driverLocator)
        #expect(kernelLocator === outerLocator)

        // Removing one sibling keeps the shared locator alive for the other;
        // removing the last active sibling automatically releases the shared locator.
        cache.remove(for: .file(kernel))
        #expect(cache.locator(for: .file(driver), dependencySearchPaths: nil) === driverLocator)
        cache.remove(for: .file(driver))
        let freshLocator = cache.locator(for: .file(kernel), dependencySearchPaths: nil)
        #expect(freshLocator !== kernelLocator)
    }

    @Test func outerFilesetContainerNeverExpandsFixupMapInClassStoreOrPointerSlots() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OuterFilesetGuardTests-\(UUID().uuidString)")
        try Self.makeSyntheticKernelFileset().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let fileset = try MachOFile(url: url)
        let slots = ImagePointerSlots(image: .file(fileset))
        #expect(slots.isFilesetImage)
        #expect(!fileset.cached.storage.hasComputedFixupPointersByOffset)

        let store = CPlusPlusClassIndexStore(symbolStore: .shared, providerRegistry: CPlusPlusClassProviderRegistry())
        #expect(store.classes(in: fileset).isEmpty)
        #expect(!fileset.cached.storage.hasComputedFixupPointersByOffset)
        store.remove(for: fileset)
    }

    @Test func runtimeTypeInformationTakesPrecedenceAndEnrichesFromSupplementalProvider() throws {
        // Test against a real compiled RTTI library (CPlusPlusSymbolsFixture via this process)
        // to verify RTTI metadataKind stays .runtimeTypeInformation while instanceSize enriches.
        guard let image = MachOImage(name: "libc++abi") else { return }

        struct EnrichingProvider: CPlusPlusClassProviding {
            let identifier = "com.test.rtti-enrichment"
            func supplementalClasses(
                in machO: any MachORepresentableWithCache,
                symbolStore: CPlusPlusSymbolIndexStore
            ) -> [CPlusPlusSupplementalClass] {
                [
                    CPlusPlusSupplementalClass(
                        qualifiedName: "std::exception",
                        scopePath: ["std", "exception"],
                        baseName: "exception",
                        mangledTypeName: "St9exception",
                        primaryOffset: 0xDEAD,
                        metadataKind: .virtualTableSymbol,
                        instanceSize: 16,
                        virtualTables: []
                    ),
                ]
            }
        }

        let registry = CPlusPlusClassProviderRegistry()
        registry.register(EnrichingProvider())
        let store = CPlusPlusClassIndexStore(symbolStore: .shared, providerRegistry: registry)
        let stdException = try #require(store.class(named: "std::exception", in: image))
        #expect(stdException.metadataKind == .runtimeTypeInformation)
        #expect(stdException.typeInfoOffset != 0xDEAD)
        #expect(stdException.instanceSize == 16)
        #expect(stdException.hasVirtualTable)
    }

    @Test func imagePointerSlotsIgnoresPageZeroAndZeroFillBSSAddresses() throws {
        // Standalone executable with __PAGEZERO, __TEXT, __DATA (with zerofill BSS tail), and __LINKEDIT.
        // A chained rebase targeting __DATA's BSS tail (delta >= filesize) must NOT collide onto __LINKEDIT,
        // and a rebase targeting __PAGEZERO must NOT collide onto __TEXT.
        let textAddress: UInt64 = 0x1_0000_0000
        let dataAddress: UInt64 = 0x1_0000_4000
        let linkEditAddress: UInt64 = 0x1_0000_8000
        var bytes = [UInt8](repeating: 0, count: 0x6000)

        func write<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    bytes[offset + index] = byte
                }
            }
        }
        func writeString(_ string: String, at offset: Int) {
            for (index, byte) in string.utf8.enumerated() {
                bytes[offset + index] = byte
            }
        }
        func writeSegment64(
            named name: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32,
            sections: [(name: String, address: UInt64, size: UInt64, offset: UInt32, flags: UInt32)] = []
        ) -> Int {
            let commandSize = 72 + sections.count * 80
            write(UInt32(0x19), at: offset)
            write(UInt32(commandSize), at: offset + 4)
            writeString(name, at: offset + 8)
            write(virtualMemoryAddress, at: offset + 24)
            write(virtualMemorySize, at: offset + 32)
            write(fileOffset, at: offset + 40)
            write(fileSize, at: offset + 48)
            write(protection, at: offset + 56)
            write(protection, at: offset + 60)
            write(UInt32(sections.count), at: offset + 64)
            var sectionCursor = offset + 72
            for section in sections {
                writeString(section.name, at: sectionCursor)
                writeString(name, at: sectionCursor + 16)
                write(section.address, at: sectionCursor + 32)
                write(section.size, at: sectionCursor + 40)
                write(section.offset, at: sectionCursor + 48)
                write(UInt32(3), at: sectionCursor + 52)
                write(section.flags, at: sectionCursor + 64)
                sectionCursor += 80
            }
            return commandSize
        }

        // Chained fixup in __DATA (seg[2], fileoff = 0x4000, filesize = 0x1000, vmsize = 0x4000):
        //   0x4010: DYLD_CHAINED_PTR_64_OFFSET rebase -> runtimeOffset = 0x5200 (lands in __DATA BSS tail 0x1_0000_5200!)
        //   0x4018: DYLD_CHAINED_PTR_64_OFFSET rebase -> runtimeOffset = 0x100 (valid __TEXT file-backed target!)
        let bssRebaseWord: UInt64 = (UInt64(2) << 51) | UInt64(0x5200)
        let textRebaseWord: UInt64 = UInt64(0x100)
        write(bssRebaseWord, at: 0x4010)
        write(textRebaseWord, at: 0x4018)

        let fixupsOffset = 0x5000
        write(UInt32(0), at: fixupsOffset + 0)
        write(UInt32(32), at: fixupsOffset + 4)
        write(UInt32(128), at: fixupsOffset + 8)
        write(UInt32(128), at: fixupsOffset + 12)
        write(UInt32(0), at: fixupsOffset + 16)
        write(UInt32(1), at: fixupsOffset + 20)
        write(UInt32(0), at: fixupsOffset + 24)

        let startsInImageOffset = fixupsOffset + 32
        write(UInt32(4), at: startsInImageOffset + 0)
        write(UInt32(0), at: startsInImageOffset + 4)  // __PAGEZERO
        write(UInt32(0), at: startsInImageOffset + 8)  // __TEXT
        write(UInt32(20), at: startsInImageOffset + 12) // __DATA
        write(UInt32(0), at: startsInImageOffset + 16) // __LINKEDIT

        let segmentStartsOffset = startsInImageOffset + 20
        write(UInt32(24), at: segmentStartsOffset + 0)
        write(UInt16(0x4000), at: segmentStartsOffset + 4)
        write(UInt16(6), at: segmentStartsOffset + 6) // DYLD_CHAINED_PTR_64_OFFSET
        write(UInt64(0x4000), at: segmentStartsOffset + 8)
        write(UInt32(0), at: segmentStartsOffset + 16)
        write(UInt16(1), at: segmentStartsOffset + 20)
        write(UInt16(0x10), at: segmentStartsOffset + 22)

        var cursor = 32
        cursor += writeSegment64(named: "__PAGEZERO", at: cursor, virtualMemoryAddress: 0, virtualMemorySize: 0x1_0000_0000, fileOffset: 0, fileSize: 0, protection: 0)
        cursor += writeSegment64(named: "__TEXT", at: cursor, virtualMemoryAddress: textAddress, virtualMemorySize: 0x4000, fileOffset: 0, fileSize: 0x4000, protection: 5)
        cursor += writeSegment64(named: "__DATA", at: cursor, virtualMemoryAddress: dataAddress, virtualMemorySize: 0x4000, fileOffset: 0x4000, fileSize: 0x1000, protection: 3, sections: [
            ("__data", dataAddress, 0x100, 0x4000, 0x0),
        ])
        cursor += writeSegment64(named: "__LINKEDIT", at: cursor, virtualMemoryAddress: linkEditAddress, virtualMemorySize: 0x1000, fileOffset: 0x5000, fileSize: 0x1000, protection: 1)
        write(UInt32(0x8000_0034), at: cursor)
        write(UInt32(16), at: cursor + 4)
        write(UInt32(fixupsOffset), at: cursor + 8)
        write(UInt32(160), at: cursor + 12)
        cursor += 16

        write(UInt32(0xFEED_FACF), at: 0)
        write(UInt32(0x0100_000C), at: 4)
        write(UInt32(0x0000_0000), at: 8)
        write(UInt32(0x2), at: 12)
        write(UInt32(5), at: 16)
        write(UInt32(cursor - 32), at: 20)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImagePointerSlotsPageZeroBSS-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let executable = try MachOFile(url: url)
        let slots = ImagePointerSlots(image: .file(executable))
        // Slot 0x4010 targets __DATA's zero-fill BSS tail (must NOT map to __LINKEDIT 0x5200).
        #expect(slots.content(atOffset: 0x4010) == nil)
        // Slot 0x4018 targets file-backed __TEXT + 0x100 (maps cleanly to file offset 0x100).
        #expect(slots.content(atOffset: 0x4018) == .internalPointer(offset: 0x100, topByte: 0))

        // Also test a legacy LC_DYLD_INFO_ONLY binary where a rebased slot holds an address inside
        // __PAGEZERO (0x2000): makeAddressToOffsetMapper must ignore __PAGEZERO instead of mapping to __TEXT.
        var legacyBytes = [UInt8](repeating: 0, count: 0x6000)
        func writeLegacy<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { source in
                for (index, byte) in source.enumerated() {
                    legacyBytes[offset + index] = byte
                }
            }
        }
        func writeLegacyString(_ string: String, at offset: Int) {
            for (index, byte) in string.utf8.enumerated() {
                legacyBytes[offset + index] = byte
            }
        }
        func writeLegacySegment64(
            named name: String,
            at offset: Int,
            virtualMemoryAddress: UInt64,
            virtualMemorySize: UInt64,
            fileOffset: UInt64,
            fileSize: UInt64,
            protection: Int32,
            sections: [(name: String, address: UInt64, size: UInt64, offset: UInt32, flags: UInt32)] = []
        ) -> Int {
            let commandSize = 72 + sections.count * 80
            writeLegacy(UInt32(0x19), at: offset)
            writeLegacy(UInt32(commandSize), at: offset + 4)
            writeLegacyString(name, at: offset + 8)
            writeLegacy(virtualMemoryAddress, at: offset + 24)
            writeLegacy(virtualMemorySize, at: offset + 32)
            writeLegacy(fileOffset, at: offset + 40)
            writeLegacy(fileSize, at: offset + 48)
            writeLegacy(protection, at: offset + 56)
            writeLegacy(protection, at: offset + 60)
            writeLegacy(UInt32(sections.count), at: offset + 64)
            var sectionCursor = offset + 72
            for section in sections {
                writeLegacyString(section.name, at: sectionCursor)
                writeLegacyString(name, at: sectionCursor + 16)
                writeLegacy(section.address, at: sectionCursor + 32)
                writeLegacy(section.size, at: sectionCursor + 40)
                writeLegacy(section.offset, at: sectionCursor + 48)
                writeLegacy(UInt32(3), at: sectionCursor + 52)
                writeLegacy(section.flags, at: sectionCursor + 64)
                sectionCursor += 80
            }
            return commandSize
        }

        // Raw rebased pointer slots in __DATA (seg[2], fileoff 0x4000):
        //   0x4010 -> 0x2000 (inside __PAGEZERO!)
        //   0x4018 -> 0x1_0000_5200 (inside __DATA BSS tail!)
        //   0x4020 -> 0x1_0000_0100 (valid __TEXT file-backed address!)
        writeLegacy(UInt64(0x2000), at: 0x4010)
        writeLegacy(dataAddress + 0x1200, at: 0x4018)
        writeLegacy(textAddress + 0x100, at: 0x4020)
        // Rebase opcodes at 0x5000: SET_TYPE_IMM(1), SET_SEGMENT_AND_OFFSET_ULEB(2, 0x10), DO_REBASE_IMM_TIMES(3), DONE
        legacyBytes[0x5000] = 0x11
        legacyBytes[0x5001] = 0x22
        legacyBytes[0x5002] = 0x10
        legacyBytes[0x5003] = 0x53
        legacyBytes[0x5004] = 0x00

        var legacyCursor = 32
        legacyCursor += writeLegacySegment64(named: "__PAGEZERO", at: legacyCursor, virtualMemoryAddress: 0, virtualMemorySize: 0x1_0000_0000, fileOffset: 0, fileSize: 0, protection: 0)
        legacyCursor += writeLegacySegment64(named: "__TEXT", at: legacyCursor, virtualMemoryAddress: textAddress, virtualMemorySize: 0x4000, fileOffset: 0, fileSize: 0x4000, protection: 5)
        legacyCursor += writeLegacySegment64(named: "__DATA", at: legacyCursor, virtualMemoryAddress: dataAddress, virtualMemorySize: 0x4000, fileOffset: 0x4000, fileSize: 0x1000, protection: 3, sections: [
            ("__data", dataAddress, 0x100, 0x4000, 0x0),
        ])
        legacyCursor += writeLegacySegment64(named: "__LINKEDIT", at: legacyCursor, virtualMemoryAddress: linkEditAddress, virtualMemorySize: 0x1000, fileOffset: 0x5000, fileSize: 0x1000, protection: 1)
        writeLegacy(UInt32(0x8000_0022), at: legacyCursor) // LC_DYLD_INFO_ONLY
        writeLegacy(UInt32(48), at: legacyCursor + 4)
        writeLegacy(UInt32(0x5000), at: legacyCursor + 8)  // rebase_off
        writeLegacy(UInt32(5), at: legacyCursor + 12)      // rebase_size
        legacyCursor += 48

        writeLegacy(UInt32(0xFEED_FACF), at: 0)
        writeLegacy(UInt32(0x0100_000C), at: 4)
        writeLegacy(UInt32(0x0000_0000), at: 8)
        writeLegacy(UInt32(0x2), at: 12)
        writeLegacy(UInt32(5), at: 16)
        writeLegacy(UInt32(legacyCursor - 32), at: 20)

        let legacyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImagePointerSlotsLegacyPageZeroBSS-\(UUID().uuidString)")
        try Data(legacyBytes).write(to: legacyURL)
        defer { try? FileManager.default.removeItem(at: legacyURL) }

        let legacyExecutable = try MachOFile(url: legacyURL)
        let legacySlots = ImagePointerSlots(image: .file(legacyExecutable))
        #expect(legacySlots.content(atOffset: 0x4010) == nil)
        #expect(legacySlots.content(atOffset: 0x4018) == nil)
        #expect(legacySlots.content(atOffset: 0x4020) == .internalPointer(offset: 0x100, topByte: 0))
    }
}
