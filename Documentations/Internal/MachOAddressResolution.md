# MachOAddressResolution

从 Mach-O 文件里离线读出「一次调用最终落到哪」所需的几样东西：一个镜像的地址空间（`ImageAddressSpace`）、调用途经的跳板链（`StubChainResolver`）、任意指针槽里装着谁（`SlotResolver`）、dyld shared cache 里某个地址属于哪个镜像（`CacheImageLocator`），以及 `MH_FILESET` 里某个地址属于哪个子镜像（`FilesetImageLocator`）。不认识 Swift、ObjC 的任何元数据。

- 来历：MachOSwiftSection 提案 0097 把它从那边的 `SwiftThunkAnalysis` 抽成 `CodeAddressResolution`，accessor thunk 读取与交叉引用的文件模式共用；提案 [0098 move-cross-reference-layers](https://github.com/MxIris-Reverse-Engineering/MachOSwiftSection/blob/next/Documentations/Evolutions/0098-move-cross-reference-layers.md) 把它搬来本包，改名 `MachOAddressResolution`，随 2.0.0 发布。
- 依赖：MachOKit、`MachOKitExtensions`、`MachOReading`（`MachOFile.readElements`）、[ARM64InstructionDecoding](ARM64InstructionDecoding.md)（跳板形状）、FrameworkToolbox 的 `OSToolbox`（只为 `Mutex`）。
- 使用方：本包的 [MachOCodeReferences](MachOCodeReferences.md)（文件模式）；MachOSwiftSection 的 `SwiftThunkAnalysis`（`MachOThunkEnvironment` 经它读槽、读桩、找 cache 镜像）与 `SwiftDeclarationRendering`（导出表偏移换地址）。
- 接口都是 `@_spi(Internals) public`，只给这些使用方用；发布过的接口到下一个大版本才删改，见 [README 的 Versioning 一节](../../README.md#versioning)。

## 五个类型

| 类型 | 做什么 |
|---|---|
| `ImageAddressSpace` | MachOSwiftSection 口径的 offset 与虚拟地址互换（含高半区 bit-63 符号值与 zerofill BSS 尾部）；段范围判断「在不在本镜像」；分离可执行代码区间 `executableRanges` / `isExecutableAddress(_:)`（覆盖 `__TEXT_EXEC`、`__TEXT_BOOT_EXEC`、`__KLD` 与无节可执行段）；符号表 `n_value`、导出表相对 mach header 偏移各自换成地址 |
| `CacheImageLocator` | cache 里按地址找镜像（按 `imageInfos` 的加载地址二分），按路径懒打开并保留；镜像导出表里某个地址是哪个名字 |
| `FilesetImageLocator` | `MH_FILESET`（如 macOS 11+ / iOS 16+ kernelcache）里按全部子镜像非 `__LINKEDIT` 段范围建二分索引，按虚拟地址或 bundle ID 懒打开并缓存子 `MachOFile`，并提供跨子镜像的 `isCode(_:)` 判断 |
| `StubChainResolver` | 读一个地址上的跳板（GOT 桩、ld64 改写的桩、stub island、iOS 27 设备 cache 的远跳、27 的 cache 共用 selector 桩），给出这一跳（`Hop`）；或者从一个地址起一路跟到终点，记下每一跳 |
| `SlotResolver` | 任意指针槽里装着谁：bind 给符号名，rebase 给未滑动的目标地址（fileset 子镜像相对外层 fileset `__TEXT` 基址换算，经单页 chained fixups 解析不展开全表）。GOT、auth GOT、ObjC 的各类引用槽、ivar 偏移变量共用，哪个节算哪种槽由调用方说 |

## 关键契约

- **地址的口径**：cache 镜像的 offset 是「未滑动虚拟地址减 `sharedRegionStart`」，不是文件偏移；另外三种口径看着能用却会算出邻居镜像里的地址。来龙去脉写在 `ImageAddressSpace` 的文档注释里。cache 镜像的 offset 换算对整个 cache 都答得出，「在不在本镜像」只能用 `containsAddress(_:)` 的段范围判断。
- **导出表的偏移相对 mach header**：一律经 `address(forExportedSymbolOffset:)` 换算，dylib、可执行文件、cache 镜像通用。
- **槽先看 bind 再看 rebase**：独立文件的导入是 bind，给的是名字；`MachOKitExtensions.resolveRebase(fileOffset:)` 对 cache 镜像答的是「目标减 `sharedRegionStart`」、对独立文件答的是「相对首选加载地址的偏移」（链式 fixup 存的就是它），`SlotResolver` 统一换成未滑动地址（独立文件按 `__TEXT` 加偏移，`ImageAddressSpace.address(forHeaderOffset:)`）。可执行文件的 `__TEXT` 在 0x100000000，把偏移直接当地址用会解错 4 GiB（MachOSwiftSection 0097 修过一次，回归测试在那边的 `FileModeTests`）。独立文件里绑到自己导出符号的 bind（self-bind）在这里只是名字，换成地址是交叉引用文件模式的事。
- **没有链式 fixup 的文件，bind 名字来自 `LC_DYLD_INFO` 的三条 opcode 流**：bind、weak-bind 与 lazy-bind 一起进 `MachOFile` 上同一张按文件偏移的表（`MachOFile+.swift` 的 `makeDyldInfoBindsByFileOffset()`），`resolveBind`、`isBind`、`resolveSelfBind` 都查它。部署目标 macOS 11 及更早的二进制，调别的镜像的函数走 `__stubs` → `__la_symbol_ptr`，这些槽只有 lazy-bind 流写名字：bind 流里没有它们，rebase 流只把它们指回本镜像的 stub helper。漏读 lazy-bind 流时，这类桩一个名字也叫不出（UTM、LinearMouse 这类 app 上连 `swift_getWitnessTable` 都认不出）。lazy-bind 流是一串各自独立、以 `BIND_OPCODE_DONE` 结尾的记录，每条从 dyld 的初始状态读起。
- **没有链式 fixup 的文件，rebase 槽由 `LC_DYLD_INFO` 的 rebase 流决定，答案的含义与链式 fixup 一致**：`MachOFile+.swift` 的 `makeDyldInfoRebaseTargetsByFileOffset()` 照 dyld 的解释器（`RebaseOpcodes::forEachRebase`）把 rebase 流读成一张按文件偏移的表，与 bind 的表一样存在文件的缓存存储里，`resolveRebase(fileOffset:)` 查它。这类槽在文件里直接存着目标的未滑动地址，表里记的是它减去首选加载地址（`__TEXT` 的地址），与 dyld 的 `forEachRebaseLocation` 算法相同，所以 `SlotResolver` 对两种文件用同一种换算。只收 rebase 流列出的、类型为 `REBASE_TYPE_POINTER`、存的不是 0 的槽；别的偏移照旧答 `nil`，不把任意数据当指针。流是二进制给的输入，照 dyld 的校验（`RebaseOpcodes::valid`）处理：没设段、段号越界、槽不全在段的文件内容里的一律不收，重复类 opcode 走到段尾就停（否则 2^40 的次数会空转）。漏读这条流时，MachOSwiftSection 的 accessor thunk 读取在 LinearMouse 上丢了 46 处、Ducky 2 处、UTM 1 处（本镜像常量 metadata 的描述符指针、`dispatch_once` block 的 invoke 指针）。交叉引用的文件模式（`FileCrossReferenceMemory`）以前对这类文件自己把槽的原值加 slide 当地址，连不是指针的数据也读成地址；现在两种文件都只认 fixup 列出的槽。
- **两种 opcode 流都经 `DyldInfoSlotWalker` 走槽**（2026-12-26 体检第 8 条）：段偏移、重复次数、跳过量和段自称的大小都来自二进制。只交出整个落在段内、也落在文件内的槽（段的大小按文件的实际字节数截断）；一串重复遇到第一个不合格的槽就停；一条流走过的槽数达到文件的字数就整条停下——链接器对每个槽只写一次，而畸形的流可以让步长回绕成 0、停在原地 2^60 次，或把同一段反复走十万遍。段的字段读 `layout` 原值，MachOKit 的 `Int` 取值器遇到不小于 2^63 的值会 trap。`HostileDyldInfoStreamTests` 钉住。
- **rebase 的目标可以带顶字节**：Swift 字符串对象的指针置着最高位，链式 fixup 把它放在 `high8`、opcode rebase 的槽原样存着，`resolveRebase` 答出的偏移因此可以不小于 2^63。`SlotResolver` 按位模式换成 `Int` 交给地址换算（换算用回绕加法，加回来就是带顶字节的地址）；以前用 `Int(_:)` 换，两种文件上都会 trap，读 LinearMouse、Ducky 的全部 rebase 槽时撞上。
- **跳板按形状认，载入之后必须紧跟经同一寄存器的跳转**：开头是 `adrp; ldr` 的普通函数（读一个 Swift 字段偏移的 getter 就是）在前两条指令上和 GOT 桩一模一样，回归测试在 MachOSwiftSection 的 `ARM64TrampolineTests.aFunctionLoadingAGlobalIsNoSlotStub`。
- **链的长度有上限**：`StubChainResolver.maximumHops` 是 8（一般一跳，每跨一个 subcache 多一跳）。`hops(from:isDestination:followSlot:)` 的 `isDestination` 让调用方在已知的函数起点停下，`followSlot` 由调用方决定怎么解一个槽。cache 共用的 selector 桩是链的终点：它把 selector 字符串的地址放进 `x1`，`Hop.registerSettingStub` 记下寄存器号与常量；这个常量是 selector 由 ObjC 层解释，本模块不认识 selector。
- **自己不做按镜像缓存**：`CacheImageLocator` 内部用一把锁保护已打开镜像与导出名表；按镜像共用一个 locator 是调用方的事（MachOSwiftSection 的线程读取器把它放在 `thunkResolution` 组的 `SharedCache` 里，见 [SharedCache.md](SharedCache.md)），本模块因此不依赖 `MachOCaches`。

## 测试

`MachOAddressResolutionTests`（只在带 dyld shared cache 的 arm64 进程里跑，拿进程里 dyld 已经 rebase、bind 过的内容当标准答案）：

- `stubChainCarriesTheSelectorRegisterConstantOfACacheSharedSelectorStub`：AppKit 文件里经 cache 共用 selector 桩的调用，`x1` 的常量在文件里读出的 selector，与进程内存里同一地址（加上 cache 的 slide）上的字符串一致（核对 50 处）。搬来之前它对照的是 MachOSwiftSection 分析器在同一条指令上认出的发送。
- `stubChainRecordsEveryStubIslandHop`：iOS 26.3 设备 cache 的 SwiftUI，经 stub island 的调用一百条以上，每一跳都从上一跳的终点开始，链停在不是跳板、落在某个镜像里的地址上。卷上没有这个 cache 时跳过。
- `FarJumpTrampolineTests`：远跳往高、往低各一条，指令取自 iOS 27.0 设备 cache；十七种只是长得像的代码都不认；`stubChainFollowsAFarJumpToTheFunction` 从归档的 iOS 27.0 cache 里读 AudioToolbox 的一处，一跳落进 libc++abi，卷上没有时跳过。
- `slotResolverMatchesTheProcessForEveryGlobalOffsetTableSlotOfAppKit`：AppKit 的每个 GOT 与 auth GOT 槽，文件里解出的目标等于进程里的指针去掉签名（`InProcessContext.addressMask`）、减去 slide；其中有指向 AppKit 自己的（类对象）。
- `cacheImageLocatorFindsTheImageAnAddressLiesIn`：AppKit 与 libobjc 的 `__TEXT` 里的地址找回各自的镜像。

`LazyBindSlotTests`（现编一个部署目标 macOS 11、`-interposable` 的 C dylib，经 `LC_DYLD_INFO_ONLY` 懒绑定 `malloc`、`free`、`puts` 和自己导出的函数）：每个 lazy 槽经 `SlotResolver` 叫出名字，绑到自身的那个经 `resolveSelfBind` 解到导出地址，`__stubs` 里每个桩一跳到槽后都有名字。`InstalledAppLazyBindTests` 对本机装着的 LinearMouse、UTM（主机切片仍是 lazy bind 时才跑）核对 MachOKit 解出的每个 lazy 槽与每个桩。

`OpcodeRebaseSlotTests`（现编同一份 C 源码的两个可执行文件，一个部署目标 macOS 11、`-no_fixup_chains`，一个 macOS 13、链式 fixup；可执行文件的 `__TEXT` 在 0x100000000，偏移与地址差 4 GiB，两种口径一混就红）：两种文件里指向本镜像数据与函数的槽（含一个置着最高位的），`resolveRebase` 都答「目标减 `__TEXT`」，`SlotResolver` 都给出目标地址；存着像地址的数、却没有 fixup 的字答 `nil`；改写过的畸形 rebase 流（段号越界、偏移回绕、2^40 次重复）不 trap、不空转，段尾之外的不收。`InstalledAppOpcodeRebaseTests` 对本机装着的 LinearMouse、Ducky（主机切片仍靠 rebase opcode 时才跑）拿 MachOKit 自己展开的 `rebases` 当对照，核对每个指针槽。MachOCodeReferences 那边的 `OpcodeRebaseMemoryTests` 核对文件模式的内存读法与此一致。

`FilesetAndInstructionDecodingTests`（合成高半区 `MH_FILESET` 与独立内核 fixture）：核对 `ImageAddressSpace` 分离 `__TEXT_EXEC` 可执行段、bit-63 符号值换算与 zerofill BSS 尾部不与后续段碰撞；核对 `FilesetImageLocator` 跨子镜像归属与 `isCode(_:)`、`SlotResolver` 对 fileset 子镜像的 rebase 换算，以及 `ARM64InstructionWord` 新增的 `moveWideImmediate` / `moveRegisterAnyWidth` / `orrImmediate` / `store` 解码。

要 MachOSwiftSection 的 SymbolTestsCore 夹具的 `slotResolverResolvesStandaloneBinds` 留在那边（`StandaloneBindSlotTests`）；accessor thunk 读取经本模块的结果由那边的 `SwiftThunkAnalysisTests` 全套守着。
