# Evolutions

- **项目类型**: library

| # | 标题 | 状态 |
|---|------|------|
| 0001 | [用 cached 视图承载 MachOKit fork 的性能改动](0001-cached-view.md) | Implemented |
| cross-repository（MachOSwiftSection 0075） | [包装类型读取器的识别](https://github.com/MxIris-Reverse-Engineering/MachOSwiftSection/blob/next/Documentations/Evolutions/0075-wrapped-reader-recognition.md)：由 MachOSwiftSection 维护唯一提案；本库提供 `MachOReaderWrapper`、`underlyingReader`，`asMachOImage` 看穿包装，新增 `asMachOFile`（1.3.0） | Implemented |
| 0002 | [把 MachOReading 与 MachOResolving 迁入本包](0002-move-reading-and-resolving-modules.md) | Implemented |
| 0003 | [把 MachOSwiftSection 剩余的 MachO 基础模块迁入本包，并拆出 C/C++ 符号索引](0003-move-macho-infrastructure-modules.md) | Implemented |
| cross-repository（MachOSwiftSection 0098） | [交叉引用的核心层与 ObjC 层迁出 MachOSwiftSection](https://github.com/MxIris-Reverse-Engineering/MachOSwiftSection/blob/next/Documentations/Evolutions/0098-move-cross-reference-layers.md)：由 MachOSwiftSection 维护唯一提案；本包新增 `ARM64InstructionDecoding`、`MachOAddressResolution`、`MachOCodeReferences` 三个模块（层间接口是 `@_spi(Internals)`，只给 MachOSwiftSection 用），2.0.0 | Implemented |
| 0004 | [符号语言的判断归各自的包：本包只认 C 与 C++，Swift 与 Objective-C 在加载时注册](0004-split-symbol-language.md) | Implemented |
| 0005 | [C++ 符号的结构化归类：按作用域整理一个镜像的 C++ 符号](0005-cplusplus-symbol-classification.md) | Implemented |
| 0006 | [从 RTTI 与 vtable 恢复 C++ 类：继承关系、虚函数表，以及沿基类给无名虚函数补名](0006-cplusplus-class-hierarchy.md) | Implemented |
| cross-repository（MachOSwiftSection 0101） | [MachO 系列库统一 Swift 6 语言模式并开启三项 upcoming feature](https://github.com/MxIris-Reverse-Engineering/MachOSwiftSection/blob/next/Documentations/Evolutions/0101-swift6-mode-and-upcoming-features.md)：由 MachOSwiftSection 维护唯一提案；本包的部分是每个 Swift target 开启 `ExistentialAny`、`MemberImportVisibility`、`InferIsolatedConformances`，并按 fix-it 补 import 与 `any` | Implemented |
| cross-repository（MachOSwiftSection 0104） | [测试支持的通用部分迁入本包：两个包共用 MachOFixtureSupport 与 MachOTestingSupport](https://github.com/MxIris-Reverse-Engineering/MachOSwiftSection/blob/next/Documentations/Evolutions/0104-shared-macho-testing-support.md)：由 MachOSwiftSection 维护唯一提案；本包新增两个测试支持 product，自己的测试改用它们（实现说明 [TestingSupport.md](../Internal/TestingSupport.md)） | Implemented |
| 0007 | [`Sources/` 按层分组：16 个 target 分进 Core、Reading、Images、Symbols、Analysis、Umbrellas、TestSupport](0007-group-sources-by-layer.md) | Implemented |
| 0008 | [C++ 签名里的类型位置，以及不带参数的外层函数](0008-cplusplus-signature-types.md) | Implemented |
| cross-repository（MachOSwiftSection 0113） | [交叉引用补漏：按 Swift 类型查询、GOT 槽地址、selector 引用与 ivar 读法](https://github.com/MxIris-Reverse-Engineering/MachOSwiftSection/blob/next/Documentations/Evolutions/0113-cross-reference-recall-gaps.md)：由 MachOSwiftSection 维护唯一提案；本包的部分是 `MachOCodeReferences` 的扫描在算出地址的那条指令上记引用槽与观察槽（寄存器带「已记过」的位，之后零位移的载入不重记），按需记录取函数地址，会话协议加 `leaveFunction()`（实现说明 [MachOCodeReferences.md](../Internal/MachOCodeReferences.md)） | Implemented |
| cross-repository（MachOSwiftSection 0118） | [函数清单与带注解的反汇编](https://github.com/MxIris-Reverse-Engineering/MachOSwiftSection/blob/7d720dfb8ce8cab1001799e3c911bd74311f8486/Documentations/Evolutions/0118-function-catalog-and-annotated-disassembly.md)：由 MachOSwiftSection 维护唯一提案；本包新增 `MachODisassembly`（用 swift-capstone 解码一个函数，给每条指令算出地址操作数及其落点，3.6.0），`MachOCodeReferences` 的最近符号不再跨节、正好命中符号起点的地址仍给名字（实现说明 [MachODisassembly.md](../Internal/MachODisassembly.md)） | Implemented |
| cross-repository（RuntimeViewer 0127） | [索引瘦身：ObjC 成员打印时才解析，Swift 符号索引紧凑存放](https://github.com/MxIris-Reverse-Engineering/RuntimeViewer/blob/next/Documentations/Evolutions/0127-index-memory-slimming.md)：由 RuntimeViewer 维护唯一提案；本包的部分是 `MachOSymbols` 冻结时把按偏移的行索引平铺成 `SymbolRowOffsetTable`（`SweptSymbolTable.rowsByOffset` 由 `rowOffsetTable` 取代），单行符号表（`SymbolTable(standaloneSymbol:)`）一次分配，`SymbolTable` 改为包着 `ManagedBuffer` 存储的 struct（[SymbolIndex.md](../Internal/SymbolIndex.md)）；收尾时发下一个次版本 | In Progress |
| 0009 | [Kernelcache 解析与无 RTTI C++ 类恢复（跨仓：MachOKit、MachOKitExtensions、MachOKernelCache）](0009-kernelcache-and-non-rtti-cplusplus-classes.md) | Implemented |
| 0010 | [节内 Chained Fixups、通用高半区掩码与跨段相对偏移解析（跨仓：MachOKit、MachOKitExtensions）](0010-section-chained-fixups-and-cross-segment-relative-offsets.md) | Implemented |
| 0011 | [读出真机 dyld shared cache 的本地符号名（跨仓：MachOKit、MachOKitExtensions、swift-disassembler、MachOSwiftSection、RuntimeViewer）](0011-device-cache-local-symbols.md) | In Progress |
| cross-repository（RuntimeViewer 0144） | [给内核 C++ 补上缺失的名字](https://github.com/MxIris-Reverse-Engineering/RuntimeViewer/blob/next/Documentations/Evolutions/0144-kernel-cplusplus-names.md)：由 RuntimeViewer 维护唯一提案；本包的部分是 `SupplementalSymbolProviderRegistry`（别的包给镜像补符号）、`CPlusPlusSupplementalVirtualTable.declaredFunctionNames` 与 `CPlusPlusVirtualFunction.isNameInferred`（推断出的方法名），以及基类命名越过没有虚表的基类，3.12.0（实现说明 [SymbolIndex.md](../Internal/SymbolIndex.md)、[CPlusPlusClasses.md](../Internal/CPlusPlusClasses.md)） | Implemented |
