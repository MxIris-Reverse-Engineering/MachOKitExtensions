# 代码库体检 2026-12-04

- **分支与提交**: `main` @ `5282f82`（工作树干净）
- **范围**: 首次体检。改动集取近 30 天（基线 `e32821b`，2026-10-26）：除 `Sources/Core/MachOKitExtensions` 的大部分文件外，其余 15 个模块都是这段时间从 MachOSwiftSection 迁入或新写的，所以改动集覆盖了全部 16 个模块（自有源码约 17,800 行），本轮不另轮转；全仓机械扫描。`Tests/` 只在冗余角度看过一次。
- **流程**: 5 个 finder（读取与 Core、分析层、符号层与测试支持各一个找严重 bug，结构、冗余各一个）+ 3 个复核 agent，补漏与横向排查由主线程做（子 agent 预算用完）。
- **降级**:
  - 本机没有 `jscpd` / `pmd`，重复全靠人工判断；仓库没有 `.swiftlint.yml`，没跑 lint。
  - 第 1 步的「注释掉的代码」检查式写得太窄，漏了 `Numeric+.swift`，由冗余 finder 补上；账本里已换成新的检查式 R8。
  - 同级目录的 `MachOKit/` 检出落后于 `Package.resolved` 锁定的 0.55.102（`af92491`）4 个提交。finder 照这份旧检出推出的 3 条 MachOKit 惰性字段竞态，复核时对照 `af92491` 全部驳倒。以后的轮次读 MachOKit 一律按锁定的修订读（`git -C ../MachOKit show <修订>:<路径>`）。
- **对照已裁决清单**: 本仓库还没有自己的已裁决清单。迁入代码沿用 MachOSwiftSection 已裁决清单（`next` 分支 `Documentations/Internal/ReviewAdjudications.md`）里的相关条目：A4、A53、A63、A64、A65、A66、A68 理由仍成立，跳过；A82（单字母泛型参数暂不清理）覆盖迁入前的存量，本轮只计数；A50 的暂缓理由已不成立，重新报告（见严重 bug 第 9 条）。

## 总评

迁入的代码整体干净：读取层、按镜像缓存、测试支持的并发设计都经得起复核，迁移前的旧裁决（零拷贝名字的卸载前提 A4）在新的 C/C++ 索引下仍然守住了。最该先处理的是第 1 条：交叉引用的函数表与 MachOSwiftSection 的附件互相强引用，RuntimeViewer 每次按预算淘汰镜像都会漏掉整张表，正常使用就会触发。其余 15 条严重 bug 都要构造或损坏过的输入才触发，但库在宿主进程里读不可信的二进制，trap 和卡死会带走宿主；其中第 2 条只要一个 20 字节、语法合法的 C++ 名字，代价最低、最该先修。结构上的主要问题是符号层反向依赖分析层，以及约 400 行没有调用方的读取与 Core 代码。

## 严重 bug

### 1. 函数表的附件强引用回表，被释放的函数表永不回收

- **位置**: `Sources/Analysis/MachOCodeReferences/Scanning/ImageFunctionTable.swift:72`、`:291-296`（附件只写入、从不清除）；`Sources/Analysis/MachOCodeReferences/Images/CodeImageSet.swift:426`（`releaseFunctionTables` 只把表从字典里拿掉）。形成环的另一半在 MachOSwiftSection `next` 的 `Sources/Analysis/CrossReferenceAnalysis/Scanning/SwiftMetadataNames.swift:29`（`private let table: ImageFunctionTable`）。
- **判定**: CONFIRMED
- **失败场景**: 交叉引用查询给 Swift 函数起名时，`SwiftMetadataNames.of(table)` 把附件挂到表上：表经 `attachments` 强持有附件，附件又强持有表。RuntimeViewer 的 `CrossReferenceSession` 按预算调 `releaseImageData` 淘汰镜像后，表与附件都不析构；下一次查询重建新表，每轮漏掉一整张函数表连同名字表，内存只涨不落。
- **能复现吗**: 能。读码确认引用环与 RuntimeViewer 的淘汰调用（`CrossReferenceSession.swift:224`、`:244`）；每张表多大没有实测。测试做法：建表、取附件、释放后用 `weak` 引用断言表已析构。
- **新的还是旧的**: 新的。附件机制随 `6cba7d3`（2026-11-19，把交叉引用核心层从 MachOSwiftSection 搬进来）进入本包，最早出自 MachOSwiftSection `7c18fbb4`（同日，把交叉引用拆成核心层、ObjC 层与 Swift 层）。`main` 上有。
- **值不值得修**: 修。长时间浏览、反复淘汰镜像的 RuntimeViewer 用户都会踩到，后果是内存持续上涨，正好抵消淘汰机制本身。修法：MachOSwiftSection 的 `SwiftMetadataNames` 不存表、在方法里接收它（MachOObjCSection 的三个附件就是这样写的）；本包在 `ImageFunctionTableAttachment` 的文档里写明附件不得强引用表，或在表被释放时清空附件。
- **以前修过吗**: 没有。本包的 `ExportedFunctionNames` 与 MachOObjCSection 的附件都不存表，只有 Swift 层这一份存了。
- **同类实例**: 本包内没有别的附件存表。

### 只在构造或畸形的输入上触发（2–9）

下面各条都要构造或损坏过的输入，正常编译器产不出来。库在宿主进程（RuntimeViewer）里读不可信的二进制，trap 与卡死会带走宿主；MachOSwiftSection 两轮体检里同类的畸形二进制问题，用户都批准修了。建议修，优先级低于第 1 条；第 2 条输入最容易出现，排在最前。

#### 2. 一个 20 字节的 C++ 名字让类型遍历指数爆炸，建索引卡死

- **位置**: `Sources/Symbols/CPlusPlusDemangling/CPlusPlusDemangling.cpp:620-644`（`forEachNamedType`）
- **判定**: CONFIRMED
- **失败场景**: 符号表里有 `__ZcvT_IPFS_S_S_EEv`。`S_` 引用转换运算符的前向模板引用，解析后它指回外层的函数指针类型，AST 成环；遍历只有深度上限 64、没有访问集，每 3 层分 3 叉，约 3^21 次。`CPlusPlusSymbolIndexStore` 建索引时每个名字都经 `analyze` 走到这里，于是卡死。
- **能复现吗**: 复核者按 LLVM 解析器的逻辑（`resolveForwardTemplateRefs`）推出了这个输入，没有运行。测试做法：对这个名字调用 parse，加时限。
- **新的还是旧的**: 新的。`541972d`（2026-11-21，定位签名里的命名类型，提案 0008）。
- **值不值得修**: 修。名字很短、语法合法，任何二进制都能带上。修法：遍历时记下访问过的节点，或跟进 `ForwardTemplateReference` 时不再展开。
- **以前修过吗**: 部分。`:144-146` 的注释写明「前向模板引用会让 AST 成环」，深度上限 64 就是为此加的，但没考虑分叉带来的指数增长。
- **同类实例**: 无。同文件另外两个递归（`isNamedType`、`baseNameText`）是线性的。

#### 3. 深嵌套的 C++ 名字让 `appendPath` 递归栈溢出

- **位置**: `Sources/Symbols/CPlusPlusDemangling/CPlusPlusDemangling.cpp:416-421`
- **判定**: CONFIRMED
- **失败场景**: `__ZN` + `1a` × 数万 + `E`，几十 KB。LLVM 的 `parseNestedName` 迭代解析成一条左深的 `NestedName` 链，`appendPath` 每层递归一次，栈帧里还有两个 `CachedText`，于是栈溢出崩溃。`SymbolTable.swift:147` 的 4 MB 名字上限挡不住，8 MB 的主线程栈也不够。
- **能复现吗**: 读码确认解析是迭代、包装层是递归；没有运行。
- **新的还是旧的**: 新的。`7035d6d`（2026-11-19，引入 LLVM demangler 与 C 接口）。
- **值不值得修**: 修，优先级低于第 2 条（要几十 KB 的名字）。修法：沿 `Qual` 迭代收集再倒序追加，或设深度上限。
- **以前修过吗**: 没有。
- **同类实例**: LLVM 自己的 `Node::print` 打印同一条链也是递归，`printedText` 会调它；那是 vendored 代码（未复核）。

#### 4. 自引用的 vmi typeinfo 让基类子对象指数展开

- **位置**: `Sources/Symbols/CPlusPlusSymbols/CPlusPlusClassIndexStore.swift:454-470`（`subobjects`）
- **判定**: CONFIRMED
- **失败场景**: vmi typeinfo（有多个或虚基类的类的 RTTI 对象）的基类引用读成 `.local(offset:)` 并指回自己，`locate` 原样返回同一镜像；`subobjects` 只限深度 16、不去重。4 个自引用的基类就要展开约 4^16 ≈ 43 亿项，`virtualTables(of:)`（`:132`）卡死。
- **能复现吗**: 读码确认；没有构造二进制。
- **新的还是旧的**: 新的。`c66a3f1`（2026-11-20，从 RTTI 读 C++ 类，提案 0006）。
- **值不值得修**: 修。记下正在展开的（镜像、typeinfo）对，遇到环就跳过。
- **以前修过吗**: 没有。`TypeInfoScanner.swift:86` 只限了单层的基类数（1024）。

#### 5. 带环的导出树让改名再导出索引无界增长

- **位置**: `Sources/Analysis/MachOCodeReferences/Scanning/RenamedReexportIndex.swift:85-115`
- **判定**: CONFIRMED
- **失败场景**: 独立文件的导出树里，一个节点有 255 个子节点、都指回自己。`remainingNodes = size` 只限制弹出次数、不限制压入，`pending` 最多堆到 255 × 导出树字节数，`name` 每深一层变长一截，最终卡死并耗尽内存。
- **能复现吗**: 读码确认；没有构造二进制。
- **新的还是旧的**: 新的。`6cba7d3`（2026-11-19 搬入）。
- **值不值得修**: 修。按节点偏移记访问集，或把压入数也计进预算。
- **以前修过吗**: 修过同一函数的另一处：MachOSwiftSection `08717a48`（2026-11-16 体检第 7 条）修了终端大小越界时 `cursor + Int.max` 的溢出，没处理环。

#### 6. 桩节的大小不设上限，建函数表时卡死

- **位置**: `Sources/Analysis/MachOCodeReferences/Scanning/ImageFunctionTable.swift:112`
- **判定**: CONFIRMED
- **失败场景**: 畸形文件的 `symbol_stubs` 节 `size = 2^40`、`reserved2 = 4`：循环 2^38 次，每次往 `symbolStubs` 插一项，卡死并耗尽内存。
- **能复现吗**: 读码确认。
- **新的还是旧的**: 新的。`6cba7d3`（2026-11-19 搬入）。
- **值不值得修**: 修。用节所在段的文件范围或间接符号表的长度给循环封顶。
- **以前修过吗**: 没有。

#### 7. 符号名下标不对照字符串表大小，文件模式读到映射之外

- **位置**: `Sources/Analysis/MachOCodeReferences/Images/CodeImage.swift:214`（`name(ofSymbolAt:)`）
- **判定**: CONFIRMED
- **失败场景**: 文件模式打开一个 `n_strx = 0xFFFFFFF0` 的 `__text` 符号：`strings.advanced(by:)` 越出映射，`ImageFunctionTable.swift:174` 的 `strcmp` 读未映射内存，SIGSEGV。
- **能复现吗**: 读码确认；`:181` 只用 `strsize` 定了表的大小，取名时没用它。
- **新的还是旧的**: 新的。`6cba7d3`（2026-11-19 搬入）。
- **值不值得修**: 修。`name(ofSymbolAt:)` 检查 `n_strx < strsize`，超出返回 `nil`。
- **以前修过吗**: 符号索引的采集路径修过同类问题（MachOSwiftSection PR #103 review M3，`00d81c69`：符号名的几何超出预算时跳过而不是 trap），这个模块的读法没跟上。
- **同类实例**: 经 `name(ofSymbolAt:)` 取名的 `CodeImageSet+Linkage.swift:92`、`CodeImageSet+SymbolLookup.swift:25`、`CodeImageSet.swift:292`、`AddressPlace.swift:181`、`ImageFunctionTable.swift:130`，修在 `name(ofSymbolAt:)` 一处即可覆盖。

#### 8. 进程内扫描 `__text` 以下的函数起点前不查映射，宿主进程崩溃

- **位置**: `Sources/Analysis/MachOCodeReferences/Scanning/ImageFunctionTable.swift:280`
- **判定**: CONFIRMED（需要畸形的符号表）
- **失败场景**: 被查看进程里一个缓存外的可执行文件，带一个 `n_sect` 指向 `__text`、`n_value` 落在 `__PAGEZERO` 的符号。dyld 不校验 nlist，这个地址进入函数起点；`ReferenceScanner.swift:148` 经 `instructionPointer` 走到 `:280` 的 `memory.typedPointer`，前面没有 `isMapped`，`InProcessCrossReferenceMemory` 直接把地址转成指针，读未映射内存，进程内分析所在的进程崩溃。正常镜像里比 `__text` 低的起点（如 `__mh_execute_header`）都在已映射的 `__TEXT` 里。
- **能复现吗**: 读码确认。
- **新的还是旧的**: 新的。`6cba7d3`（2026-11-19 搬入）。
- **值不值得修**: 修。读前查 `isMapped`，与 `ReferenceScanner.swift:679` 的做法一致。
- **以前修过吗**: 相关：MachOSwiftSection `1c4aed59`（2026-11-20）记录了拆层时为读 `__text` 以下的函数修过同一根因，但只覆盖了已映射的情形。
- **同类实例**（未复核）: `ReferenceScanner.swift:549` 的 `images.memory.pointer(at: runtimeSlot)`、`AddressPlace.swift:157` 的 `memory.pointer(at: structure &+ 16)`；另见待确认第 11 条。

#### 9. 二进制给出的几何与偏移未经检查就做会 trap 的算术（8 处）

同一机制：值来自二进制（段与节的地址、大小、文件偏移，fixup 的偏移，相对指针），没先判正负或溢出就用会 trap 的 `+`、`Int(_:)`、`numericCast` 或建 `Range`。后果都是读取或建索引时 trap，而不是抛错或跳过。

| 位置 | 触发输入 | 引入 |
|------|---------|------|
| `Sources/Analysis/MachOCodeReferences/Images/CodeImageSet.swift:196-207`（`&+` 回绕后 `Range` 上界小于下界）、`:164,246-255`（`+` 溢出） | 段或缓存映射的 `vmaddr + vmsize` 超过 2^64 | `6cba7d3`，2026-11-19 搬入 |
| `Sources/Analysis/MachOCodeReferences/Memory/FileCrossReferenceMemory.swift:126-127,163` | 映射或段的 `fileoff` / `size` ≥ 2^63，`Int(_:)` 在 `guard fileOffset >= 0` 之前 trap | `6cba7d3` |
| `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/ImagePointerSlots.swift:317,326` | 没有 chained fixups 的独立文件，rebase / bind opcode 累加出 ≥ 2^63 的段偏移（MachOKit 用 `&+=` 累加） | `c66a3f1`，2026-11-20 |
| `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/ImagePointerSlots.swift:81` | 节地址接近 `Int.max`、又不在任何段里，`start + section.size` 溢出 | `c66a3f1` |
| `Sources/Symbols/MachOSymbols/SymbolValueOffsetConverter.swift:69` | 段的 fileoff 接近 `Int.max` 且段内有符号 | `8731622`，2026-11-18 |
| `Sources/Core/MachOKitExtensions/MachOFile+.swift:61,109,150,306`（`numericCast(fileOffset)`） | 畸形相对指针算出负地址，经 `Pointer.resolve`、`SymbolOrElementPointer.resolve`、`SymbolOrElement.boundSymbol` 先进 `resolveRebase` / `resolveBind`，绕过读取层会抛错的守卫 | `fde952e`，2026-08-10（旧） |
| `Sources/Reading/MachOReading/Readable/MachOFile+Readable.swift:149` | cache 镜像上的负偏移，`offset.cast()` 在 `:154` 的 `position >= 0` 守卫之前 | `1d97fe0`，2026-11-11 搬入 |
| `Sources/Core/MachOKitExtensions/MachORepresentableWithCache.swift:159-168`（`address(forOffset:)`） | 负 offset：指向镜像起点之前的相对指针算出的实现 offset，经 `addressString(forOffset:)`、`Symbol.addressString` 到达 | `fde952e`，2026-08-10（旧） |

- **判定**: 8 处都是 CONFIRMED（只在畸形二进制上触发）。
- **能复现吗**: 每处都有读码确认的触发输入；没有运行。
- **新的还是旧的**: 6 处新、2 处旧（见上表），都在 `main` 上。
- **值不值得修**: 修，优先级低于第 1、2 条。建议一次统一处理：读取层与 Core 先判 `>= 0` 再转换，地址相加用 `addingReportingOverflow`，算不出就抛错或跳过；`MachOFile+Readable.swift:149` 只需把守卫挪到转换之前。
- **以前修过吗**: `address(forOffset:)` 就是 MachOSwiftSection 已裁决清单的 A50：2026-09-26 以「根在另一个包、只有畸形二进制会触发」裁为暂不修，约定随本包下一个版本修；之后本包发了 1.3.x 到 3.4.0 多个版本都没带上，而这段代码和它在本包的调用方（`Symbol.addressString`）现在都在本仓库，「根在另一个包」已不成立。复核顺带确认：macOS 27 libswiftCore 的绝对符号 `__swiftImmortalRefCount`（`n_value` 第 63 位置位）会作为负偏移的行进入 `SymbolIndexStore`，但目前没有调用方对 C 符号行求地址，真实二进制仍触发不到。同类的导出树溢出在 MachOSwiftSection `08717a48` 修过。
- **同类实例**（未复核）: `Sources/Core/MachOKitExtensions/Cached/DyldCacheSubCacheTable.swift:132`（`address - mappedRange.address + mappedRange.fileOffset`）、`Cached/MachOCached+ChainedFixups.swift:43,57,68`（`Int(offset)`）、`Sources/Reading/MachOPointers/Protocol/RelativePointerProtocol.swift:23`（`Int(offset) + Int(relativeOffset)`）、`CodeImageSet.swift:108`。复核已确认同机制的还有 `ImageFunctionTable.swift:100,157,226-227`、`FileCrossReferenceMemory.swift:132,167`、`Symbolication/AddressPlace.swift:57-58`。

### 待确认（PLAUSIBLE，后果是崩溃）

#### 10. cache 镜像上 rebase 目标减区域起点可能下溢

- **位置**: `Sources/Core/MachOKitExtensions/MachOFile+.swift:69`（`resolved - cache.mainCacheHeader.sharedRegionStart`）
- **判定**: PLAUSIBLE
- **失败场景**: 映射没有 slide info 时，MachOKit 的 `_resolveRebase` 把槽里的原始 8 字节返回，值可能小于 `sharedRegionStart`，UInt64 减法下溢 trap。MachOKit 的 v1 分支为此专门用了 `subtractingReportingOverflow`。
- **还缺什么证据**: 一个落在 `__TEXT` / `__LINKEDIT` 映射里、值小于 `sharedRegionStart` 的槽被 `Pointer.resolve` 读到。真实 cache 的指针槽都在带 slide 的映射里；本包按任意槽查 rebase 的 `SlotResolver` 只服务独立文件。
- **新的还是旧的**: 旧的，`fde952e`（2026-08-10）。
- **值不值得修**: 待确认；修法一行，可随第 9 条一起做。
- **以前修过吗**: 没有。

#### 11. 进程内符号化跟 GOT 桩时不查槽是否已映射

- **位置**: `Sources/Analysis/MachOCodeReferences/Symbolication/AddressPlace.swift:130`（`placeOutsideEveryImage` 的 `.slotLoad`）
- **判定**: PLAUSIBLE
- **失败场景**: 进程内符号化一个落在镜像之间的可执行地址，那里的字节恰好解码成 `adrp; ldr; br` 的桩形状、槽地址未映射，`memory.pointer(at: slot)` 读野指针崩溃。`ReferenceScanner.swift:679` 的同一步先查了 `isMapped`，两处不一致。
- **还缺什么证据**: 缓存的可执行映射里、镜像之间的空隙中确有这种字节。
- **新的还是旧的**: 新的，`6cba7d3`（2026-11-19 搬入）。
- **值不值得修**: 建议修：一行 `isMapped`，与扫描路径对齐。
- **以前修过吗**: MachOSwiftSection `bc69eaf7`（2026-11-29 体检第 11 条）在 Swift 层修过「读协议引用的名字前确认已映射」，这一层没有跟上。

## 规则

仓库没有 `CLAUDE.md` / `AGENTS.md`，规则来自用户全局指令与项目记忆：G1 不许缩写（含泛型参数）、G2 日志用 FrameworkToolbox 宏、G3 锁用 `OSToolbox.Mutex` 且尽量不写 `@unchecked Sendable` / `nonisolated(unsafe)`、G4 尽量用 Swift 新特性、G5 文档与代码同批落地。检查式见账本。

### 新增违规（近 30 天）

机械检查式命中的新增行：R1 12 处（`Sources/Reading/MachOPointers` 11 处 `resolveAny<T…>` 一类、`RequiredNonOptional.swift:8`），R3 4 处与 R5 6 处（都在 `Sources/TestSupport/MachOFixtureSupport/ProcessMemory.swift`），R7 23 处，R4 1 处（测试）。MachOPointers 那 11 处是迁入的存量，MachOSwiftSection 的 A82 曾把它们列为「暂不清理」。逐条列出的是判断类违反：

| 规则 | 位置 | 说明 |
|------|------|------|
| G3 | `Sources/Analysis/MachOCodeReferences/Scanning/ExportedFunctionNames.swift:13` | 只有两个 `let`（`[UInt64: [String]]`、`Int`），本就能通过 `Sendable` 检查，`@unchecked` 多余 |
| G3 | `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/IndexedImage.swift:7` | 两个 case 的类型已带 retroactive `Sendable`（`MachORepresentableWithCache.swift:64`、`:131`），可写普通 `Sendable` |
| G3 | `Sources/Analysis/MachOCodeReferences/Images/CodeImageSet.swift:478`、`:521` | `withLockUnchecked` 的理由是 `Linkage` / `RenamedReexportIndex` 没声明 `Sendable`，可它们和 `RenamedReexport` 只含 Int / String 字典，声明 `Sendable` 后可改用 `withLock` |
| G3 | `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/ImagePointerSlots.swift:15` | `@unchecked Sendable` 没写理由，并有不加锁的 `var decodedCacheDataSlots`（`:220`）；实例只在 `Storage.init` 里局部使用，眼下不构成竞态 |

G5：实现说明（`Documentations/Internal/*.md`）里的类型、函数名逐个核对过，没有与代码明显不符的。

### 存量计数

首次体检，没有上轮数字。命中多数来自迁入的代码。

| 规则 | 模块 | 本轮 | 上轮 | 变化 |
|------|------|------|------|------|
| R1 单 / 双字母泛型参数 | `MachOKitExtensions` | 15 | — | — |
| R1 | `MachOPointers` | 11 | — | — |
| R3 常见缩写 | `MachOKitExtensions` | 1（另有判断类：`MachORepresentableWithCache+.swift:62` 的参数 `of ptr:`，2026-08-10） | — | — |
| R3 | `MachOFixtureSupport` | 4 | — | — |
| R4 `ID` 结尾 | `Tests/CPlusPlusSymbolsTests` | 1 | — | — |
| R5 `print` | `MachOFixtureSupport` | 6 | — | — |
| R5 | `Tests/`（三个测试 target） | 16 | — | — |
| R7 `@unchecked Sendable` / `nonisolated(unsafe)` | `MachOCodeReferences` 9、`MachOKitExtensions` 4、`MachOCaches` 2、`CPlusPlusSymbols` 2、其余四个模块各 1、`Tests/` 4 | 25 | — | — |
| R8 注释掉的代码 | `MachOKitExtensions` | 16 | — | — |

R2、R6 为 0。

## 代码异味与层次

### 1. 符号层反向依赖分析层

- **位置**: `Package.swift:334`：`CPlusPlusSymbols`（`Sources/Symbols/`）依赖 `MachOAddressResolution`（`Sources/Analysis/`），只为用 `CacheImageLocator` 与 `ImageAddressSpace`（`BaseClassLocator.swift:5`、`RuntimeLibraryMarkers.swift`、`CPlusPlusClassIndexStore.swift`）。
- **问题与代价**: 提案 0007（`Sources/` 按层分组）规定「每组只依赖排在它前面的组」，README 的 Layout 里 `Symbols` 排在 `Analysis` 前面，又没写这条例外。分析层的调整会连带 C++ 类索引；没有成环。
- **更简单的形状**: 把 `CacheImageLocator` / `ImageAddressSpace` 下沉到 `Images` 组（如 `MachODependencies`），或把 `MachOAddressResolution` 整个移到 `Images` 组。
- **四问**: 复核确认；随 `c66a3f1`（2026-11-20，C++ 类索引）引入，同日的分层提案没处理它；是否值得修取决于是否要守 0007 的规则；没有刻意保留的记录。

### 2. C++ 类索引的构建函数过长，定位器与符号 store 各有两套

- **位置**: `Sources/Symbols/CPlusPlusSymbols/CPlusPlusClassIndexStore.swift:194-310`（`Storage.init`，约 117 行）；`:197` 另建 `BaseClassLocator(dependencySearchPaths: [])`，绕开 store 自己的 `locators`（`:52`）；`RuntimeTypeInformation/BaseClassLocator.swift:190` 写死 `CPlusPlusSymbolIndexStore.shared`，绕开 `init(symbolStore:)`（`:55`、`:369`）注入的 store。
- **代价**: 一个函数里自建定位器、扫 typeinfo 与 vtable、逐条 demangle、解析基类、建三张索引，改哪一步都要通读；每建一个 cache 镜像的索引至少把整个 cache 的 `imageInfos`（macOS 27 约 3,500 个）扫两遍，不跨镜像共享（耗时没有实测）；注入的符号 store 只有测试用，影响限于测试。
- **更简单的形状**: 定位器与符号 store 从 store 传进 `Storage`；拆成 `makeRecords(...)` 与 `makeIndices(records:)` 两个静态函数；`CacheImageLocator` 按 cache 共享。
- **四问**: 复核确认（扫描次数从「三遍」更正为「至少两遍」）；`c66a3f1`（2026-11-20）引入；建议在下次改 C++ 类索引时一起做；没有刻意保留的记录。

### 3. `ImageFunctionTable.init` 一个函数做五件事

- **位置**: `Sources/Analysis/MachOCodeReferences/Scanning/ImageFunctionTable.swift:76-232`（157 行）
- **代价**: 依次解码桩、收集段、收集 `__text` 符号、合并函数起点、收集 data-in-code，最深嵌套 5 层、局部变量十几个；严重 bug 第 6 条的封顶就要改在这里。
- **更简单的形状**: 每一步写成返回值元组的私有静态函数（如 `symbolStubs(of:linkEdit:memory:slide:)`、`mergedStarts(...)`）。
- **四问**: 复核确认；`6cba7d3` 搬入；见「建议不修」。

### 4. `ReferenceScanner` 状态与分派混在一个大 struct 里

- **位置**: `Sources/Analysis/MachOCodeReferences/Scanning/ReferenceScanner.swift:21-130`、`:142-257`
- **代价**: 约 24 个存储属性混着分支状态跟踪（`pendingTargets`、`pendingSnapshots`、`loopHeaders` 等）、四张缓存表与配置开关；`scanFunction` 115 行、二十多个 if / else-if 分支，`ScanSite(` 构造 11 次。已裁决的 A66、A68 的修法都要改分支跟踪。
- **更简单的形状**: 抽出 `BranchStateTracker`（`carry` / `enter` / `findLoopHeaders`），`ScanSite` 按种类由一个辅助函数生成。
- **四问**: 复核确认；`6cba7d3` 搬入；见「建议不修」。

### 5. `MachOFile` 能否跨线程共享，三处说法相反

- **位置**: `Sources/Images/MachODependencies/DyldCacheImageDirectory.swift:16-21` 说 `MachOFile`「不加锁地惰性填充一些状态」、从不交给两个 locator；`SharedMachOFileOpenings.swift:16-18` 说 0.55.101 起可以安全共享；`Sources/Core/MachOKitExtensions/MachORepresentableWithCache.swift:64` 给它加了 `@unchecked @retroactive Sendable`；`CacheImageLocator.swift:67-78` 实际跨线程共享它。
- **代价**: MachOKit 0.55.102 的 `MachOFile` 已用加锁的 `memoizedFullCache` / `memoizedCache`，`DyldCacheImageDirectory` 的注释过时。读者照它判断并发安全会得出相反结论——本轮 finder 就被这类过时信息带偏了三条。
- **更简单的形状**: 改掉 `DyldCacheImageDirectory` 的注释，并在 `MachORepresentableWithCache.swift:64` 写明 `@unchecked` 成立所依赖的 MachOKit 版本。
- **四问**: 复核确认；注释随 `75b150c`（2026-11-18）搬入，MachOKit 修复晚于它写成的时间；改注释成本很低，建议修；没有刻意保留。

## 重复代码

### 1. 两份同形的弱引用登记表

- **位置**: `Sources/Images/MachODependencies/SharedMachOFileOpenings.swift:68`、`SharedDyldCacheOpenings.swift:36`
- **重复了什么**: 全局锁加 `[Key: Slot]`、每个槽一把 `Mutex<WeakBox>`，槽位只增不减。另有两份形状相近但行为不同的：`DyldCacheImageDirectory.swift:131`（强引用）与 `Cached/DyldCacheSubCacheTable.swift:150`（锁外构建、会清理已释放的条目），两个 `CacheIdentity` 一个解析符号链接、一个不解析，不能直接合并。
- **该合并到哪里**: `MachODependencies` 里一个泛型弱引用登记表，清理做法照 `DyldCacheSubCacheTable` 的。
- **四问**: 复核确认两份同形（「四份」更正为两份）；`75b150c`（2026-11-18）搬入；MachOSwiftSection 2026-11-16 体检报过（当时三份），没处理，搬入后又多了一份不同形的；改并发策略要改两处，建议合并。

### 2. `MachOImage` 与裸指针的读取实现几乎逐行相同

- **位置**: `Sources/Reading/MachOReading/Readable/MachOImage+Readable.swift:5` 起约 45 行，与 `UnsafeRawPointer+Readable.swift:26-62`
- **重复了什么**: 读元素、读多个元素、读 wrapper、读字符串，只差 wrapper 的 offset 起算点。
- **该合并到哪里**: `MachOImage` 用 `ptr + offset` 调 `UnsafeRawPointer` 的实现，起算点作为参数。
- **四问**: 复核确认合并不改行为；`1d97fe0`（2026-11-11）搬入；以后加越界检查要改两处；没处理过。

### 3. 按安装路径找 cache 镜像写了两份

- **位置**: `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/BaseClassLocator.swift:222`（`cacheImage(atInstallName:)`）与 `RuntimeLibraryMarkers.swift:75`
- **该合并到哪里**: `CacheImageLocator` 加 `image(atInstallName:)`。（`RuntimeLibraryMarkers.swift:137` 与 `CacheImageLocator.exportedName` 那一半复核驳倒：前者排除 re-export、方向相反，不能合并。）
- **四问**: 复核确认前半；`87f0d4d`（2026-11-20）引入；修了也顺带减少异味第 2 条的重复扫描；没处理过。

### 4. 两个测试手写已有的测试支持

- **位置**: `Tests/MachOSymbolsTests/IndirectSymbolEntryTests.swift:21`、`Tests/CPlusPlusSymbolsTests/IndirectSymbolEntryScopeTests.swift:20`
- **重复了什么**: 遍历 `_dyld_image_count()` 按路径找已加载镜像、再从 `cachedHost` 取文件，合计约 25 行；`MachOFixtureSupport` 的 `ProcessImages.cacheFileAndLoadedImage(path:)` 正是这件事，两个 target 都已依赖它。
- **该合并到哪里**: 两处改调 `ProcessImages`。
- **四问**: 复核确认；测试代码；改动小，建议修；没处理过。

## 死代码

都在本仓库 `Sources/`、`Tests/`，以及 MachOSwiftSection、MachOObjCSection、RuntimeViewer 的 `next` 与 `main`、MachOKitUI 的 `main` 上搜过（`rg -w` 与 `git grep -w`），排除了 MachOSwiftSection 根检出里迁移前的旧副本 `Sources/MachO/`；没有反射、字符串查找或清单文件引用。删掉其中的 `public` 声明是破坏性改动，要等大版本或先标废弃。

| 位置 | 内容 | 引入 |
|------|------|------|
| `Sources/Reading/MachOReading/Extensions/FileHandle+.swift` 整个文件（约 200 行），连同只服务它的 `Models/DataSequence.swift`（96 行，`package`）、`ReadingError.swift` 的 `ReadingError` 与 `throwIfInvalid`、`Sources/Core/MachOKitExtensions/MachONamespace.swift` 的 `MachONamespace` / `MachONamespacing` | 约 330 行没有调用方；MachOObjCSection 用的 `DataSequence` 是 MachOKit 自己的 | `1d97fe0`（2026-11-11 搬入）；`MachONamespace` 是 `fde952e`（2026-08-10） |
| `Sources/Core/MachOKitExtensions/LoadCommandsProtocol+.swift:19` 起 | 公开段访问器 `data`、`data64`、`dataConst`、`dataConst64`、`auth64`、`authConst64`，同文件只有 `text`、`text64`、`buildVersionCommand` 有人用 | `fde952e`（旧） |
| `Sources/Core/MachOKitExtensions/RuntimeProtocol.swift:18` | `RuntimeTarget32`，读取层只用 64 位与进程内 | `fde952e`（旧） |
| `Sources/Reading/MachOResolving/Resolvable.swift:70` 等 | `asMachOWrapper`（`package`，下游本就调不到）、`SymbolOrElement.swift:71` 的 `mapOptional`、`MachOPointers` 的 `withIntPairPointer`、`resolveIndirectOffset`、`resolveIndirectableOffset`、`RelativeDirectRawPointerIntPair`、`RelativeIndirectRawPointer` | `1d97fe0` 起搬入 |
| `Sources/Core/MachOKitExtensions/Numeric+.swift` 整个文件、`UnsafeRawPointer+.swift:4-12` | 只剩注释掉的 `bitPatternUInt` / `bitPatternInt`、`uint` / `int` | `fde952e`（2026-08-10，拆出本包时就是注释状态，旧） |

四问：前四行由复核确认、最后一行由主线程直接确认；都不是刻意保留（没有注释或提案说明）。建议：非 `public` 的（`FileHandle+` 的方法、`DataSequence`、`asMachOWrapper`、注释掉的代码）直接删；`public` 的随下一个大版本删，或先加 `@available(*, deprecated)`。

## 建议不修（用户确认后登记进已裁决清单）

用户已确认，三条依次登记为 [已裁决清单](../../Internal/ReviewAdjudications.md) 的 A1、A2、A3。用户同时批准修全部严重 bug，分两批：第 1、2 条一批，第 3–9 条（连同能写出变红测试的待确认第 10、11 条）一批。

| 发现 | 理由 | 重新判断的条件 |
|------|------|---------------|
| 异味第 3 条：`ImageFunctionTable.init` 过长 | 纯结构重排，没有行为收益；严重 bug 第 6 条的封顶只是加一个上限，不需要先拆 | 要在这个初始化器里加第六步，或修 A66 / A68 时 |
| 异味第 4 条：`ReferenceScanner` 大 struct | 扫描的热路径，拆分要重测性能；它的两个已知局限（A66、A68）都裁为不修，眼下没有改分支跟踪的计划 | 决定修 A66 或 A68 时一起拆 |
| R1 单字母泛型参数的 26 处存量 | 与 MachOSwiftSection A82 同样的理由：公开泛型 API 的参数名可能被下游按名字引用，清理要连同下游一起改 | 用户安排清理时；新增的照常算发现 |

## 修复（2026-12-04 同日）

用户批准修全部严重 bug，分两批。分支 `fix/codebase-audit-2026-12-04`（MachOSwiftSection 一侧是 `fix/function-table-attachment-cycle`），都只在本地合进了常驻检出、没有推送。每条都先写复现测试、亲眼看它失败（畸形输入几条在子进程里跑：崩溃是 SIGTRAP、SIGBUS，卡死由 10 秒看门狗以退出码 3 结束），修复后转绿。

- **第 1 条**：MachOSwiftSection 的 `SwiftMetadataNames` 改为 `unowned` 持有函数表；本包在 `ImageFunctionTableAttachment` 的文档与实现说明里写明附件不得强引用表。测试在 MachOSwiftSection：`PreparedImageDataTests.releasedFunctionTableIsFreedOnceItsSwiftNamesWereRead`。
- **第 2 条**：类型遍历记下当前路径，遇到路径上已有的节点就折回。`CPlusPlusSymbolNameTests.typeReferencesOfANameWhoseTypesLoopBackOnThemselvesAreFound`。
- **第 3 条**：解析成功后用显式栈量树高，超过 512 层按解析失败处理——LLVM 的 `Node::print` 与 `appendPath` 都不再碰到它。`CPlusPlusSymbolNameTests.aNameNestedDeeperThanItCanBeTakenApartIsTurnedAway`。
- **第 4 条**：展开基类时记下基类链上的类，链上已有的不再展开。`SelfReferentialBaseClassTests`。
- **第 5 条**：导出树每个节点只取一次。`MalformedExportTrieTests.edgesBackToANodeAlreadyTakenAreNotFollowed`。
- **第 6 条**：超出所在段的桩节不解码。`MalformedSectionTests.aStubSectionPastItsSegmentIsNotDecoded`。
- **第 7 条**：符号名下标对照字符串表大小，越界的不取名。`MalformedSymbolTableTests.aNameIndexPastTheStringTableNamesNothing`。
- **第 8 条**：退回读内存的函数起点只在镜像自己的段内读。`UnmappedFunctionStartTests`（加载一份改过符号表、重新签名的库）。
- **第 9 条**，8 处都修了：
  - 读取层：cache 镜像的负偏移在转换前就抛错（`FileMappingTests.aReadBeforeTheStartOfACacheThrows`）。
  - Core：`address(forOffset:)` 改为按位相加，任何偏移都有答案；`resolveRebase` / `resolveBind` / `resolveSelfBind` / 两个 `isBind` 对负偏移答「没有」（`NegativeOffsetTests`）。MachOSwiftSection A50 就此了结。
  - 交叉引用：区间经新的 `checkedAddressRange(startingAt:size:)`，溢出的段当畸形略过，文件偏移用 `Int(exactly:)`，`ImageAddressSpace` 改读 `layout` 原始字段（`MalformedSectionTests` 的两条段测试）。
  - 符号：`SymbolValueOffsetConverter` 与 `ImagePointerSlots` 改读原始字段、相加不 trap（`MalformedSegmentSymbolTests`、`MalformedPointerSlotsTests`）。
  - 修的过程中发现同一机制的另一层：MachOKit 的 `virtualMemoryAddress`、`fileOffset`、`section.address` 这类取值器把字段 `numericCast` 成 `Int`，值 ≥ 2^63 就崩。上面几处都改读 `layout`。
- **测试支持**：为造畸形二进制，MachOSwiftSection 的 `CompiledFixtureCopies` 搬进本包 `MachOFixtureSupport`（公开，另加 64 位写入）；MachOSwiftSection 删掉自己那份、改用本包的，否则两份同名会二义。
- **没修的**：
  - 待确认的第 10、11 条：造不出会变红的测试，按规矩不改，仍是待确认。
  - 同类实例里还剩几处没改：`BaseClassLocator` 对依赖镜像段的 `Int` 取值器、`ImagePointerSlots.imageAddressRanges`（cache 与进程内镜像）、`DyldCacheSubCacheTable.swift:132`、`MachOCached+ChainedFixups.swift:43,57,68`、`RelativePointerProtocol.swift:23`、`ReferenceScanner.swift:549`、`AddressPlace.swift:157`。它们都没复核过，留给下一轮。
- **验证**：在 JHs-Mac-Studio-Ultra（macOS 27.2）上跑本包全量测试，只有 `ImagePointerSlotsTests.cacheSlotsMatchTheProcessForEveryDataPointerOfJavaScriptCore` 失败：JavaScriptCore 有 4 个数据槽在运行时被改写过，未改动的 `main` 上同样失败，与这批修复无关。（2026-12-24 更正：不是运行时改写。测试把两个挨着的小整数拼成的字当成了指针，撞不撞得上看每次开机的地址。12 月 24 日失败的 23 处逐一核过，都是高半边为 3、低半边为 1 到 4 的字，例如 `0x300000002`；这里的 4 处没有留下地址，按同一原因推断，没有重核。测试已改成只比 dyld 改写过的槽，不再失败。）MachOSwiftSection（本地兄弟依赖，链着本包修好的 `main`）跑了交叉引用、ObjC 代码引用、C++ 与 Swift 符号相关的套件，以及用到改写副本的套件，全部通过；`SwiftSymbolsTests` 与 `StandaloneImageTests` 要 `SymbolTestsCore` fixture，在新 worktree 里要原地编译（`QUEUED_BUILD_NO_SLOT=1`）才找得到它。

## 下一轮

- 改动集从 `5282f82` 起算。全部 16 个模块本轮都深审过，下一轮的轮转从源码行数最多的 `MachOCodeReferences`、`CPlusPlusSymbols` 开始。
- 本轮没覆盖：`Tests/` 只看了冗余；`Sources/Symbols/CPlusPlusDemangling/ItaniumDemangle/` 是原样引入的 LLVM 代码，不审（严重 bug 第 3 条的同类实例在它里面）。
- 读 MachOKit 一律按 `Package.resolved` 锁定的修订读，不读同级目录的工作树。
