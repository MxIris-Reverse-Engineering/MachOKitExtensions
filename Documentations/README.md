# Documentations

| 文档 | 说明 |
|------|------|
| [Evolutions/README.md](Evolutions/README.md) | 提案索引与状态表 |
| [Evolutions/0001-cached-view.md](Evolutions/0001-cached-view.md) | 把 MachOKit fork 的三处性能改动移到 MachOKitExtensions 的 cached 视图 |
| [Evolutions/0002-move-reading-and-resolving-modules.md](Evolutions/0002-move-reading-and-resolving-modules.md) | 把 MachOSwiftSection 的 MachOReading / MachOResolving 原名迁入本包，本包发 2.0.0 |
| [Evolutions/0003-move-macho-infrastructure-modules.md](Evolutions/0003-move-macho-infrastructure-modules.md) | 把 MachOSwiftSection 剩余的 MachO 基础模块迁入本包，`MachOSymbols` 拆出只收 C/C++/ObjC 名字的符号索引，随 2.0.0 落地 |
| [Evolutions/0004-split-symbol-language.md](Evolutions/0004-split-symbol-language.md) | `SymbolLanguage` 只认 C 与 C++，Swift 与 Objective-C 由各自的包在加载时注册；C/C++ 索引排除已注册语言并留边界，随 3.0.0 落地 |
| [Evolutions/0005-cplusplus-symbol-classification.md](Evolutions/0005-cplusplus-symbol-classification.md) | 新模块 `CPlusPlusSymbols` 引入 LLVM `ItaniumDemangle`，把 C++ 名字拆成归类字段，并按证据把一个镜像的 C++ 符号整理成作用域树；与拆分同日随 3.0.0 落地 |
| [Evolutions/0006-cplusplus-class-hierarchy.md](Evolutions/0006-cplusplus-class-hierarchy.md) | `CPlusPlusSymbols` 新增 `CPlusPlusClassIndexStore`：从 RTTI 与 vtable 恢复 C++ 类（含符号被剥离的类）、继承关系与虚函数表，沿主基类链（可跨镜像）给无名虚函数补名；随 3.1.0 落地 |
| [Evolutions/0007-group-sources-by-layer.md](Evolutions/0007-group-sources-by-layer.md) | `Sources/` 按层分组（随 3.2.0）：`Sources/` 按层分组，照 MachOSwiftSection 0055；每个 target 在清单里写明 `path`，product 与模块名不变 |
| [Evolutions/0008-cplusplus-signature-types.md](Evolutions/0008-cplusplus-signature-types.md) | `CPlusPlusSymbolName` 新增 `parameterTypeReferences`、`returnTypeReferences`：签名文本里每个命名类型的路径与范围，打印时从 AST 节点记下；不带参数的外层（ObjC 方法）也是函数作用域；随 3.3.0 落地 |
| [Evolutions/0009-kernelcache-and-non-rtti-cplusplus-classes.md](Evolutions/0009-kernelcache-and-non-rtti-cplusplus-classes.md) | 跨仓提案（随 3.9.0 落地）：`MachOKit` 高位地址与 `MH_FILESET`、`MachOKitExtensions` 通用适配与 `CPlusPlusClassProviderRegistry` 扩展点、新建私有包 `MachOKernelCache` 承担 IMG4/LZFSE/LZSS 解包与 IOKit `OSMetaClass` / 内核虚表恢复 |
| [Evolutions/0010-section-chained-fixups-and-cross-segment-relative-offsets.md](Evolutions/0010-section-chained-fixups-and-cross-segment-relative-offsets.md) | 跨仓提案（随 3.10.0 落地）：`MachOKit` 节内 `(__TEXT, __chain_fixups)` 回退与 22-bit 等通用高半区掩码、`MachOKitExtensions` 的 `MachOContext` 跨 BSS 空洞相对偏移换算与 `MachORepresentableWithCache` 掩码同步 |
| [Evolutions/0011-device-cache-local-symbols.md](Evolutions/0011-device-cache-local-symbols.md) | 跨仓提案（本库部分随 3.11.0 落地，下游两仓待落地）：读 iOS、watchOS 等真机缓存时，从 `.symbols` 文件（iOS 14 及更早从主文件）取回被抹成 `<redacted>` 的本地符号名，C++、Swift 索引与 swift-disassembler 共用一处查找 |
| [Internal/ReadingContextAbstraction.md](Internal/ReadingContextAbstraction.md) | 实现说明：读取层（`ReadingContext`、`Resolvable`）两个模块各管什么、读文件为何直接用 MachOKit 的映射、本进程地址掩码、缓存范围、怎样看穿包装类型读取器 |
| [Internal/SymbolIndex.md](Internal/SymbolIndex.md) | 实现说明：符号表、按 routing 分表的采集、`SymbolLanguage` 与别的包在加载时注册语言、C/C++ 符号索引与已注册语言的边界；零拷贝名字何时可用、同名多处定义怎么登记 |
| [Internal/CPlusPlusSymbols.md](Internal/CPlusPlusSymbols.md) | 实现说明：引入的 LLVM `ItaniumDemangle` 与更新方法、C 接口与 AST 遍历、特殊名字归位、按证据定作用域种类、查询时重新解析；JavaScriptCore 上的规模与耗时 |
| [Internal/CPlusPlusClasses.md](Internal/CPlusPlusClasses.md) | 实现说明：从 RTTI 与 vtable 恢复 C++ 类——读指针的三条路、找 typeinfo 与 vtable、分组与副表归属、沿基类补名、跨镜像定位、已知局限与普查数字 |
| [Internal/TestingSupport.md](Internal/TestingSupport.md) | 实现说明：两个测试支持 product——`MachOFixtureSupport`（不依赖 Testing）与 `MachOTestingSupport`——的契约（只链接到测试 target、锚点由调用方传、本机 cache 共用）、选 slice 的规则、跨读取器基类与比较读取器无关的值、现编小库、按镜像互斥 |
| [Internal/SharedCache.md](Internal/SharedCache.md) | 实现说明：按镜像共享的缓存（`SharedCache`）、键与驱逐登记 |
| [Internal/DependencyResolution.md](Internal/DependencyResolution.md) | 实现说明：依赖闭包、搜索路径与定位器 |
| [Internal/MachOCodeReferences.md](Internal/MachOCodeReferences.md) | 实现说明：交叉引用与语言无关的核心层——镜像集、函数表、指令扫描、识别器扩展点；接口只开 `Internals` SPI 给 MachOSwiftSection 与 MachOObjCSection，进程内部分只在 Darwin 上有 |
| [Internal/MachOAddressResolution.md](Internal/MachOAddressResolution.md) | 实现说明：离线读出一次调用落到哪——地址空间、跳板链、指针槽、cache 镜像定位，以及地址口径与槽的解码契约 |
| [Internal/ARM64InstructionDecoding.md](Internal/ARM64InstructionDecoding.md) | 实现说明：分析要读的几种 A64 编码与跳板形状的手写解码器，为什么不用 Capstone、测试为什么留在 MachOSwiftSection |
| [Internal/MachODisassembly.md](Internal/MachODisassembly.md) | 实现说明：用 Capstone 解码一个函数（Apple 专有指令、`.long` 的三种来源）、每条指令的地址操作数及其角色、为什么从扫描器复制分支规则、落点先本镜像后全集、`slotSectionNames`；与语言无关，接口只开 `@_spi(Internals)` 给 MachOSwiftSection |
| [Internal/ReviewAdjudications.md](Internal/ReviewAdjudications.md) | 已裁决清单：审查与体检里判为不修、误报、有意设计的发现，理由与重新判断的条件 |
| [Reviews/CodebaseAudits/README.md](Reviews/CodebaseAudits/README.md) | 代码库体检账本：模块表、规则检查式与各轮计数、运行记录（各轮报告由它索引） |
