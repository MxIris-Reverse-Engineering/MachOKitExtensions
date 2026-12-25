# 代码库体检 2026-12-26

- **分支与提交**: 本地 `main` @ `03eeee8`（工作树干净；`origin/main` 多一个合并 `3e64b8e`，即 3.12.1，只改了测试支持的临时文件清理，本轮没审）
- **范围**: 改动集（自 `5282f82` 起 109 个提交，`Sources/` 52 个文件、+3,885 / −332 行，含全新模块 `MachODisassembly`）；轮转深审 `MachOCodeReferences`、`MachODependencies`、`MachOCaches`、`MachOReading`、`MachOPointers`、`MachOResolving` 里没改动的文件（约 5,200 行）；全仓机械扫描
- **流程**: 6 个 finder（改动集按 Core / 分析层 / 符号层分三个，轮转、结构、冗余各一个）+ 2 个复核 agent。严重 bug 的候选除下面注明的一处外都由没参与查找的 agent 复核；结构类候选、第 8 条的 `ImagePointerSlots` 一处、补漏与横向排查由主线程做（子 agent 预算用完）
- **降级**:
  - 全部是读代码得出的结论，没有构建或跑测试；只有第 7 条用系统自带的 `c++filt`（同源的 LLVM demangler）实测过底层解析器，第 1 条拿真实框架的段表手算过。
  - 仓库没有 `.swiftlint.yml`，没跑 lint。
- **对照已裁决清单**: 本仓库 A1–A6 与 MachOSwiftSection 的 A4、A53、A63–A66、A68 理由仍成立，都跳过。

## 总评

上一轮的 16 条严重 bug 都修了，但有几处只堵了当时那一种输入：C++ 名字的遍历只断了环，没管共享节点；基类展开也只断了环；桩节的上限取自同样不可信的段大小。同类输入换个写法照样能卡死宿主（第 7、9、11 条）。

这段时间新增的 kernelcache 适配带来一处正常文件就会触发的回归：不少独立动态库里，零填充段（BSS）里变量的地址显示错（第 1 条），随 3.9.0 发布至今。另一处正常输入可达的是弱链接符号缺席时读地址 0（第 2 条）。这两条最该先修，其次是第 7、8 条——一个几百字节到几十 KB 的构造文件，打开就能让宿主崩溃、卡死或吃光内存。

结构上，C++ 类索引的构建函数比上轮更长（117 行涨到 240 行），「文件偏移与虚拟地址互换」的段换算现在有五份，第 1 条就是在其中两份里各错了一次。上轮列的重复与死代码一条都没清理。

## 严重 bug

30 处机制归成 11 条，另有 1 条待确认。1–6 条正常文件或正常使用就能到，7–11 条要构造或损坏过的输入。

### 1. 动态库里 BSS 变量的地址显示错（3.9.0 起的回归）

- **位置**: `Sources/Core/MachOKitExtensions/MachORepresentableWithCache.swift:188-208`；同样的顺序也在 `Sources/Analysis/MachOAddressResolution/ImageAddressSpace.swift:186-203`
- **判定**: CONFIRMED
- **失败场景**: 符号索引把 BSS（没有文件内容的零填充段尾）里的符号按原始虚拟地址登记。`address(forOffset:)` 换回地址时先把它当文件偏移去匹配各段，落进后面的 `__LINKEDIT`，BSS 分支排在后面，走不到。真实例子：App Cleaner 10 自带的 Lottie 框架，`_OBJC_IVAR_$__TtC6Lottie21FilepathImageProvider.contentsGravity` 真实地址 `0x1d9ac0`，答成 `0x1edac0`。
- **能复现吗**: 能，用上面的段表手算过。条件是 `__TEXT` 在 0 的独立动态库、`__DATA` 有零填充段尾、`__LINKEDIT` 够长；finder 统计 `/Applications` 里 1,205 个有这两个段的框架有 428 个的段布局满足条件。主程序（基址 `0x100000000`）与内核不受影响。
- **新的还是旧的**: 公开的 `address(forOffset:)` 是上次体检以来的回归：`4a654bc`、`baa0633`（2026-12-21，kernelcache 适配），随 3.9.0 发布。改动前是「`__TEXT` 地址加偏移」，对这类动态库正好正确。`ImageAddressSpace` 那份在 `5282f82` 上就错。
- **值不值得修**: 修，最优先。不报错、正常文件就到，RuntimeViewer 的 C++ 界面直接显示它（`RuntimeCPlusPlusSection.swift` 的 `address(forOffset:)`），MachOSwiftSection 各 dumper 的成员地址注释也用同一入口。不能只对调两个分支：真正的 `__LINKEDIT` 文件偏移也可能落进 BSS 的地址区间，要让 BSS 符号的登记值与文件偏移能区分开。
- **以前修过吗**: `baa0633` 正是为「BSS 不被下一段盖住」写的，测试（`KernelAddressSymbolTests.swift:489-497`）只用了内核的高位地址，没测基址为 0 的动态库。
- **同类实例**: 两处已列全。

### 2. 间接槽里是空指针时仍去读地址 0

- **位置**: `Sources/Reading/MachOPointers/SymbolOrElementPointer.swift:18-25`；同机制 `Sources/Reading/MachOPointers/Protocol/PointerProtocol.swift` 的 `resolveUnlessNull`
- **判定**: CONFIRMED
- **失败场景**: 「为空则返回 `nil`」只写在 `where Element: OptionalProtocol` 的扩展里。`RelativeIndirectPointerProtocol.resolveIndirect` 经协议要求调用，Swift 选中的 witness 是无约束的那份，空检查被绕过；外层的 `isValid` 只看相对偏移，不看槽里的值。弱链接的协议或父上下文在当前系统缺席时，槽是 0：`MachOImage` 上读地址 0，宿主崩溃；读 cache 时把偏移 0 处的 cache 头当描述符。独立文件有 bind 名时走 `.symbol`，通常没事。
- **能复现吗**: 能。没有找到一个现成的镜像，但可以用合成内存加 `MachOImage` 上下文写复现测试。
- **新的还是旧的**: 旧的，`75b150c`（2026-11-18，从 MachOSwiftSection 原样搬入）。
- **值不值得修**: 修。在旧系统上查看一个弱链接了新系统协议的镜像就会碰到。MachOSwiftSection `next` 的 `ProtocolConformanceDescriptor.protocolDescriptor`、`ContextDescriptorProtocol.parent` 与 `ProtocolRecord` 都走这条路。修法：把空值判断放进会被选为 witness 的无约束实现。
- **以前修过吗**: 没有；两个仓库的已裁决清单里都没有相关条目。
- **同类实例**: `RelativeIndirectPointerProtocol`、`RelativeIndirectablePointerProtocol` 的 `resolveUnlessNull` 只查相对偏移，同样不看槽（未复核）。

### 3. `Pointer` 把「相对 `__TEXT` 的偏移」当文件偏移用

- **位置**: `Sources/Reading/MachOPointers/Pointer.swift:19-20`、`SymbolOrElementPointer.swift:49-50`；答案来自 `Sources/Core/MachOKitExtensions/MachOFile+.swift:91-93`（fileset 子镜像）与 `:113`（旧格式的 rebase 流）
- **判定**: CONFIRMED（两处机制）
- **失败场景**: `resolveRebase` 给的是相对镜像基址的虚拟偏移，`Pointer` 直接交给 `resolveOffset`。目标段的「虚拟地址 − 基址」与文件偏移不等时（前面有带 BSS 的段），读到错误的文件位置，不报错。
- **能复现吗**: 读码确认。旧格式一侧要用 `-rename_section` 或自定义段把带内容的段排在 `__DATA` 后面的可执行文件，默认链接产物没有这种布局；fileset 一侧正常 kernelcache 就满足。
- **新的还是旧的**: 都是上次体检以来新出现的。旧格式一侧是 `6dffb4c`（2026-12-09，3.7.2）：之前答 `nil`，`Pointer` 读原始地址再按段换算，是对的。fileset 一侧是 `4a654bc`（2026-12-21，3.9.0）。chained fixups 的可执行文件一直有同样的错位。
- **值不值得修**: 修，优先级中。旧格式一侧 MachOSwiftSection 走得到；fileset 一侧现在没有下游走到（MachOKernelCache 自己加基址，kext 按常规不带 ObjC / Swift 元数据）。一处修好：`Pointer` 与 `SymbolOrElementPointer` 照 `SlotResolver` 的做法补加基址。
- **以前修过吗**: `SlotResolver`、`ImagePointerSlots` 都自己补加了外层基址，这两个类型没有跟上。
- **同类实例**: 仓库外，`MachOKitUI` 的 `MachOViewable+ChainedRebase.swift` 用子镜像自己的 `preferredLoadAddress` 去加相对外层的偏移，疑似算错地址（未复核）。

### 4. `resolvedDirectOffset(from:)` 漏了跨段换算

- **位置**: `Sources/Reading/MachOPointers/Protocol/RelativePointerProtocol.swift:22-24`、`LocatableLayoutWrapper+RelativePointer.swift:29-33`
- **判定**: CONFIRMED
- **失败场景**: 提案 0010 让 `resolve(at:in:)` 跨 BSS 空洞时换算文件偏移，这条路径仍是文件偏移直接相加。独立文件里目标段在空洞之后时，同一字段两条路径答案不同，这条错，不报错。
- **能复现吗**: 读码确认。默认链接的动态库和 App 没有这种布局；0010 的样本（`__DATA` 的 `0x28000` 空洞后接 `__PDATA`）有，但没有确认其中有直接字段跨过空洞。
- **新的还是旧的**: 旧代码（`75b150c`，2026-11-18），因 `17835c4`（2026-12-21）只改了另一条路径而变得不一致。
- **值不值得修**: 修，优先级中：MachOSwiftSection 用它读方法实现、witness、`incompleteMetadata`，swift-disassembler 也有三处。函数没有读取器参数，要加一个带 `context` 的重载，旧的标废弃。
- **以前修过吗**: 提案 0010 与实现说明都没提到这条路径，属遗漏。
- **同类实例**: 无。上轮留下的「这里会溢出」一说驳倒：偏移类型都是 `Int32`，到不了 `Int` 边界。

### 5. 给参数取地址再尾调用的函数被认成跳板

- **位置**: `Sources/Analysis/ARM64InstructionDecoding/ARM64Trampoline.swift:73-93`
- **判定**: CONFIRMED
- **失败场景**: C 里的 `return handler.function(&handler)` 编译成 `adrp x0; add x0, x0; ldr x1, [x0, #8]; br x1`，被认成经指针槽跳转的跳板，调用算到槽的目标上，丢掉 `x0` 这个参数。
- **能复现吗**: 逐条指令走过识别逻辑；没有在真实二进制里找实例。
- **新的还是旧的**: 旧的。`fd221f6`（2026-12-24）修了「用 `mov` 给参数赋常数」的一半，用 `adrp` / `add` 赋地址的另一半没盖住。
- **值不值得修**: 修，改动小：跳转寄存器之外还有参数寄存器被写过时不算跳板。对镜像内普通函数调用它的有 MachOSwiftSection 的 `MachOThunkEnvironment` 和 MachOKernelCache 的 `OSMetaClassScanner`。
- **以前修过吗**: 见上，修过一半。
- **同类实例**: 无。

### 6. 镜像被驱逐时，正在建的索引会留到进程结束

- **位置**: `Sources/Images/MachOCaches/SharedCache.swift:162-168`、`:231-233`；`SharedCacheRegistry.swift:190-191`
- **判定**: CONFIRMED
- **失败场景**: 最后一个持有者注销时，恰好有别的线程在建同一镜像的条目：`removeEntry` 只删建好的，构建完照常写回，而认领记录已经删掉，之后没有人再驱逐它。
- **能复现吗**: 竞态，窗口窄，没有实测频率。
- **新的还是旧的**: 旧的，`75b150c`（2026-11-18 搬入）。
- **值不值得修**: 优先级低，每次最多多留一份，宿主调 `evictImagesWithoutLiveOwners()` 能清掉。`remove(for:)` 的注释说「在建标记已移除，所以不会重新装入」，与代码相反，至少要改对注释。
- **以前修过吗**: 没有；`SharedCache.md` 没写这是有意的。
- **同类实例**: 无。

### 7. C++ 名字解析：四种构造名字让宿主崩溃、卡死或吃光内存

- **位置与失败场景**（都在 `Sources/Symbols/CPlusPlusDemangling/CPlusPlusDemangling.cpp`）：

  | 位置 | 输入 | 后果 |
  |------|------|------|
  | `:1038`，树高检查在解析之后，解析器自己递归 | 约 7 KB：`__Z1f` + `P`×7000 | 512 KB 的线程栈溢出（实测 6000 层正常、7000 层崩） |
  | `:689-718` `forEachNamedType`，只断环，共享节点每条路径重走 | 约 350 字节：每层函数指针引用上一层两次 | 约 2^32 次访问，建索引卡死 |
  | `:641-643` `isShallowEnough`，前向模板引用按叶子算 | 约 8–12 KB | 绕过 512 层上限，打印时栈溢出（实测 24 段崩） |
  | `:158`、`:220`，打印长度没有上限 | 约 300 字节 | 每加两层输出变 4 倍（实测 16 层 1.4 MB，外推 30 层约 23 GB），`realloc` 失败时直接 `abort()` |

- **判定**: 四处都是 CONFIRMED
- **能复现吗**: 第 1、3、4 处用 `c++filt` 实测过底层；第 2 处是推算。RuntimeViewer 在 Swift 并发的协作线程（栈约 512 KB）上建 C++ 索引。
- **新的还是旧的**: 旧的：`7035d6d`（2026-11-19）、`541972d`（2026-11-21）；第 3 处来自上轮的修复 `55e9da2`（2026-12-04）。
- **值不值得修**: 修。名字语法合法，任何二进制都能带，打开 C++ 分区就建索引。第 2、4 处要一起修：遍历去重或限总工作量，打印限长度；第 1 处要在解析前或解析中限深，换大栈线程只是推迟。
- **以前修过吗**: 修过两次都不全：`a42ac25` 只断环，`55e9da2` 只在解析之后量树高。
- **同类实例**: typeinfo 名（上限 65,536 字节）经 `names(ofMangledTypeName:)` 走同一条路。

### 8. 旧格式指针修正表：一个小文件就能卡死、吃光内存或崩溃

旧格式指没有 chained fixups、用 `LC_DYLD_INFO` 指令流描述 rebase 与 bind 的文件。

| 位置 | 触发 | 后果 |
|------|------|------|
| `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/ImagePointerSlots.swift:498`、`:508` | 重复次数写成 2^40 | MachOKit 的 `rebases` / `bindingSymbols` 逐项展开、没有上限，建 C++ 类索引时内存耗尽 |
| `Sources/Core/MachOKitExtensions/MachOFile+.swift:187`、`:424` | 跳过量写成 2^64−8，步长回绕成 0 | 当前槽一直在段内，循环不退出 |
| `MachOFile+.swift:165-168`、`:385-387` | 段的 `filesize` 写成 2^62 | 上界只看段自称的大小：rebase 空转，bind 一直往字典里加 |
| `MachOFile+.swift:357-358` | 任一段的 `fileoff` 或 `filesize` ≥ 2^63 | bind 索引用会 trap 的 `Int` 取值器，首次查 bind 就崩 |

- **判定**: 四处都是 CONFIRMED（第一处由主线程核实，不是独立复核 agent）
- **能复现吗**: 读码确认，只在构造输入上；几十 KB 的文件即可。
- **新的还是旧的**: 第一处 `c66a3f1`（2026-11-20），上轮漏了；rebase 两处是 `6dffb4c`（2026-12-09，上次体检以来新增）；bind 三处是 `5623c70`（2026-08-10）。
- **值不值得修**: 修，改动小：用真实文件字节数截断段大小，拒绝步长 0，bind 侧改读 `layout` 原值；`ImagePointerSlots` 改查 Core 里带上限的那两张表，不再自己解释一遍。
- **以前修过吗**: `6dffb4c` 给 rebase 表写了防「2^40 次重复」的守卫，注释也写明了，但漏了步长 0 与假的 `filesize`，另一份解释器没跟上。
- **同类实例**: 全仓再没有别处用 MachOKit 的展开式 `rebases` / `bindingSymbols`（测试除外）。

### 9. 类层次与再导出查找指数展开

- **位置**: `Sources/Symbols/CPlusPlusSymbols/CPlusPlusClassIndexStore.swift:657-679`（`subobjects`）；`RuntimeTypeInformation/BaseClassLocator.swift:194-218`（`definition`）
- **判定**: 两处都是 CONFIRMED
- **失败场景**: 前者只断自身链上的环、限深 16，分层重复的基类每次都重走：16 个类、每类 4–8 个重复基类（1–3 KB 数据）约 10^9 次。后者只限深 4、不记访问过的库：一个库带 100 条指向自己的再导出（约 6 KB）就有 10^8 次查找。两处都在用户点开一个类、查虚表时触发，卡死。
- **能复现吗**: 读码加推算；只在构造输入上。
- **新的还是旧的**: 旧的，`c66a3f1`（2026-11-20）。
- **值不值得修**: 修：按类记住结果或限制子对象总数；再导出查找加访问集。
- **以前修过吗**: 上轮第 4 条的 `e3866e0` 只处理了自引用成环。
- **同类实例**: 无。

### 10. 来自二进制的数未经检查就做会 trap 的运算（6 处）

与上轮第 9 条同一机制，位置不同。

| 位置 | 触发输入 | 引入 |
|------|---------|------|
| `Sources/Core/MachOKitExtensions/MachORepresentableWithCache.swift:55`（`offset.cast()`） | 段 `fileoff` ≥ 2^63，解析指向该段的指针 | `fde952e`，2026-08-10 |
| `MachOFile+.swift:43`（`sharedRegionStart + offset`） | cache 头的 `sharedRegionStart` 接近上限 | `fde952e` |
| `Sources/Core/MachOKitExtensions/DyldCache+.swift:5-9`（两个头的 `sharedRegionStart` 相减） | 子 cache 头里的值比主 cache 小 | `fde952e` |
| `Sources/Symbols/MachOSymbols/SymbolSweep.swift:401`（`rawOffset + offsetBase`） | 胖文件切片或 cache 镜像的导出树里一个约 9 字节的偏移 | `8731622`，2026-11-18 |
| `CPlusPlusClassIndexStore.swift:670`（`classOffset + base.offset`） | 虚基类偏移接近 `Int.max` | `c66a3f1`，2026-11-20 |
| `BaseClassLocator.swift:203`（`Int(ordinal)`） | 依赖库的再导出序号 ≥ 2^63 | `fddd29e`，2026-11-20 |

- **判定**: 6 处都是 CONFIRMED，只在畸形输入上触发。
- **新的还是旧的**: 都是旧的，上轮没查到这几处。
- **值不值得修**: 修，优先级低于前面各条，可一次统一处理。`SymbolSweep.swift:401` 同一行还有一个已写进 `SymbolIndex.md` 的已知问题：胖切片的导出偏移多加了切片起点，只影响「在导出树、不在符号表」的名字；复核抽查 130 个真实胖文件没有一个含这类名字，可顺手一起修。
- **以前修过吗**: 上轮第 9 条修了 8 处同类。
- **驳倒的同类**: `DyldCacheSubCacheTable.swift:98`、`MachOFile+Readable.swift:158`——MachOKit 打开 cache 时已校验映射落在文件内；`FilesetImageLocator.swift:63` 的负长度由 swift-fileio-extra 答 `nil`；`BaseClassLocator` 与 `ImagePointerSlots.imageAddressRanges` 的取值器已改用无符号版本。

### 11. 冻结模块里的 7 处

`MachOCodeReferences` 与 `MachODisassembly` 冻结、计划 4.0.0 删除。下游只剩 MachOObjCSection 的 `ObjCCodeReferences` 产品还依赖前者；RuntimeViewer 已改用 swift-disassembler 里的分叉副本。

| 位置（`Sources/Analysis/` 下） | 后果 | 副本里还在吗 |
|------|------|------|
| `MachOCodeReferences/Images/CodeImageSet.swift:208` | 两个地址重叠的畸形文件，建 `Range` 时 trap | 否 |
| `Scanning/ImageFunctionTable.swift:110,113,130`、`Symbolication/AddressPlace.swift:65,205,208` | 节地址 ≥ 2^63 时 trap；**正常的内核文件就满足** | 否 |
| `Scanning/ImageFunctionTable.swift:119-131` | 段与节的大小一起改大，绕过上轮的封顶，卡死、内存耗尽 | **在** |
| `Images/CodeImage.swift:218-222` | 最后一个名字没有结尾 NUL 时读出映射 | 看来已修（未细读） |
| `MachODisassembly/FunctionDisassembler.swift:130,137,176` | 每条指令线性查一遍数据区间，几 MB 的畸形文件卡死 | **在** |
| `Scanning/RenamedReexportIndex.swift:109-118` | 先扫标签再去重，约 4 MB 的导出树要分钟级 | **在** |
| `Memory/FileCrossReferenceMemory.swift:205` | 地址回绕被放行，最多越读 7 字节 | **在** |

- **判定**: 7 处都是 CONFIRMED。
- **新的还是旧的**: `6cba7d3`（2026-11-19）、`5c90ae9`（2026-12-06），以及上轮不完整的修复 `3f6b66e`、`e6a39da`、`f164476`、`8b66492`（2026-12-04）。
- **值不值得修**: 在本包建议不修（见「建议不修」）；还在副本里的 4 处建议到 swift-disassembler 修，RuntimeViewer 走的是那份。
- **以前修过吗**: 第 3、4、6 处是上轮第 6、7、5 条的修复没堵全。

### 待确认

#### 12. cache 镜像上 rebase 目标减区域起点可能下溢（上轮第 10 条）

- **位置**: `Sources/Core/MachOKitExtensions/MachOFile+.swift:79`
- **判定**: PLAUSIBLE。畸形 cache 一定能到；正常 cache 存疑。
- **失败场景**: 映射没有 slide info（`__TEXT`、`__LINKEDIT`）时 MachOKit 原样返回那 8 字节，值小于 `sharedRegionStart` 就 trap。上轮说「按任意槽查 rebase 的 `SlotResolver` 只服务独立文件」已不成立：它现在有 cache 分支，MachOSwiftSection 的 `ThunkTypeEvaluator.loaded(fromSlotAt:)` 会对任意静态地址这样问。
- **还缺什么证据**: 真实 cache 里有一个访问器从 `__TEXT` 常量区载入小整数。
- **新的还是旧的**: 旧的，`fde952e`（2026-08-10）。
- **值不值得修**: 建议随第 10 条一起修。畸形 cache 能造出变红的测试，不必等真实样本；MachOObjCSection 的同一处换算已经加了守卫，测试注释写着 macOS 15.0 的 cache 曾因此崩溃。
- **以前修过吗**: 本包没有。

## 规则

仓库没有 `CLAUDE.md` / `AGENTS.md`，规则来自用户全局指令、项目记忆与 README：G1 不许缩写、G2 日志用 FrameworkToolbox 宏、G3 锁用 `OSToolbox.Mutex` 且尽量不写 `@unchecked Sendable`、G4 尽量用新特性、G5 文档与代码同批落地、G6 发布过的接口到下个大版本才删改（README「Versioning」，本轮新增）。

G6 没有违反：3.10.0 之后只有两个公开初始化器加了带默认值的参数；3.4.0 到 3.10.0 之间只有 README 已承认的 3.8.0 那一次。

### 新增违规（上次体检以来）

| 规则 | 位置 | 说明 |
|------|------|------|
| G5 | `README.md` | 完全没提 `SupplementalSymbolProviderRegistry`、`CPlusPlusClassProviderRegistry` 与 kernelcache / fileset 支持，两个都是公开扩展点（`bdb74bb`、`c56d044`） |
| G5 | `Documentations/Internal/SymbolIndex.md:15`、`:19-25` | 「正式公开」清单与文件对照表漏了 `SupplementalSymbolProviderRegistry`（同一文件 `:64` 已讲了行为） |
| G5 | `Sources/Symbols/CPlusPlusSymbols/CPlusPlusClass.swift:30`、`CPlusPlusClassIndexStore.swift:71` | 注释说 `typeInfoOffset` 是 typeinfo 的位置；外部提供者给的类放的是 `primaryOffset`（`c56d044`） |
| G3 | `Sources/Core/MachOKitExtensions/UnmappedLocalSymbols/UnmappedLocalSymbols.swift:10` | `@unchecked Sendable` 有必要但没写理由，补一句「映射只读，由 `cacheFile` 保活」即可（`943d8cc`） |
| G3 | `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/ImagePointerSlots.swift:17`、`:297` | 没写理由的 `@unchecked Sendable` 类（上轮报过）又多了一个不加锁的懒写属性；实例只在构建时局部使用，不是现存竞态（`c56d044`） |

另有三处旧的文档不符，本轮才查到：

- `CPlusPlusClasses.md:60`、`:120` 说「几乎为空的虚基类」不处理，代码已处理（`617ede7`，2026-11-20）；`:35` 写的整数排除区间比代码宽，代码只排除 `[-2^31, 0]`。
- `SharedCache.md` 的驱逐组对照表漏了 `cPlusPlusSymbolStore`、`cPlusPlusClassStore`，并仍说 `SymbolIndexStore` 收 ObjC 符号；`SymbolIndex.md:84` 仍把 C++ 归类写成「计划引入」。
- `DependencyResolution.md:31` 说文件映射由 MachOReading 懒创建，与 `ReadingContextAbstraction.md:33`「这一层不再自己映射文件」矛盾。

机械检查式命中的新增行只有 R7 两处（`SymbolTable.swift:139` 写了理由，不算违反；另一处见上表）与 R5 一处（测试里的 `print`）。

### 存量计数

| 规则 | 模块 | 本轮 | 上轮 | 变化 |
|------|------|------|------|------|
| R1 单 / 双字母泛型参数 | `MachOKitExtensions` 15、`MachOPointers` 11 | 26 | 26 | 0 |
| R3 常见缩写 | `MachOFixtureSupport` 4、`MachOKitExtensions` 1 | 5 | 5 | 0 |
| R4 `ID` 结尾 | `Tests/CPlusPlusSymbolsTests` | 1 | 1 | 0 |
| R5 `print` | `MachOFixtureSupport` 6、`Tests/` 17 | 23 | 22 | +1 |
| R7 `@unchecked Sendable` / `nonisolated(unsafe)` | `MachOCodeReferences` 9、`MachOKitExtensions` 5、其余 8、`Tests/` 4 | 26 | 25 | +1 |
| R8 注释掉的代码 | `MachOKitExtensions` | 16 | 16 | 0 |

R2、R6 为 0。

## 代码异味与层次

前三条是上轮列过、还没处理的。

| 位置 | 问题与代价 | 更简单的形状 | 四问 |
|------|-----------|-------------|------|
| `CPlusPlusClassIndexStore.swift:253-492`（`Storage.init`） | 从 117 行涨到 240 行，外部提供者的合并整段塞了进来；给 `CPlusPlusClass` 加一个字段要改三处构造。`BaseClassLocator.swift:208` 仍写死 `.shared` 的符号 store | 拆成扫描、合并、建索引三个静态函数，合并改用 `CPlusPlusClass` 上的一个补全方法 | 属实；`c56d044`（2026-12-21）加长；修第 9 条时一起做；没有刻意保留 |
| `Package.swift:382`（`CPlusPlusSymbols` 依赖 `MachOAddressResolution`） | 符号层反向依赖分析层，又多用了 `FilesetImageLocator`；提案 0007 规定每组只依赖排在前面的组，README 没写例外 | 把 `MachOAddressResolution` 移到 `Images` 组，或在 README 写明例外 | 属实；`c66a3f1`（2026-11-20）；代价小，移动不改 product 名；没有刻意保留的记录 |
| `DyldCacheImageDirectory.swift:16-21`、`DependencyClosure.swift:142-147`、`SharedDyldCacheOpenings.swift:21-24`、`FullDyldCache+Cached.swift:17-20`、`MachORepresentableWithCache.swift:68` | 注释说 MachOKit「不加锁地惰性填充」，0.55.108 已换成 `MemoizedReference`，读者照注释判断并发会得出相反结论 | 改注释，并写明 `@unchecked` 成立所依赖的 MachOKit 版本 | 属实；注释旧于 MachOKit 的修复；只改注释，建议修；上轮报过没处理 |
| `SymbolSweep.swift:64-234` | 初始化器从 105 行涨到 171 行，提供者符号、`<redacted>`、`.symbols` 真名、fileset 导出换算都在里面，先后次序决定结果，只靠注释维持 | 每个来源一个私有方法，`init` 只列调用顺序 | 属实；`4a654bc`、`eee9952`、`bdb74bb`（2026-12-21 至 25）；下次再加来源时做；没有刻意保留 |
| `MachOFile+.swift:88` 等，10 个文件 | 「是不是 fileset」的判断散在各处，新读取入口漏了就会展开外层上百万条 fixup | `MachOFile` 上给一个枚举（独立文件、cache 镜像、fileset 子镜像、fileset 外层），各处 `switch` | 属实；`4a654bc`、`493903b`、`c56d044`（2026-12-21）；值得做但不急；没有刻意保留 |
| `CPlusPlusClassIndexStore.swift:728-804`（`LocatorCache`） | 只有 `remove(for:)` 会清定位器，注册表驱逐与换代清空只清索引，定位器留下 | 定位器由 `Storage` 持有，同一 fileset 的共用一个弱引用表 | 属实；`baa0633`、`493903b`（2026-12-21）；RuntimeViewer 会调 `remove(for:)`，影响有限；没有刻意保留 |
| `SupplementalSymbolProviderRegistry.swift:39` | 第三个同形的注册表，但晚注册不会让旧索引失效，另两个会；只靠文档提醒 | 三处共用「按代数失效」的逻辑（见重复第 2 条） | 属实；`bdb74bb`（2026-12-25）；行为已写进文档，属有意但不一致，建议统一 |

**效率**（机制属实，影响大小都没实测）：

- `CPlusPlusClassIndexStore.swift:103`、`:142`、`:263`：每个 cache 镜像最多建三份 `CacheImageLocator`，每份把约 3,500 个镜像路径读成字符串再排序，两份常驻到 `remove(for:)`。更简单：cache 镜像把搜索路径归一成同一个键，并按 cache 共用一份。`493903b`（2026-12-21）。
- `MachORepresentableWithCache+.swift:87`：`stripPointerTags(of:)` 每剥一个指针都先遍历全部段算内核掩码，用户态镜像也算。MachOObjCSection 读进程内镜像时每个类要调好几次。更简单：掩码按镜像算一次。`4a654bc`（2026-12-21）；`InProcessContext.swift:57-60` 早已写明这个掩码该只算一次。

## 重复代码

`jscpd`（最少 12 行、90 token）报 6 组，重复率 0.44%；下面是人工判断后的结果。

| 位置 | 重复了什么 | 合并到哪里 | 四问 |
|------|-----------|-----------|------|
| `MachORepresentableWithCache.swift:184-228`、`Cached/SegmentFileMapping.swift`、`ImageAddressSpace.swift:181-226`、`SymbolValueOffsetConverter.swift:84-101`、`ImagePointerSlots.swift:405-429` | 「文件偏移与虚拟地址互换」的段换算有五份，溢出与查不到时的处理已经不一致 | 把 `SegmentFileMapping` 扩成 Core 里唯一的段表，各处只保留「查不到时怎么办」 | 属实；2026-12-21 四个提交；**建议随严重 bug 第 1 条一起做**，那条就是其中两份各错一次；没有刻意保留 |
| `CPlusPlusClassIndexStore.swift:137-177` 与 `SymbolIndexStore.swift:131-149` | 「注册表换代后丢掉旧索引」的流程写了两份，C++ 这份的构建闭包又写了两遍 | 给 `SharedCache` 加按代数取用的入口 | 属实；`0eadd30`、`c56d044`；并发规则要改两处，建议合并；没有刻意保留 |
| `FilesetImageLocator.swift:138-153`、`:222-235` 与 `ImageAddressSpace.swift:107-143` | 区间合并与二分查找逐行相同，在同一个 target 里 | 模块内部的「有序不相交区间」类型 | 属实；`169e1b9`（2026-12-21）；约 30 行，顺手改；没有刻意保留 |
| `Tests/CPlusPlusSymbolsTests/CPlusPlusClassProviderTests.swift:47-112`、`Tests/MachOAddressResolutionTests/FilesetAndInstructionDecodingTests.swift:151-216`、`Tests/MachOSymbolsTests/KernelAddressSymbolTests.swift:54-118` | 手工拼 fileset 二进制的写入器三份，前两份几乎逐行相同 | `MachOFixtureSupport` 里一个合成 Mach-O 写入器 | 属实；2026-12-21 三个提交；修第 1、8 条要造更多合成文件，先合并更省事；没有刻意保留 |
| `Tests/MachOReadingTests/CrossSegmentRelativePointerTests.swift:1002-1136` | 135 行的 `ReadableMachOFileWrapper` 重写了 `ForwardingReader`，只多了 `Readable` | 给 `ForwardingReader` 加 `Base: Readable` 时成立的扩展 | 属实；`17835c4`（2026-12-21）；建议修；没有刻意保留 |

**上轮的 4 条都还在**：弱引用登记表两份（`SharedMachOFileOpenings.swift:66`、`SharedDyldCacheOpenings.swift:35`）；`MachOImage` 与裸指针的读取实现；按安装路径找 cache 镜像两份（`BaseClassLocator.swift:259`、`RuntimeLibraryMarkers.swift:75`）；两个测试手写 `ProcessImages` 已有的查找。

## 死代码

搜过本仓库 `Sources/`、`Tests/`，MachOSwiftSection、MachOObjCSection、RuntimeViewer 的 `next` 与 `main`，以及 MachOKitUI、swift-disassembler、MachOKernelCache 的已跟踪文件；没有反射、字符串查找或清单文件引用。

| 位置 | 内容 | 四问 |
|------|------|------|
| `CPlusPlusSymbolIndexStore.swift:136` | `ScopeRecord.parentIndex` 只写不读，每个作用域常驻一个字段 | 属实；`ddeb48f`（2026-11-19）；`internal`，直接删；没有刻意保留 |
| `Protocol/RelativeIndirectablePointerProtocol.swift:38` | `resolveIndirectableType`（`public`）只服务于上轮列的死代码 `resolveIndirectableOffset` | 属实；`75b150c`（2026-11-18）；两个一起标废弃 |
| `Cached/MachOCached+ChainedFixups.swift:39-54` | `MachOCached.resolveRebase(at:)`（`public`）只有测试在用 | 属实；`a7afbde`（2026-09-29）；下个大版本再定 |
| `CPlusPlusSymbolIndexStore.swift:105`、`:152` | `unparsedSymbols(in:)`（`public`）只有测试在用，每份索引为它常驻一个数组 | 属实；`ddeb48f`（2026-11-19）；可能是有意留的诊断接口，建议保留 |

**上轮的 5 行都还在，仍无调用方**：`FileHandle+.swift` 与只服务它的 `DataSequence`、`ReadingError`、`MachONamespace`（约 340 行）；`LoadCommandsProtocol+.swift` 的 6 个段访问器；`RuntimeTarget32`；`asMachOWrapper`、`mapOptional` 等 7 个指针辅助；`Numeric+.swift` 与 `UnsafeRawPointer+.swift:4-12` 里注释掉的代码。不是 `public` 的可以直接删。

## 建议不修（用户确认后登记进已裁决清单）

用户已确认，四条依次登记为[已裁决清单](../../Internal/ReviewAdjudications.md)的 A7、A8、A9、A10。用户同时批准修第 1–10 条与待确认的第 12 条，分两批：第 1、2、7、8 条一批，第 3–6、9、10、12 条一批。

| 发现 | 理由 | 重新判断的条件 |
|------|------|---------------|
| 第 11 条：冻结模块的 7 处，在本包不修 | 计划 4.0.0 删除，RuntimeViewer 已不走这里；还在 swift-disassembler 副本里的 4 处改到那边修 | 4.0.0 决定不删这两个模块，或又有下游开始用 |
| `SegmentFileMapping.swift:97-98`：fileset 子镜像的相对偏移不做跨段换算 | 有意为之且有测试钉住，现在没有下游走到。注释给的理由对 fileset 不成立，只改注释 | 有下游在 kernelcache 的子镜像上读 Swift 或 ObjC 元数据 |
| `SymbolIndexStore.swift:171-178`：`symbols(at:)` 可能混进按原始地址登记的符号 | 正常动态库、主程序与 cache 都不撞，只有 `.o` 文件会；六个下游都没有直接用这个 store | 有下游用它按偏移查 `.o` 文件 |
| 上轮待确认第 11 条：`AddressPlace.swift:140` 读槽前不查映射 | 要在系统 cache 的镜像空隙里恰好有桩形状的字节，造不出输入；模块已冻结 | 出现对应的崩溃报告 |

## 修复（2026-12-26 同日）

第 1–10 条与待确认的第 12 条都已修，分两批，分支 `fix/codebase-audit-2026-12-26`；第 11 条按裁决 A7 不在本包修。先写复现测试并看到它在修复前失败，其中手工 cache、导出表、再导出序号这 6 个输入是在链接 3.12.1 产物的小探针上看到失败的，其余在测试里。没有单独看过失败的有：第 4 条（新接口，修复前没有可调的东西），以及审查中补上的折叠表达式、文件外的 opcode 流、只转发 `resolveRebase` 的包装类型。修完在 Ultra（macOS 27.2）上全量通过。每批都由没参与的 agent 审过，第一批两轮、第二批一轮。

| 条 | 修法 | 回归测试 |
|----|------|---------|
| 1 | 四处段换算合成一份 `SegmentAddressMap`；同一个数既是 BSS 地址又落在 `__LINKEDIT` 时按 BSS 变量算 | `ZeroFillSymbolAddressTests` |
| 2 | `Resolvable.valueOfNullPointer` 作为协议要求回答空指针；指向非 Optional 类型的空指针在进程内抛错 | `NullPointerResolutionTests` |
| 3 | 新增 `resolveRebasedPointer(fileOffset:)`，答目标的未滑动地址，由段表换成文件偏移 | `LateSegmentPointerTests`、`KernelAddressSymbolTests` |
| 4 | 新增带读取器的 `resolvedDirectOffset(from:in:)`，旧的标废弃 | `LateSegmentPointerTests` |
| 5 | `x0`–`x7` 里留着代码算出的地址时不算跳板 | `FarJumpTrampolineTests` |
| 6 | 驱逐连正在建的条目一起拿掉 | `EvictionDuringBuildTests` |
| 7 | 限解析深度、树高、展开大小、遍历步数与引用类型合计；484,748 个真实名字的取舍与文本不变 | `HostileCPlusPlusNameTests` |
| 8 | 两条 opcode 流共用有上限的 `DyldInfoSlotWalker`，C++ 类索引查同两张表；落在文件外的流不读 | `HostileDyldInfoStreamTests`、`MalformedPointerSlotsTests` |
| 9 | 基类子对象数设上限；再导出查找按库记下搜过的深度 | `HostileClassHierarchyTests` |
| 10 | 六处改用回绕加法或 `Int(exactly:)`；导出偏移经段换算，胖切片的已知问题一并修掉 | `UniversalSliceExportTests`、`HostileCacheHeaderTests`、`NegativeOffsetTests`、`HostileClassHierarchyTests` |
| 12 | 低于共享区起点的字当作没有 rebase | `HostileCacheHeaderTests` |

**剩下的**：

- 第 1 条：BSS 地址与另一个带内容的段（自定义段、dSYM 的 `__DWARF`）的文件偏移相同时，仍按文件偏移算。
- 第 6 条：被驱逐的构建接着跑时才开始建的别的 store 的条目，照样写回且没有认领者。
- 下游要跟着改的（都在 MachOSwiftSection `next`）：`resolvedDirectOffset(from:)` 与 `resolveDirectOffset(from:)` 约 54 处改传读取器；`ThunkTypeNodeBuilder.typeNodeFromMetadataRecord` 把 `resolveRebase` 的答案直接当读取偏移。swift-disassembler 也有几处 `resolvedDirectOffset(from:)`。下游没有对着这批改动编译过。
- 结构类发现（文档不符、异味、重复、死代码）除第 1 条顺带合并的段换算外都没动。

## 下一轮

- 改动集从 `03eeee8` 起算；先看 3.12.1 对 `MachOFixtureSupport` 的改动。
- 轮转从 `MachOFixtureSupport`（没改动的部分）、`MachOTestingSupport` 与两个 Umbrella 开始，它们本轮没有深审；其次是 `CPlusPlusSymbols` 与 `MachOKitExtensions` 里这轮没改动的文件（`TypeInfoScanner.swift`、`CPlusPlusSymbolName.swift` 等只读了相关片段）。
- 修上轮那类「构造输入」问题时，测试除了复现当时那一个输入，再加一个换写法的变体：本轮第 7、9、11 条都是上轮修复没堵全。
- 读 MachOKit 按 `Package.swift` 要求的最低版本读（本轮是 0.55.108）；`Package.resolved` 不进版本库，本地那份可能更旧（本轮是 0.55.107）。
