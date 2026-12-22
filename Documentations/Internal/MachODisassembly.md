# MachODisassembly

把一个函数的机器码用 Capstone 逐条解码，并给每条指令算出它的**地址操作数**（分支或调用的目标、`adr` / `adrp` 配补全指令算出的地址、载入读的地址、写入写的地址）以及这个地址落在哪（`AddressPlace`）。不认识任何一种语言：Swift 与 ObjC 的名字、消息发送、selector 由使用方补上。

- 状态：冻结，只修严重 bug、不再加能力，计划在 4.0.0 删除（`MachODisassembly` 删除时本包一并去掉 swift-capstone 依赖）。同层的 `MachOAddressResolution` 与 `ARM64InstructionDecoding` 不冻结。
- 来历：MachOSwiftSection 提案 [0118-function-catalog-and-annotated-disassembly](https://github.com/MxIris-Reverse-Engineering/MachOSwiftSection/blob/7d720dfb8ce8cab1001799e3c911bd74311f8486/Documentations/Evolutions/0118-function-catalog-and-annotated-disassembly.md)（函数清单与带注解的反汇编）第 2、3 步。照那边愿景「不依赖 Swift 元数据的新通用代码直接写进 MachOKitExtensions」，直接建在本包，没有先放在 MachOSwiftSection 再搬。随 3.6.0 发布。
- 依赖：[MachOCodeReferences](MachOCodeReferences.md)（函数表 `ImageFunctionTable`、寄存器跟踪 `RegisterFile`、落点 `CodeImageSet.place(ofUnslid:inImageAt:slotSectionNames:mayNameAString:)`）、[ARM64InstructionDecoding](ARM64InstructionDecoding.md)（判断一条指令写哪个寄存器、是不是分支）、swift-capstone 的 `Capstone`（只开 `AARCH64` trait）。本包因此多依赖 swift-capstone 与 capstone 两个包；只有用到这个模块的下游才会编译它们。
- 使用方：MachOSwiftSection 的 `CrossReferenceAnalysis`（`CrossReferenceAnalyzer.disassembly(of:)` 与注解文本）。
- 接口都是 `@_spi(Internals) public`：`FunctionDisassembler`、`DecodedInstruction`、`OperandAddress`、`FunctionDisassemblyError`。与 `MachOCodeReferences` 一样，发布过的接口到下一个大版本才删改，见 [README 的 Versioning 一节](../../README.md#versioning)。

## 解码

`FunctionDisassembler.instructions(ofFunctionAt:in:)` 从函数表取函数的字（`ImageFunctionTable.instructionPointer(at:count:)`，一次复制出来），每次调用新建一个 `Disassembler<AArch64>(mode: .appleProprietary, skipData:)`——它是 `~Copyable`、非 `Sendable` 的，不能存在 `Sendable` 的 `FunctionDisassembler` 上。传给 Capstone 的地址是未滑动的虚拟地址，`bl` / `adrp` 的操作数按它算，与 MachOSwiftSection `CapstoneThunkDecoder` 的约定相同。

- **`.appleProprietary` 必须开**：不开时 Capstone 在第一条 AMX 之类的 Apple 专有指令上停下，后面全丢。swift-capstone 7.0.0 没有「是否开 detail」的开关，沿用默认（结构化操作数照常可读）。
- **函数的范围**是函数表的起点到下一个起点（`end(ofFunctionAt:)`），函数之间的填充印在前一个函数末尾。起点直接在 `table.starts` 里二分查找，不经 `functionIndex(containing:)`：后者先要求地址落在 `__text` 里，而符号表会把起点放在 `__text` 之外——可执行文件的 `__mh_execute_header` 归在 `__text` 名下、值是 Mach header——扫描器照样读它（`instructionPointer(at:count:)` 只要求落在本镜像的某个段里），反汇编也照读。作为最后一个起点却在 `__text` 末尾之后的，没有长度，得到空数组，与扫描器跳过它一致。起点不是函数表里的起点时抛 `noFunctionStart`；字读不到时抛 `unreadableInstructions`；Capstone 构造失败抛 `decoderUnavailable`，Capstone 的错误只转成文字，不把它的类型露在接口上。
- **函数表必须出自反汇编器自己的镜像集**（或在同一下标放着同一个镜像的镜像集）：操作数地址落在哪，是按 `table.imageIndex` 到 `images` 里查的，拿另一个镜像集的表会静默查到别的镜像。`CodeImage` 没有身份，按路径、header 地址与 slide 三项核对，不符或下标越界抛 `functionTableOfAnotherImageSet`（`FunctionDisassemblerTests.aTableOfAnotherImageSetIsRefused`）。

## `.long` 的规则

一个字印成 `.long 0x…`（`DecodedInstruction.dataMnemonic`，`isData == true`，操作数是八位小写十六进制，与 `otool` 印它解不出的字一致）有三种情况：

- 落在 `LC_DATA_IN_CODE` 范围里（`table.isInDataInCode(_:)`）。这些字**不交给 Capstone**：data-in-code 范围之外的连续字一次解完，范围里的逐个印 `.long`。
- Capstone 把它当数据跳过（`skipData`），或解成架构不允许的指令（`isIllegal`）。`otool` 会把后一种印成指令，这里不同。解码在它后面继续。
- Capstone 中途停下、没有解到一段的末尾时，剩下的字补成 `.long`。

cache 镜像的 `LC_DATA_IN_CODE` 是空的，所以 cache 里放在 `__text` 中的数据表会被当成指令解（多半是一串 `udf`）；这要看控制流才能认，不在本模块的范围里。造 data-in-code 的汇编 fixture 要写 `.subsections_via_symbols`，否则 ld-prime 写出的 `LC_DATA_IN_CODE` 是空的（`DisassemblyFixture`）。

## 地址操作数

`OperandAddressTracking` 按指令顺序走一遍函数（data-in-code 的字跳过，与扫描器相同），用 `RegisterFile` 记每个寄存器里是不是一个已知地址。地址本身取 Capstone 算好的值（最后一个立即数操作数，或字面量载入那个没有 base 的 `mem` 操作数的位移），寄存器里的地址也由它们得来。

| 角色 | 什么时候给 |
|---|---|
| `.callTarget` | `bl` 的目标 |
| `.branchTarget` | `b`、`b.cond`、`cbz` / `cbnz`、`tbz` / `tbnz` 的目标 |
| `.materialized` | `adr` 算出的地址；`add` / `sub xD, xN, #imm` 在 `xN` 是已知地址时算出的地址 |
| `.load` | 白名单里的载入（`ldr*`、`ldur*`、`ldp` / `ldpsw` / `ldnp`、`ldraa` / `ldrab`、acquire 与 exclusive 系列），基址寄存器是已知地址、没有 index 时：基址加位移，post-index 时是基址本身 |
| `.store` | 对应的写入（`str*`、`stur*`、`stp` / `stnp`、`stlr*` / `stlur*`、exclusive 系列），规则同上：写入的变量 |
| `.literalLoad` | 没有 base 也没有 index 的 `mem` 操作数（字面量 `ldr` / `ldrsw` / `prfm`）：它自己的地址 |

- **`adrp` 本身不出地址操作数**，只把页地址记进寄存器；补全它的那条（`add`、载入、写入）才带——扫描器把引用记在补全的那条指令上，两边才对得上。
- 不算的：既读又写的原子指令（`ldadd`、`swp`、`cas`）、预取、带 index 寄存器的访问、按向量长度计位移的 SVE 访问（`mul vl`）。
- 载入的范围比扫描器宽：扫描器只看它关心的几种载入，这里凡是白名单里、基址已知的载入都带地址（`ldp`、`ldrb`、向量 `ldr`）。写入只出地址，不改寄存器，回写基址的照扫描器对其他指令的规则作废那个寄存器。
- `bl` 与 `blr` 之后作废调用者保存的寄存器（`clobberCallerSavedRegisters`）。
- **减法算出的地址不按字符串命名**，与扫描器的规则相同（`ReferenceScanner.noteAddress` 的 `mayNameAString`）：Swift 把大字符串常量存成「地址减 32」，`sub xD, xN, #0x20` 算出的地址落在字符串节里、常常正好是另一个字符串的中段，读成字符串就会把别的字符串的尾巴注在这一行上（2026-12-07 用户试用时在 Foundation 的 `JSONDecoder.decode<A>(_:from:)` 里看到）。前一条 `add` 已经注了这个常量。地址照常带出，落点按没有最近符号的数据读（`TrackedOperandAddress.mayNameAString`）：扫描器对这种地址什么都不记，字符串节里的符号也说明不了它——Foundation 的 `__cstring` 里有个本地符号 `_openingStrengthForQuoteCharacter.doubleStrengths`，按最近符号读会注成它加 `0x2cd5`。

**分支状态的规则是从扫描器复制来的。** 向前分支把寄存器快照带到目标、汇合处取交集（`meet`），循环头（有向后分支指向的地址）和「前一条是无条件转移、又没有分支指向这里」的地方作废调用者保存的寄存器——这几条在 `ReferenceScanner` 里是 `private` 的热路径代码。`OperandAddressTracking` 照原样复制了一份（注释标明对应的扫描器方法），没有为了复用去动扫描器：扫描器一次扫整个 cache，只认少数指令，还会提前丢掉没有识别器认领的地址（`ReferenceScanner` 的 `noteAddress`），而反汇编每条指令都要一个结果、一次只解一个函数，单独走一遍更简单，也不拖慢整 cache 扫描。两份的一致由 MachOSwiftSection 的 `DisassemblyScanAgreementTests` 守住：本机 AppKit 抽约 400 个函数，扫描的每条引用都落在一条解码出的指令上、直接调用的目标两边相同、扫描器经寄存器认出的引用在反汇编里有同一个地址；另在测试里直接跑 `ReferenceScanner`、挂一个监视所有地址的探针会话，逐条比两边由寄存器算出的地址，并用一个手写汇编的 fixture 分别练汇合（两路不同、两路相同）、循环头、不可达指令与跨调用五条规则：**改扫描器的分支、汇合或作废规则时，要同步改这里**，否则那个测试会变红。

## 落点

每个地址操作数问 `CodeImageSet.place(ofUnslid:inImageAt:slotSectionNames:mayNameAString:)` 落在哪：

- **先在本镜像里查**；本镜像里是 `.unmapped`、**且本镜像在 dyld shared cache 里**（`CodeImage.isInSharedCache`）时，**再在全集里查**：cache 的镜像共用一个未滑动地址空间，cache 镜像的调用会落到别的镜像，或落到镜像之间的 stub island 与 cache 共用的桩上。其余镜像——独立文件，以及进程里不在 cache 中的镜像——各有各的未滑动地址空间，大多都链接在 0，本镜像的段之外的地址在别的镜像里恰好也有东西，那是巧合，不是它要去的地方，所以不回退，照实说 `.unmapped`（`anAddressPastAStandaloneFileIsReadInNoOtherFile`：两个都链接在 0 的库，一个向前跳 1 MB 跳出自己，另一个的 `__bss` 恰好盖住这个地址，回退时会被说成后者的数据）。
- 同一次调用里按地址记住落点：一个函数的循环、对同一个函数的多次调用会反复算到同一个地址。缓存的键还带着「能否命名字符串」：减法算出的地址可能正是另一条 `add` 算出的某个字符串的起点，两者共用一个缓存项，先到的那个就会决定另一个的落点。
- **`mayNameAString`**：为假时，字符串节里的地址读成没有最近符号的数据，既不读成字符串，也不找最近的符号；只有减法算出的地址这样问。
- **`slotSectionNames`**：除了 GOT 与懒指针，哪些节里的字算指针槽。`__objc_selrefs`、`__objc_classrefs` 这类节是语言层的知识，核心不认名字，由使用方传进来（MachOSwiftSection 传 `objectiveCSlotSectionNames`，与它的地址符号化用同一组）；不传时这些地址落在 `.data` 上，同一个地址在反汇编与符号化里就会说成两种东西。

## 不认识任何一种语言

本模块与 `MachOCodeReferences` 守同样的源码规则：不写 `objc_` / `swift_` 开头的字面量，只经 `CrossReferenceMemory` 与函数表读镜像内存，不写地址掩码常量。`SourceScanTests` 把 `Sources/Analysis/MachODisassembly` 列进扫描的模块（至少 3 个文件，少于这个数说明扫描找错了地方），`theScansReadTheDisassembly` 确认扫描确实看到了 `FunctionDisassembler.swift`。

## 测试

`MachODisassemblyTests`：

- `FunctionDisassemblerTests`（`DisassemblyFixture` 汇编出的库）：fixture 函数的每条指令都解出来，助记符序列与 `otool -tv` 逐条相同；data-in-code 的字印 `.long`；解不出的字印 `.long` 且之后继续解；AMX 指令能解（只验了 Capstone 一侧：Xcode 27.2 的 `otool` 与 `llvm-objdump` 都把它印成 `.long` / `<unknown>`）；不是函数起点的地址被拒；可执行文件在 `__text` 之前的起点（`__mh_execute_header`）照解，在 `__text` 末尾之后的最后一个起点得到空数组。
- `OperandAddressTrackingTests`（`OperandAddressFixture`）：`adr` 直接是 `.materialized`、`adrp` 配 `add` 是 `.materialized`、配载入是对槽的 `.load`、写入带 `.store`、字面量载入与字面量 `prfm` 带自己的地址（`.literalLoad`）、调用与分支取 Capstone 的目标、调用作废调用者保存的寄存器、无条件转移之后没有分支指向的指令作废调用者保存的寄存器、汇合点只留各路一致的、每个地址都有落点、减法算出的地址不按字符串、也不按字符串节里的符号命名，而同一地址经 `add` 照样命名（不论谁先到）、语言层的槽节读成槽、独立文件跳出自己的地址不去别的文件里找（`OverlappingFilesFixture`）。
- `OperandAddressCacheTests`（本机有 dyld shared cache 时跑）：CoreFoundation 里每隔 count/100 个函数取一个，每条 `bl` 都是 `.callTarget`，落点都不是 `.unmapped`。

Capstone 与 `otool -tV` 的整镜像对拍在 swift-capstone 的 `OtoolAgreementTests`（按需运行，说明见那边的 `Documentations/Internal/OtoolAgreement.md`）：八个样本、约 930 万个字，地址操作数差异为 0；对拍用的引擎设置与本模块相同（`.appleProprietary` 加 `skipData`），并单独数「otool 解得出、Capstone 标为 illegal」的字——本模块把这种字印成 `.long`，不为 0 时注解汇编会丢指令，对拍因此失败；2026-12-07 实测为 0。
