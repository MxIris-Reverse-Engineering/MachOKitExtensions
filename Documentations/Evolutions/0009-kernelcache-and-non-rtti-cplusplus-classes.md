# 0009 - Kernelcache 解析与无 RTTI C++ 类恢复（跨仓：MachOKit、MachOKitExtensions、MachOKernelCache）

- **状态**: Implemented
- **作者**: JH
- **创建日期**: 2026-12-21
- **最后更新**: 2026-12-22
- **所属愿景**: 无
- **关联提案**: [0004-split-symbol-language](0004-split-symbol-language.md)、[0006-cplusplus-class-hierarchy](0006-cplusplus-class-hierarchy.md)
- **实现分支 / PR**: `feature/kernelcache-and-non-rtti-cplusplus-classes`（跨 `MachOKit`、`MachOKitExtensions` 与新建私有仓库 `MachOKernelCache`）
- **配套文档**: [CPlusPlusClasses.md](../Internal/CPlusPlusClasses.md)、[MachOAddressResolution.md](../Internal/MachOAddressResolution.md)、[ARM64InstructionDecoding.md](../Internal/ARM64InstructionDecoding.md)、[SharedCache.md](../Internal/SharedCache.md)、[SymbolIndex.md](../Internal/SymbolIndex.md)（与本次改动同批更新）
- **网页版**: `0009-kernelcache-and-non-rtti-cplusplus-classes.html`

## 摘要

打通现代 Apple kernelcache（`MH_FILESET`、IMG4/IM4P 压缩容器及带 chained fixups 的独立内核/kext）的读取、符号解析与无 RTTI（Run-Time Type Information，运行时类型信息）C++ 类/虚表恢复。底层纯 Mach-O 能力落在 `MachOKit`，通用高位内核地址适配与类提供者扩展点落在 `MachOKitExtensions`，容器解包、多镜像容器与 IOKit `OSMetaClass` / 内核虚表恢复收口在新建私有库 `MachOKernelCache`，供 `RuntimeViewer` 与未来的 `Machina` 直接消费。

## 动机

`MachOKitExtensions` 已通过 [0006-cplusplus-class-hierarchy](0006-cplusplus-class-hierarchy.md) 支持从 Itanium RTTI 与虚函数表恢复 C++ 类与继承关系，但面对 Apple 内核镜像与 kernelcache 时，整条链路在四处卡死：

1. **容器层无法打开**：磁盘与固件中的 kernelcache 普遍由 IMG4/IM4P（ASN.1 DER 编码）封装并经 LZFSE（`bvx2`）或 LZSS（`complzss`）压缩，`MachOKit` 无法直接识别。
2. **文件集子镜像与高位地址崩溃或错位**：
   - 现代 macOS 11+ / iOS 16+ 的 kernelcache 解压后是 `MH_FILESET`，内含数百个子镜像（内核 + kext），它们的段与符号表偏移均相对外层文件起点 0，但 Mach header 位于各自 `LC_FILESET_ENTRY.fileoff`；用现有 `MachOFile(url:headerStartOffset:)` 打开子 kext 会把偏移重复叠加。
   - 内核虚拟地址位于高半区（arm64e `0xfffffe00...`、x86_64 `0xffffff80...`，高于 `Int.max`）：`FilesetEntryCommand.virtualMemoryAddress` 直接 `numericCast` 触发 trap；`MachORepresentable.stripPointerTags(of:)` 套用用户态掩码把高 16 位清零；`MachOKitExtensions` 的 `SymbolValueOffsetConverter`、`ImageAddressSpace`、`ImagePointerSlots` 遇负 `Int` 符号值直接丢弃。
3. **内核关闭了标准 RTTI，现有扫描器产出为 0**：XNU 与 kext 以 `-fno-rtti` 编译。实测本机 macOS 27 arm64e kernelcache（345 个镜像）中标准 `__ZTI` RTTI 为 **0**，但包含 403,295 个 C++ 符号、8,246 个 `__ZTV` 虚表符号与 3,780 个 `gMetaClass` 符号，必须依靠 IOKit `OSMetaClass` 构造器静态分析与无 RTTI `__ZTV` 扫描才能还原继承树、对象大小与虚表。
4. **核心解析需独立复用**：除 `RuntimeViewer` 外，新逆向 IDE `Machina` 同样需要加载与分析 kernelcache，核心解析必须留在 `MachO*` 库层，不能塞进单个 App。

## 前期调研

### 现状代码怎么走的

- **`MachOKit`**（分支 `next`，tag `0.55.103`）：
  - `Sources/MachOKit/LoadCommand/FilesetEntryCommand.swift:22-29`：`virtualMemoryAddress` 用 `numericCast(layout.vmaddr)`，遇高半区地址 trap；无 `UInt64` 访问器。
  - `Sources/MachOKit/LoadCommand/Model/Section+Data.swift:14-48`：使用 `Int` 版 `address` 与 `virtualMemoryRange`，高半区段返回 `nil`。
  - `Sources/MachOKit/Protocol/MachORepresentable.swift:1016-1047`：`stripPointerTags(of:)` 对 arm64/x86_64 一律按 `0x00007FFFFFFFFFFF` 或 `0x0000000FFFFFFFFF` 截断，破坏内核高半区地址并导致 `MachOFile.fileOffset(of:)` 失配。
  - `Sources/MachOKit/MachOFile.swift:58-165` 与 `779-850`：`headerStartOffset` 会加到 `__LINKEDIT`、`Section.offset`、cstring 等所有读偏移上；`headerStartOffsetInCache` 仅绑定 `DyldCache`，无面向 `MH_FILESET` 的父子镜像模型。
  - `Sources/MachOKit/MachOFile+DyldChainedFixups.swift:165-215` 与 `Model/DyldChain/DyldChainedFixupPointer.swift:104-170`：已支持 `DYLD_CHAINED_PTR_64_KERNEL_CACHE`（format 8，4 字节步长）与 `DYLD_CHAINED_PTR_ARM64E_KERNEL`（format 7，4 字节步长），但仅支持整段遍历 `pointers(of:in:)`，无按文件偏移区间/页遍历的接口。
- **`MachOKitExtensions`**（分支 `main`，3.8.0+，仅 Apple 平台）：
  - `Sources/Core/MachOKitExtensions/MachORepresentableWithCache.swift:103-155`：`MachOTargetIdentifier` 只有 `file` / `uuidFile` / `versionedFile` / `dyldCacheImage` / `image`；`address(forOffset:)` 对非 dyld cache 文件读取 `loadCommands.text64?.virtualMemoryAddress`（`Int`，高半区 trap），且错误假定子镜像所有段与 `__TEXT` 连续。
  - `Sources/Core/MachOKitExtensions/MachORepresentableWithCache+.swift:17-57`：同样存在用户态 `vmaddrMask` 截断。
  - `Sources/Symbols/MachOSymbols/SymbolValueOffsetConverter.swift:60-74`：`guard value >= 0 else { return value }` 直接放过所有 bit 63 = 1 的内核符号值。
  - `Sources/Symbols/MachOSymbols/SymbolSweep.swift:139-151`：export trie 偏移叠加 `machO.startOffset`，未按 fileset 子镜像的段映射换算。
  - `Sources/Analysis/MachOAddressResolution/ImageAddressSpace.swift:52-157`：`address(forSymbolValue:)` 拒绝 `symbolValue < 0`；`isInTextSegment` 仅检查 `segmentName == "__TEXT"`，而内核机器码位于 `__TEXT_EXEC` / `__TEXT_BOOT_EXEC` / `__KLD`。
  - `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/ImagePointerSlots.swift:77-95` 与 `BaseClassLocator.swift:125-268`：`Int(exactly: address)` 跳过全部高半区 section；`isCode` 仅检查 `__TEXT`；`BaseClassLocator` 只知道进程内、dyld shared cache 与独立文件依赖，无 fileset 跨 kext 路由。
  - `Sources/Symbols/MachOSymbols/SymbolLanguageRegistry.swift`：已有成熟的线程安全注册表 + `generation` 失效机制 + 外部包经 `__attribute__((constructor))` 自动注册先例。
  - `Sources/Analysis/ARM64InstructionDecoding/ARM64InstructionWord.swift` 与 `MachOAddressResolution` **不冻结**（仅 `MachOCodeReferences` / `MachODisassembly` 冻结并计划在 4.0.0 移除），可直接复用。

### 前人怎么做的

- **Apple OSS `dyld`（`/Volumes/AppleOSS/distribution-macOS/dyld/kernel-collection-builder/`）**：`AppCacheBuilder.cpp` 与 `KernelAdjustDylibSegments.cpp` 将子 kext 的所有段与 `LC_SYMTAB` 重写为相对外层 `MH_FILESET` 起点 0 的文件偏移，并将所有数据指针统一收入外层 `LC_DYLD_CHAINED_FIXUPS`（`DYLD_CHAINED_PTR_64_KERNEL_CACHE`），target 为相对外层最低段 `__TEXT.vmaddr` 的偏移。
- **Apple OSS `xnu`（`/Volumes/AppleOSS/distribution-macOS/xnu/libkern/libkern/c++/OSMetaClass.h`）**：`OSObject` 虚表因 `APPLE_KEXT_VTABLE_PADDING` 在 macOS 与 iOS 上偏移不同，`getMetaClass()` 槽位索引不可硬编码；每个类的 `gMetaClass` 位于零初始化 `__DATA,__common`/`__bss`，必须在启动期由 `__mod_init_func` 调用 `OSMetaClass::OSMetaClass(this, className, superClass, classSize)` 动态初始化并写入元类虚表指针。
- **`Siguza/iometa`（MPL-2.0 with Exhibit B，C 命令行工具）**：覆盖历代 arm64 kernelcache 形态，核心算法是通过 `OSMetaClass` 构造器参数静态模拟还原类/父类/对象大小，再通过 `getMetaClass()` 反查主虚表。因协议条款且为无库 API 的 CLI，仅借鉴算法思路、全部以纯 Swift 自研。

### 验证过什么（含小实验）

- **小实验 1：外层 `LC_DYLD_CHAINED_FIXUPS` 规模** —— 做法：解压本机 `/System/Volumes/Preboot/.../kernelcache`（IMG4/IM4P/LZFSE `bvx2`，33.2 MB → 118.9 MB `MH_FILESET`，345 个镜像）并遍历外层全部 fixup 链；结论：总计 **1,053,473 个指针**（`__DATA_CONST` 816 页 1,030,803 个、`__DATA` 259 页 22,670 个、`__DATA_SPTM` 0 个，全部 `format = 8`、`cacheLevel = 0`），绝不可全量缓存进 `[Int: DyldChainedFixupPointer]` 字典，必须按段/页区间扫描；证据：内存只读 Python 探针 → `Total chained fixup pointers: 1053473 walked in 1.133s`（未建分支，只读调研）。
- **小实验 2：`OSMetaClass` 构造器与 `metaVtable` 恢复率** —— 做法：在解压后的 118.9 MB kernelcache 上定位 `com.apple.kernel` 的 `__ZN11OSMetaClassC2EPKcPKS_j` 与 6 参 zone 重载，用极简 ARM64 寄存器追踪（`ADRP`/`ADR`/`ADD`/`SUB`/`MOVZ`/`MOVK`/`MOV`/`ORR imm`/`LDR`/`STR [x0]`/`BL`/`B` + 4 指令 stub 跳板解析）扫描 3,254 个 `__mod_init_func`（跟随最多 2 层内部 `bl`）；结论：耗时 **90 ms**，恢复 **3,829 个类（0 失败）**，命中 **3,744/3,780（99.05%）** 符号表 `gMetaClass` 并多找出 85 个无符号隐藏类，同步通过 `str [x0]` 恢复 **3,763/3,829（98.3%）** 元类虚表（3,674 个精确匹配 `__ZTV+16`）；剩余 36 个未命中源于更深 helper/条件分支，改为直接扫描代码段所有对构造器及其 stub 的 `bl`/`b` 调用点可覆盖全集；证据：内存只读 Python 探针 → `Depth-2 scan in 0.090s: recovered=3829, gMetaClass overlap=3744/3780 (99.05%), metaVtable recovered=3763/3829 (98.3%)`（未建分支，只读调研）。
- **小实验 3：`getMetaClass()` 主虚表关联与非 `OSObject` 虚表分布** —— 做法：从 `__ZTV8OSObject` 动态定位 `getMetaClass()` 为 `slot[7]`，对全镜像 8,246 个定义态 `__ZTV` 符号反解 `slot[7]` 返回值；结论：3,773 个为元类虚表，**3,756 个**精确命中已知 `gMetaClass`（近 100% 关联主虚表），其余 **717 个**为非 `OSObject` 普通 C++ 虚表，验证了 `OSMetaClass` + 有符号 `__ZTV` 双路互补的必要性；证据：内存只读 Python 探针 → `Of 8246 __ZTV symbols: MetaClass vtables=3773, matched via getMetaClass()=3756, non-OSObject/other=717`（未建分支，只读调研）。
- **独立内核与独立 `.kext` 实测** —— `/System/Library/Kernels/kernel.release.t6000`（arm64e `MH_EXECUTE`）使用 `LC_DYLD_CHAINED_FIXUPS`（`DYLD_CHAINED_PTR_ARM64E_KERNEL`，format 7，4 字节步长，3,662 个 C++ 符号，0 个 `__ZTI`）；`/System/Library/Kernels/kernel`（x86_64 `MH_EXECUTE`）无 chained fixups；`/Library/Extensions/SoftRAID.kext`（x86_64 `MH_KEXT_BUNDLE`）使用经典 `LC_DYSYMTAB` 的 `extreloff`/`locreloff` 重定位。

## 提议方案

按职责分为三仓协作，底层与通用设施保持语言和业务中立，全部内核专属逻辑收口在独立私有仓库 `MachOKernelCache` 中：

1. **`MachOKit`（纯 Mach-O 底层，保持跨平台与 Linux 编译）**：
   - 补齐 `FilesetEntryCommand` 与 `Section+Data` 的 `UInt64` 几何字段；修正 `MachORepresentable.stripPointerTags(of:)`，当镜像为 `MH_FILESET` 或存在高半区段（`vmaddr >= 0xFFFF_0000_0000_0000`）时，不再套用用户态掩码清零高 16 位。
   - 为 `MachOFile` 增加与 `headerStartOffsetInCache` 正交的 fileset 子镜像模型（`headerStartOffsetInFileset`、`isLoadedFromFileset`、`fileset: MachOFile?`）：读取 header/load commands 时叠加 `headerStartOffsetInFileset`，读取段、节、符号表与 `__LINKEDIT` 时保持仅相对 `headerStartOffset`（即外层起点 0），共享父 `MemoryMappedFile` 并以 `entryId` 作为 `imagePath`。
   - 为 `MachOFile.DyldChainedFixups` 新增按文件偏移区间（只遍历覆盖该区间的 segment 与 page）解码指针的 API，避免展开外层百万级 fixup；子镜像的 `resolveRebase` / `resolveOptionalRebase` 委派至父 `fileset`，并以父 fileset 最低段 `vmaddr`（`preferredLoadAddress`）作为 `DYLD_CHAINED_PTR_64_KERNEL_CACHE` 的 rebase 基准。

2. **`MachOKitExtensions`（通用高位地址适配、fileset 缓存定位与 C++ 类扩展点）**：
   - **高位与 fileset 通用适配**：同步修正 `MachORepresentableWithCache+.swift` 的 `vmaddrMask`；`MachOTargetIdentifier` 与 `SharedCacheKey` 新增 `.filesetImage(path:uuid:filesetUUID:)` 防不同 kernelcache 碰撞；`address(forOffset:)` 对 fileset 子镜像与高半区文件改经段表由文件偏移反推未滑动 `vmaddr`；`SymbolValueOffsetConverter`、`SymbolSweep` 与 `ImageAddressSpace` 支持 bit 63 = 1 的 `UInt64` 符号值，并将「header 所在 `__TEXT`」与「可执行代码段（含 `.execute` 权限或指令节）」分离。
   - **通用 fileset 定位与槽位解码**：`MachOAddressResolution` 新增 `FilesetImageLocator`（对父 fileset 内所有子镜像的段区间建有序索引，O(log N) 定位跨镜像地址与判断代码区间）；`ImagePointerSlots` 去掉 `Int(exactly:)`、对 fileset 子镜像改为按其 `dataSectionRanges` 页区间向父 fileset 解码指针（本镜像落 `.internalPointer`，跨镜像落 `.externalAddress`）；`BaseClassLocator` 接入 `FilesetImageLocator` 支持跨 kext 查基类与虚函数命名。
   - **C++ 类提供者扩展点（3.x 纯增量兼容）**：在 `CPlusPlusSymbols` 中保留 `CPlusPlusClass.typeInfoOffset: Int`（对外部无 RTTI 类存放其稳定主标识偏移），新增开放 struct `CPlusPlusClass.MetadataKind`（内建 `.runtimeTypeInformation`、`.virtualTableSymbol`）与 `instanceSize: Int?`；新增线程安全的 `CPlusPlusClassProviderRegistry`（仿 `SymbolLanguageRegistry`，带 `generation` 缓存失效）与 `CPlusPlusClassProviding` 协议，由 `CPlusPlusClassIndexStore` 在构建索引时合并外部提供者返回的补充类与虚表，并沿用既有 `ClassResolver` / `VirtualFunctionNaming` 规则完成跨镜像虚函数补名与覆盖判定。
   - **补齐少量通用 A64 指令解码**：在未冻结的 `ARM64InstructionDecoding` 中补充 `movz`/`movk`/`mov`（寄存器）、`orr`（位掩码立即数）与 64 位无符号偏移 `str` 解码，供 `MachOKernelCache` 复用，不引入 Capstone 依赖。

3. **`MachOKernelCache`（新建独立私有 Swift Package，位于 `MxIris-Reverse-Engineering/MachOKernelCache`，仅 Apple 平台）**：
   - **容器与解压**：零外部依赖的 ASN.1 DER 解析器拆解 `IMG4` 与 `IM4P`（检测加密 `KBAG` 时抛出结构化错误）；LZFSE（`bvx2`/`bvxn`/`bvx-`）走 Darwin 系统 `Compression` 框架，LZSS（`complzss`）用纯 Swift 实现并校验 Adler32。默认将解压后的裸 Mach-O 按源文件指纹落盘至缓存目录（可自定义或使用临时缓存目录）后经 `MachOFile(url:)` 内存映射打开，同时提供纯内存 `Data` 解包接口。
   - **多镜像容器 `KernelCache`**：统一打开 `MH_FILESET` kernelcache、独立内核 `MH_EXECUTE` 与独立 kext `MH_KEXT_BUNDLE`；懒加载子镜像并按 bundle ID（`entryId`）与内核虚拟地址索引，提供 `entries`、`images`、`image(forBundleIdentifier:)`、`image(containingAddress:)`。
   - **IOKit `OSMetaClass` + 无 RTTI `__ZTV` 恢复**：
     - 在 `com.apple.kernel`（或独立内核）中定位 `OSMetaClass::OSMetaClass` 经典 4 参与 6 参 zone 构造器（有符号直接查符号表，stripped 回退 `"IORegistryEntry"`/`"IOService"`/`"IOUserClient"` 字符串交叉引用定位）；
     - 收集所有子镜像对构造器及其 stub 跳板（`ARM64Trampoline`）的调用点，在局部窗口内线性追踪寄存器状态，还原 `(metaClassOffset, className, superMetaClassAddress, instanceSize)` 与紧随其后的 `[x0]` 元类虚表指针 `metaVtable`；
     - 从 `com.apple.kernel` 的 `__ZTV8OSObject` 动态确定 `getMetaClass()` 槽位索引（不硬编码 `slot[7]`），对数据段候选虚表（含剥离符号的虚表与有符号 `__ZTV`）反解该槽位返回值并绑定主虚表；
     - 对未被 IOKit 类认领的有符号 `__ZTV*`（排除 `__ZTT`/`__ZTC`），按 `-fno-rtti` 布局（`offset_to_top <= 0`、`RTTI == 0`、连续可执行函数槽）恢复主/副虚表。
   - **强类型模型与自动桥接**：对外暴露 `IOKitClass`、`IOKitClassIndexStore` 及 `CPlusPlusClass.MetadataKind.ioKitMetaClass`（含 `bundleIdentifier`、`instanceSize`、`metaClassAddress`、`virtualTable`、`metaVirtualTable`、`superClass` 与派生类树）；同时通过薄 C target（`__attribute__((constructor))` + `@_cdecl` 桥接，仿 `SymbolLanguageRegistry`）自动向 `CPlusPlusClassProviderRegistry.shared` 注册，业务类与 `Foo::MetaClass` 一并保留注入，亦提供显式注册方法供测试隔离。

### 非目标

- **不处理 DriverKit Cache**：DriverKit 的 `libc++abi` 路径与 `__DATA_CONST,__osclassinfo` 由另一条工作线负责。
- **本次不修改 `RuntimeViewer` 与 `Machina`**：先在库层与实机集成测试稳定全部能力与公开 API，后续由各消费方按薄适配接入。
- **第一阶段不兼容 iOS 12–15 历史 kernelcache 格式**：不支持 `__TEXT.__thread_starts` 静态链接 kernelcache、旧版 prelinked `__PRELINK_INFO`（`IOCFUnserialize`）与畸形 codeless kext 头，避免背负历史复杂度。
- **第一阶段不解码传统 `extreloff`/`locreloff` 重定位的独立 `.kext`**：先聚焦 `MH_FILESET`、IMG4/IM4P 与带 chained fixups 的独立 arm64e 内核/kext，经典重定位留作后续项。
- **不改造 `MachOKit` 为 `Data`-backed 内存 `MachOFile`**：压缩载荷走缓存文件 `mmap`，保持 `MachOKit` 对上游最小分叉并避免 120 MB+ 匿名内存常驻。
- **不依赖冻结模块 `MachOCodeReferences` / `MachODisassembly` 或 `swift-capstone`**：避免与 4.0.0 计划删除路径耦合。

## 改动地图

### 仓库 1：`MachOKit`（分支 `next`）

| 文件 / 类型 | 动作 | 改什么 | 为什么 | 步骤 |
|---|---|---|---|---|
| `Sources/MachOKit/LoadCommand/FilesetEntryCommand.swift` & `SegmentCommand+UnsignedFields.swift` & `SegmentCommand.swift` | 修改 | 新增 `FilesetEntryCommand.unsignedVirtualMemoryAddress`、`unsignedFileOffset` 与无符号段几何辅助 | 避免高半区 `vmaddr` 经 `numericCast` trap | 1 |
| `Sources/MachOKit/LoadCommand/Model/Section+Data.swift` · `SectionProtocol` | 修改 | `data(in: MachOFile)` 改用 `unsignedAddress` 与 `unsignedVirtualMemoryAddress` | 避免高半区内核 section 返回 `nil` | 1 |
| `Sources/MachOKit/Protocol/MachORepresentable.swift` · `MachORepresentable` | 修改 | `stripPointerTags(of:)` 识别高半区内核镜像（`.fileset` 或段 `vmaddr >= 0xFFFF_0000_0000_0000`）跳过用户态掩码 | 防止 `fileOffset(of:)` 把 `0xfffffe...` 清零错配 | 1 |
| `Sources/MachOKit/MachOFile.swift` · `MachOFile` | 修改 | 新增 `headerStartOffsetInFileset`、`isLoadedFromFileset`、`fileset: MachOFile?`、`init(url:imagePath:headerStartOffsetInFileset:fileset:)`；`cmdsStartOffset` 叠加它；`resolveRebase`/`resolveOptionalRebase` 委派父 `fileset` | 匹配 `MH_FILESET` 子镜像“头在子偏移、段/符号相对外层 0”的真实布局 | 2 |
| `Sources/MachOKit/MachOFile+Fileset.swift` · `MachOFile` | 新增 | 新增 `filesetEntries`、`filesetMachOFile(for:)`、`filesetMachOFiles()` | 提供标准 fileset 遍历入口 | 2 |
| `Sources/MachOKit/MachOFile+DyldChainedFixups.swift` · `MachOFile.DyldChainedFixups` | 修改 | 新增 `pointers(inFileRange:in:)` 按覆盖目标文件区间的页遍历链；修正 `startsInSegment` 跨段边界处理 | 避免展开外层 105 万+ 指针，按子镜像数据段页局部解码 | 2 |
| `Sources/MachOKit/Model/DyldChain/DyldChainedFixupPointerContent.swift` · `DyldChainedPtr64KernelCacheRebase` | 修改 | 暴露 `cacheLevel: Int`、验证 `target` 与 `diversity` 访问器 | 完整暴露 kernel cache 指针字段 | 2 |
| `Tests/MachOKitTests/FilesetMachOTests.swift` | 新增 | 合成 `MH_FILESET`（高半区段、2 个子镜像、`LC_SYMTAB`、`DYLD_CHAINED_PTR_64_KERNEL_CACHE`）测试 | 无系统文件依赖地锁死高位地址、子镜像偏移与区间 fixups | 1, 2 |

### 仓库 2：`MachOKitExtensions`（分支 `main`）

| 文件 / 类型 | 动作 | 改什么 | 为什么 | 步骤 |
|---|---|---|---|---|
| `Sources/Core/MachOKitExtensions/MachORepresentableWithCache.swift` · `MachOTargetIdentifier`, `MachOFile` | 修改 | `MachOTargetIdentifier` 新增 `.filesetImage(path:uuid:filesetUUID:)`；`address(forOffset:)` 对 fileset / 高半区文件改经段表由文件偏移映射回 `UInt64` 虚拟地址 | 防止 345 个子镜像撞缓存键，修复 `text64.virtualMemoryAddress` trap 与非连续段错位 | 3 |
| `Sources/Core/MachOKitExtensions/MachORepresentableWithCache+.swift` · `MachORepresentableWithCache` | 修改 | `vmaddrMask` / `stripPointerTags` 与 `MachOKit` 同步保护内核高半区地址 | 消除重复掩码截断 | 3 |
| `Sources/Images/MachOCaches/SharedCacheKey.swift` · `SharedCacheKey` | 修改 | `hash(into:)` 增加 `.filesetImage` 分支 | 保持 `SharedCache` 高速低碰撞哈希 | 3 |
| `Sources/Core/MachOKitExtensions/MachOFile+.swift` & `Cached/MachOCached+ChainedFixups.swift` & `Cached/MachOCacheStorage.swift` | 修改 | fileset 外层与子镜像 `resolveRebase(fileOffset:)` 委派按页解析，不触发全量 `fixupPointers`；`MachOCacheStorage` 暴露内部测试检查属性 | 防止单次查询触发百万指针全量构建 | 3 |
| `Sources/Symbols/MachOSymbols/SymbolValueOffsetConverter.swift` & `SymbolSweep.swift` | 修改 | 移除 `guard value >= 0`，改用 `UInt64(bitPattern: Int64(value))` 按段映射（落盘字节转文件偏移，zerofill BSS 尾部保留原始虚拟地址防与后续段碰撞）；export trie 偏移兼容 fileset 子镜像 | 让 40 万+ 高位内核符号正确归入索引 | 3 |
| `Sources/Analysis/MachOAddressResolution/ImageAddressSpace.swift` & `SlotResolver.swift` | 修改 | `address(forSymbolValue:)` 兼容 bit 63 = 1；新增 `executableRanges` 与 `isExecutableAddress(_:)`（含 `__TEXT_EXEC` / `__KLD`）；`SlotResolver` 支持 fileset 子镜像相对外层 `__TEXT` 换算 rebase | 内核代码位于 `__TEXT_EXEC` 且子镜像 rebase 相对外层基址 | 4 |
| `Sources/Analysis/MachOAddressResolution/FilesetImageLocator.swift` · `FilesetImageLocator` | 新增 | 按 `MH_FILESET` 所有子镜像段范围建二分查找表，提供 `image(containing:)`、`image(forBundleIdentifier:)`、`isCode(_:)` | 支撑跨 kext 数据/代码归属与虚函数补名 | 4 |
| `Sources/Analysis/ARM64InstructionDecoding/ARM64InstructionWord.swift` | 修改 | 补充 `moveWideImmediate`（`movz`/`movk`/`movn`）、`moveRegisterAnyWidth`、`orrImmediate`（位掩码解码）与 `store`（64 位 `str`/`stur`） | 供 `MachOKernelCache` 零 Capstone 追踪 `OSMetaClass` 构造参数与 `metaVtable` 写入 | 4 |
| `Sources/Symbols/CPlusPlusSymbols/RuntimeTypeInformation/{ImagePointerSlots,BaseClassLocator,RuntimeLibraryMarkers}.swift` | 修改 | 去掉 `Int(exactly:)`，对高半区与 fileset（含外层容器）按页区间解码指针槽、跳过无标记 RTTI 扫描；`BaseClassLocator` 接入 `FilesetImageLocator` 与 `isExecutableAddress` | 让现有虚表扫描与跨镜像补名原生支持 fileset 内核且不展开全量 fixups | 5 |
| `Sources/Symbols/CPlusPlusSymbols/CPlusPlusClass.swift` · `CPlusPlusClass` | 修改 | 纯增量新增开放 struct `MetadataKind`（`.runtimeTypeInformation`、`.virtualTableSymbol`）、`metadataKind` 与 `instanceSize: Int?` | 3.x 零破坏承载无 RTTI 与 IOKit 类元信息 | 5 |
| `Sources/Symbols/CPlusPlusSymbols/CPlusPlusClassProviderRegistry.swift` · `CPlusPlusClassProviderRegistry`, `CPlusPlusClassProviding`, `CPlusPlusSupplementalClass` | 新增 | 线程安全注册表（含 `generation` 失效）与外部类提供协议及值类型载体 | 供 `MachOKernelCache` 无侵入注入内核类与虚表 | 5 |
| `Sources/Symbols/CPlusPlusSymbols/CPlusPlusClassIndexStore.swift` · `CPlusPlusClassIndexStore` | 修改 | 监听 `CPlusPlusClassProviderRegistry.generation`，在构建 `Storage` 时合并外部提供者类记录并接入既有 `ClassResolver` / `VirtualFunctionNaming` | 统一暴露 RTTI + 外部无 RTTI 类及跨 kext 虚函数命名 | 5 |
| `Tests/MachOSymbolsTests/KernelAddressSymbolTests.swift` & `Tests/CPlusPlusSymbolsTests/CPlusPlusClassProviderTests.swift` | 新增 | 高位符号映射、fileset 定位与 `CPlusPlusClassProviderRegistry` 合并/跨镜像补名/缓存失效测试 | 回归验证底层设施与扩展点契约 | 3, 4, 5 |

### 仓库 3：`MachOKernelCache`（新建独立私有仓库 `MxIris-Reverse-Engineering/MachOKernelCache`）

| 文件 / 类型 | 动作 | 改什么 | 为什么 | 步骤 |
|---|---|---|---|---|
| `Package.swift` | 新增 | Swift 6.2 + upcoming features，仅 Apple 平台（macOS 10.15+ / iOS 13+ / visionOS 1+），依赖 `MachOKit`、`MachOKitExtensions`、`FrameworkToolbox`；product `MachOKernelCache` + 内部自动注册 C target `MachOKernelCacheAutoRegistration` | 独立私有包供 `RuntimeViewer` 与 `Machina` 接入 | 6 |
| `Sources/MachOKernelCache/Container/{ASN1DERReader,IMG4Parser,LZFSEDecompressor,LZSSDecompressor,KernelCacheContainer,KernelCacheError}.swift` | 新增 | 纯 Swift ASN.1 DER 解析 `IMG4`/`IM4P`（检测 `KBAG` 报错）、`Compression` LZFSE 解压、纯 Swift `complzss` + Adler32 解压、按指纹落盘缓存与纯 `Data` 解包 | 原生读取磁盘/IPSW 原始压缩 kernelcache | 6 |
| `Sources/MachOKernelCache/Model/{KernelCache,KernelCacheEntry}.swift` | 新增 | 多镜像容器（统一封装 `MH_FILESET`、独立 `MH_EXECUTE`、独立 `MH_KEXT_BUNDLE`）、按 bundle ID 与虚拟地址索引子镜像 | 对外提供类似 `FullDyldCache` 的内核容器 API | 6 |
| `Sources/MachOKernelCache/Analysis/{KernelMemoryReader,ARM64MiniEmulator,OSMetaClassScanner}.swift` | 新增 | `KernelMemoryReader` 统一高半地址段映射/指针解码；定位 `OSMetaClass` 双构造器（符号表 + 独立 kext 外部 bind + stripped 字符串交叉引用回退），结合 `ARM64InstructionWord` 与 stub 解析扫描构造调用点，还原类名、父类、`instanceSize` 与 `metaVtable` | 在无 RTTI、独立 kext 与 stripped 内核上还原全部 IOKit 类层次 | 7 |
| `Sources/MachOKernelCache/Analysis/{KernelVirtualTableScanner,IOKitClass,IOKitClassIndexStore}.swift` | 新增 | 动态定位 `__ZTV8OSObject` 的 `getMetaClass()` 槽位反查主虚表；扫描未认领的有符号 `__ZTV*` 非 `OSObject` 虚表；提供强类型 `IOKitClass` 与按镜像/容器缓存的 `IOKitClassIndexStore` | 交付强类型 IOKit 模型并覆盖全部 8,200+ 内核虚表 | 8 |
| `Sources/MachOKernelCache/Integration/CPlusPlusClassStoreBridge.swift` & `Sources/MachOKernelCacheAutoRegistration/{kernelcache_registration.c,include/kernelcache_registration.h}` | 新增 | 实现 `CPlusPlusClassProviding`（保留业务类与 `Foo::MetaClass`）并通过 `__attribute__((constructor))` + `@_cdecl` 锚点自动注册，同时提供显式注册入口 | 让 `CPlusPlusClassIndexStore` 消费方无缝看到 kernelcache 类 | 8 |
| `Tests/MachOKernelCacheTests/{ContainerTests,SyntheticIOKitTests,SystemKernelCacheCensusTests}.swift` | 新增 | 合成 IMG4/IM4P/LZSS/LZFSE 测试、合成 ARM64 `OSMetaClass` + `getMetaClass` 测试，以及本机真实 macOS 27 kernelcache 普查测试 | 验证解压正确性、算法边界与实机覆盖率/耗时 | 6, 7, 8 |

## 架构图

### 模块与三仓依赖图

```text
+-------------------------------------------------------------------+
| MachOKernelCache (new private package, Apple platforms only)      |
|   +-------------------------------------------------------------+ |
|   | Container/   IMG4Parser, LZFSE/LZSS, KernelCacheContainer   | |
|   | Model/       KernelCache, KernelCacheEntry                  | |
|   | Analysis/    ARM64MiniEmulator, OSMetaClassScanner,         | |
|   |              KernelVirtualTableScanner, IOKitClassIndexStore| |
|   | Integration/ CPlusPlusClassStoreBridge <-- kernelcache_registration.c | |
|   +-----------------------------+-------------------------------+ |
+---------------------------------|---------------------------------+
                                  | registers provider & reads images
                                  v
+-------------------------------------------------------------------+
| MachOKitExtensions (Apple platforms, 3.x additive)                |
|   ~ Core/MachOKitExtensions   MachOTargetIdentifier(.filesetImage)|
|   ~ Images/MachOCaches        SharedCacheKey(.filesetImage)       |
|   ~ Symbols/MachOSymbols      SymbolValueOffsetConverter, Sweep   |
|   ~ Analysis/ARM64InstructionDecoding  +movz/movk/orr/str         |
|   ~ Analysis/MachOAddressResolution    +FilesetImageLocator       |
|   ~ Symbols/CPlusPlusSymbols  +CPlusPlusClassProviderRegistry     |
|                               ~CPlusPlusClass (+metadataKind,size)|
|                               ~ImagePointerSlots, BaseClassLocator|
|   [frozen, untouched] MachOCodeReferences, MachODisassembly       |
+---------------------------------|---------------------------------+
                                  | reads fileset, segments, fixups
                                  v
+-------------------------------------------------------------------+
| MachOKit (pure Mach-O, Apple + Linux)                             |
|   ~ FilesetEntryCommand       +unsignedVirtualMemoryAddress       |
|   ~ Section+Data              unsigned address/range checks       |
|   ~ MachORepresentable        kernel-safe stripPointerTags        |
|   ~ MachOFile                 +headerStartOffsetInFileset,fileset |
|   + MachOFile+Fileset         filesetEntries / filesetMachOFiles  |
|   ~ MachOFile+DyldChainedFixups  +pointers(inFileRange:in:)       |
+-------------------------------------------------------------------+
```

### Kernelcache 加载与类恢复数据流

```text
kernelcache file (IMG4 / IM4P / raw MH_FILESET / MH_EXECUTE)
  |
  v
KernelCacheContainer.prepareMappedFileURL(for:cacheDirectory:)
  |-- raw Mach-O  --> open directly via mmap
  |-- IMG4 / IM4P --> ASN1DERReader --> LZFSE (Compression) / LZSS
  |                   --> write cached raw Mach-O --> MachOFile(url:)
  v
KernelCache (owns outer MachOFile + lazy child MachOFiles + FilesetImageLocator)
  |
  +---> MachOFile (child kext: headerStartOffset=0, headerStartOffsetInFileset=entry.fileoff)
  |       |-- symbols / sections read at file offset directly (no double offset)
  |       |-- chained fixups delegated to outer fileset via pointers(inFileRange:in:)
  |
  +---> IOKitClassIndexStore / CPlusPlusClassIndexStore (via CPlusPlusClassProviderRegistry)
          |
          +--> [1] OSMetaClassScanner (ARM64InstructionWord + stub resolution)
          |      -> (className, superMetaClassAddr, instanceSize, metaClassOffset, metaVtable)
          |
          +--> [2] KernelVirtualTableScanner
          |      |-- resolve getMetaClass() slot dynamically from __ZTV8OSObject
          |      |-- match candidate vtables -> primary vtable of each IOKitClass
          |      |-- collect remaining defined __ZTV* -> non-OSObject C++ classes
          |
          +--> [3] VirtualFunctionNaming + BaseClassLocator (FilesetImageLocator)
                 -> name slots & mark overrides / inherited across kext -> com.apple.kernel
```

## 界面原型图

无 —— 本提案仅覆盖 `MachOKit`、`MachOKitExtensions` 与新建独立库 `MachOKernelCache` 的底层解析与 API，不涉及任何应用界面变更。

## 详细设计

### 1. `MachOKit` 公开 API 增补

```swift
// Sources/MachOKit/LoadCommand/FilesetEntryCommand.swift
extension FilesetEntryCommand {
    public var unsignedVirtualMemoryAddress: UInt64 { layout.vmaddr }
    public var unsignedFileOffset: UInt64 { layout.fileoff }
}

// Sources/MachOKit/MachOFile.swift & MachOFile+Fileset.swift
extension MachOFile {
    /// File offset of this Mach-O header inside an enclosing `MH_FILESET` image.
    /// Zero for standalone binaries, fat slices, and dyld shared cache images.
    public let headerStartOffsetInFileset: Int

    public var isLoadedFromFileset: Bool { headerStartOffsetInFileset > 0 }

    /// The enclosing `MH_FILESET` Mach-O file when this image was opened from one.
    public var fileset: MachOFile? { assembledFileset }

    public convenience init(
        url: URL,
        imagePath: String? = nil,
        headerStartOffsetInFileset: Int,
        fileset: MachOFile
    ) throws

    public var filesetEntries: [FilesetEntryCommand] { ... }
    public func filesetMachOFile(for entry: FilesetEntryCommand) throws -> MachOFile { ... }
    public func filesetMachOFiles() throws -> [MachOFile] { ... }
}

// Sources/MachOKit/MachOFile+DyldChainedFixups.swift
extension MachOFile.DyldChainedFixups {
    /// Walks only the pages whose file offsets overlap `fileRange`, returning
    /// every chained fixup pointer whose offset falls inside `fileRange`.
    public func pointers(
        inFileRange fileRange: Range<UInt64>,
        in machO: MachOFile
    ) -> [DyldChainedFixupPointer]
}
```

- **偏移不变式**：`cmdsStartOffset = headerStartOffset + headerStartOffsetInCache + headerStartOffsetInFileset + headerSize`。fileset 子镜像固定 `headerStartOffset = 0`、`headerStartOffsetInCache = 0`，因此 `_fileSliceForLinkEditData`、`Section.offset`、字符串表读取均直接命中外层全文件偏移；`resolveRebase(at:)` 与 `resolveOptionalRebase(at:)` 在 `isLoadedFromFileset` 时直接转发至 `fileset.resolveRebase(at:)`。
- **高半区 `stripPointerTags(of:)` 规则**：当 `header.fileType == .fileset` 或镜像任一 64 位段满足 `segment.unsignedVirtualMemoryAddress >= 0xFFFF_0000_0000_0000` 时，视为内核地址空间；仅当 `rawVMAddr` 已经是高半区内核地址（bit 55 == 1）时保留规范内核地址（不做用户态 `0x00007FFFFFFFFFFF` 清零）。

### 2. `MachOKitExtensions` 通用设施与 `CPlusPlusSymbols` 扩展点

```swift
// Sources/Core/MachOKitExtensions/MachORepresentableWithCache.swift
public enum MachOTargetIdentifier: Hashable {
    case image(UnsafePointer<mach_header>)
    case dyldCacheImage(path: String, uuid: UUID?, cacheUUID: UUID)
    case filesetImage(path: String, uuid: UUID?, filesetUUID: UUID?)
    case uuidFile(path: String, uuid: UUID)
    case versionedFile(path: String, platform: UInt32, sdk: UInt32)
    case file(String)
}

// Sources/Analysis/MachOAddressResolution/FilesetImageLocator.swift
@_spi(Internals) public final class FilesetImageLocator: Sendable {
    public init?(filesetOf file: MachOFile)
    public func image(containing address: UInt64) -> MachOFile?
    public func image(forBundleIdentifier bundleIdentifier: String) -> MachOFile?
    public func isCode(_ address: UInt64) -> Bool
}

// Sources/Symbols/CPlusPlusSymbols/CPlusPlusClass.swift (3.x additive)
extension CPlusPlusClass {
    /// How the class metadata was discovered. Open struct for future providers.
    public struct MetadataKind: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public var description: String { rawValue }

        public static let runtimeTypeInformation = Self(rawValue: "RuntimeTypeInformation")
        public static let virtualTableSymbol = Self(rawValue: "VirtualTableSymbol")
    }
}
// New stored properties on CPlusPlusClass:
//   public let metadataKind: MetadataKind
//   public let instanceSize: Int?

// Sources/Symbols/CPlusPlusSymbols/CPlusPlusClassProviderRegistry.swift
public struct CPlusPlusSupplementalVirtualTable: Hashable, Sendable {
    public let addressPointOffset: Int
    public let offsetToTop: Int
    public let slots: [Slot]

    public enum Slot: Hashable, Sendable {
        case function(offset: Int)
        case imported(symbolName: String, installName: String?)
        case otherImage(address: UInt64)
        case pureVirtual
        case deletedVirtual
    }

    public init(addressPointOffset: Int, offsetToTop: Int, slots: [Slot])
}

public struct CPlusPlusSupplementalClass: Hashable, Sendable {
    public let qualifiedName: String
    public let scopePath: [String]
    public let baseName: String
    public let mangledTypeName: String
    /// Stable identifying offset in the image (e.g. metaClassOffset or primary vtable offset).
    public let primaryOffset: Int
    public let metadataKind: CPlusPlusClass.MetadataKind
    public let instanceSize: Int?
    public let bases: [Base]
    public let virtualTables: [CPlusPlusSupplementalVirtualTable]

    public struct Base: Hashable, Sendable {
        public let qualifiedName: String
        public let mangledTypeName: String
        public let isVirtual: Bool
        public let isPublic: Bool
        public let offset: Int
        public let target: Target

        public enum Target: Hashable, Sendable {
            case sameImage(offset: Int)
            case externalAddress(UInt64)
            case unresolved(installName: String?)
        }

        public init(qualifiedName: String, mangledTypeName: String, isVirtual: Bool, isPublic: Bool, offset: Int, target: Target)
    }

    public init(...)
}

public protocol CPlusPlusClassProviding: Sendable {
    var identifier: String { get }
    func supplementalClasses(
        in machO: any MachORepresentableWithCache,
        symbolStore: CPlusPlusSymbolIndexStore
    ) -> [CPlusPlusSupplementalClass]
}

public final class CPlusPlusClassProviderRegistry: Sendable {
    public static let shared = CPlusPlusClassProviderRegistry()
    public init()
    public func register(_ provider: any CPlusPlusClassProviding)
    public var registeredIdentifiers: [String] { get }
}
```

- **合并规则**：`CPlusPlusClassIndexStore.Storage` 先执行既有 Itanium RTTI 扫描，再依次询问 `providerRegistry`；若某外部类与已有 RTTI 类同名（`qualifiedName`），RTTI 优先保留（除非 RTTI 无虚表而外部类补充了虚表）；未命中的外部类按 `primaryOffset` 写入 `classIndexByTypeInfoOffset` 并参与 `derivedClassIndices` 与跨镜像 `ClassResolver` 补名。注册新 provider 时 `generation` 递增，下次查询自动刷新旧缓存。

### 3. `MachOKernelCache` 公开 API 与恢复算法

```swift
// Container & Error
public struct KernelCacheError: Error, Sendable, CustomStringConvertible {
    public struct Code: Hashable, Sendable {
        public static let invalidContainer: Self
        public static let encryptedPayload: Self
        public static let unsupportedCompression: Self
        public static let decompressionFailed: Self
        public static let invalidMachO: Self
        public static let cacheWriteFailed: Self
        public static func ~= (pattern: Self, value: any Error) -> Bool
    }
    public let code: Code
    public let message: String
}

public enum KernelCacheContainer {
    public struct Format: Hashable, Sendable { ... } // .rawMachO, .img4, .im4p
    public struct Compression: Hashable, Sendable { ... } // .none, .lzfse, .lzss

    public struct ExtractedPayload: Sendable {
        public let format: Format
        public let compression: Compression
        public let payloadType: String? // e.g. "krnl"
        public let description: String?
        public let data: Data
    }

    public static func inspect(url: URL) throws -> (format: Format, compression: Compression)
    public static func extract(from data: Data) throws -> ExtractedPayload
    public static func prepareMappedFileURL(
        for sourceURL: URL,
        cacheDirectory: URL? = nil
    ) throws -> (url: URL, format: Format, compression: Compression, isTemporary: Bool)
}

// Multi-image KernelCache
public final class KernelCache: Sendable {
    public enum Kind: Hashable, Sendable {
        case fileset
        case standaloneKernel
        case standaloneKext
    }

    public let sourceURL: URL
    public let mappedURL: URL
    public let kind: Kind
    public let machOFile: MachOFile
    public let entries: [KernelCacheEntry]

    public init(url: URL, cacheDirectory: URL? = nil) throws
    public init(machOFile: MachOFile) throws

    public func image(forBundleIdentifier bundleIdentifier: String) throws -> MachOFile?
    public func image(containingAddress address: UInt64) throws -> MachOFile?
    public func images() throws -> [MachOFile]
}

public struct KernelCacheEntry: Hashable, Sendable {
    public let bundleIdentifier: String
    public let virtualMemoryAddress: UInt64
    public let fileOffset: UInt64
}

// Strong-typed IOKit model
extension CPlusPlusClass.MetadataKind {
    public static let ioKitMetaClass = Self(rawValue: "IOKitMetaClass")
}

public struct IOKitClass: Hashable, Sendable {
    public let name: String
    public let bundleIdentifier: String
    public let metaClassAddress: UInt64
    public let metaClassOffset: Int
    public let superClassName: String?
    public let superMetaClassAddress: UInt64?
    public let instanceSize: Int
    public let virtualTableAddress: UInt64?
    public let metaVirtualTableAddress: UInt64?
}

public final class IOKitClassIndexStore: Sendable {
    public static let shared = IOKitClassIndexStore()
    public init(symbolStore: CPlusPlusSymbolIndexStore = .shared)

    public func classes(in machO: MachOFile) -> [IOKitClass]
    public func classes(in kernelCache: KernelCache) -> [IOKitClass]
    public func `class`(named name: String, in machO: MachOFile) -> IOKitClass?
    public func derivedClasses(of baseClass: IOKitClass, in kernelCache: KernelCache) -> [IOKitClass]
    public func virtualTable(of ioClass: IOKitClass, in machO: MachOFile) -> CPlusPlusVirtualTable?
    public func metaVirtualTable(of ioClass: IOKitClass, in machO: MachOFile) -> CPlusPlusVirtualTable?
    public func remove(for machO: MachOFile)
    public func remove(for kernelCache: KernelCache)

    /// Explicitly registers the kernel class provider with `registry` (also done
    /// automatically for `.shared` when `MachOKernelCache` is linked).
    public static func registerWithCPlusPlusClassIndexStore(
        _ registry: CPlusPlusClassProviderRegistry = .shared
    )
}
```

#### 核心恢复算法（3 步）

1. **`OSMetaClass` 构造器扫描（覆盖有符号与 stripped 内核）**：
   - 在 `com.apple.kernel`（或独立内核）中查 `__ZN11OSMetaClassC2EPKcPKS_j` 与 `__ZN11OSMetaClassC2EPKcPKS_jPP4zoneS1_19zone_create_flags_t`。若符号表被剥离，按 `iometa` 思路搜索 `"IORegistryEntry"`、`"IOService"`、`"IOUserClient"` 的 C 字符串引用函数，取共同调用目标作为构造器地址。
   - 扫描目标镜像 `__TEXT_EXEC`（及 `__KLD`、`__TEXT_BOOT_EXEC`）中所有直接 `bl`/`b` 命中构造器或其跳板桩（`ARM64Trampoline` 解析 `b` / `adrp+add+ldr+braa` / `adrp+ldr+br`）的调用点；以调用点前一个函数入口（来自 `LC_FUNCTION_STARTS` 或最近 `pacibsp`/`bti`/栈帧序言，最多回溯 128 条指令）为起点运行轻量线性寄存器追踪（`ADRP`/`ADR`/`ADD`/`SUB`/`MOVZ`/`MOVK`/`MOV`/`ORR imm`/`LDR` + 固定 32 位元寄存器表，经外层 chained fixups 解码内存读）。
   - 在构造器调用点读取 `x0`（`metaClassAddress`）、`x1`（类名 C 字符串）、`x2`（`superMetaClassAddress`，为 0 则为根类 `OSObject`）、`x3`（`instanceSize`），并继续向后扫描至多 16 条指令捕获 `str xN, [x0]`（直接写入 `gMetaClass` 的 vptr）得到 `metaVirtualTableAddress`。
2. **动态 `getMetaClass()` 反查主虚表**：
   - 从 `com.apple.kernel` 的 `__ZTV8OSObject` 中查找 `OSObject::getMetaClass()` 的槽位索引 `getMetaClassSlotIndex`（无符号时查返回 `OSObject::gMetaClass` 的函数槽位）。
   - 扫描数据段（`__DATA_CONST,__const` 等）中所有满足 `[-2] <= 0 && [-1] == 0` 且从 `addressPoint` 起连续若干槽位为合法代码指针的候选虚表；对 `slot[getMetaClassSlotIndex]` 执行至多 16 条指令的轻量求值，若返回已知的 `metaClassAddress`，即确定为主虚表并关联对应 `IOKitClass`（有符号时同时与 `__ZTV<len><name>` 交叉核验）。
3. **非 `OSObject` 无 RTTI `__ZTV` 补全与跨 kext 虚函数命名**：
   - 对当前镜像符号表中定义态的 `__ZTV*` 符号，排除已关联的 IOKit 业务类与 `*MetaClass` 虚表及 `__ZTT`/`__ZTC`，校验 `offset_to_top <= 0` 且 RTTI 槽为 0，读取连续代码指针槽构成 `CPlusPlusSupplementalClass`（`metadataKind = .virtualTableSymbol`）。
   - 对 IOKit 类，同时按其 `superMetaClassAddress` 经 `FilesetImageLocator` 生成跨 kext 基类引用，复用 `CPlusPlusClassIndexStore` 既有的 `VirtualFunctionNaming` 沿继承链补全虚函数名并标记 `overrides`/`isInherited`。

## 影响

### 源码兼容性（source compatibility）

- **`MachOKit`**：**纯新增与 bug 修复** —— 不改变现有公开属性与签名，既有调用点无需改动。
- **`MachOKitExtensions`**：**3.x 纯增量兼容（除 `MachOTargetIdentifier` 穷举 switch 外）** —— `CPlusPlusClass` 保留 `typeInfoOffset: Int` 并仅新增属性；`CPlusPlusClassProviderRegistry` 为纯新增。唯一需留意的枚举增项是 `MachOTargetIdentifier.filesetImage`，现有消费方（`MachOCaches` 内部已同步更新）未在外部穷举该枚举。
- **`MachOKernelCache`**：全新私有仓库，无存量调用方。

### 下游影响

- **`MachOKitExtensions` 受影响 target**：`MachOKitExtensions`、`MachOCaches`、`MachOSymbols`、`ARM64InstructionDecoding`、`MachOAddressResolution`、`CPlusPlusSymbols`。
- **已知下游仓库**：
  - `MachOSwiftSection`、`MachOObjCSection`：依赖 `MachOKit` 与 `MachOKitExtensions`，纯增量升级零破坏；需同步 `MachOKit` 版本下限。
  - `RuntimeViewer`：暂不在本提案内改动；后续接入私有 `MachOKernelCache` 时可沿用 `RuntimeViewerOfficialBuild` 的 trait 模式隔离官方构建与开源构建。
  - `Machina`：未来在 `MachinaKit` 中直接依赖 `MachOKit`、`MachOKitExtensions` 与 `MachOKernelCache`。

## 落地步骤

1. **`MachOKit` 高位内核地址与 `stripPointerTags` 修复** —— 改动地图 `MachOKit` 第 1–3、8 行
   - 依赖：无
   - 行为：读取高于 `Int.max` 的 `FilesetEntryCommand` 虚拟地址不 trap；高半区内核 section 的 `data(in:)` 返回完整数据；内核地址经 `stripPointerTags(of:)` 与 `fileOffset(of:)` 映射回准确文件偏移，且用户态 PAC 地址掩码行为不变。
   - 验收：`cd MachOKit && queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKit --filter 'SegmentAddressAboveIntMaxTests|FilesetMachOTests'` → 退出码 0，全部新增高位地址用例通过。
   - 证据：远端验收通过（commit `ee18b6e`，`SegmentAddressAboveIntMaxTests` 4/4 通过，退出码 0），验证了高半区 `unsignedVirtualMemoryAddress`、`Section.data(in:)` 与 `stripPointerTags(of:)`。

2. **`MachOKit` `MH_FILESET` 子镜像模型与页区间 chained fixups** —— 改动地图 `MachOKit` 第 4–8 行
   - 依赖：步骤 1
   - 行为：从合成 `MH_FILESET` 打开子镜像后，其 `imagePath` 为 `entryId`、`segments`/`sections`/`symbols` 直接按全文件偏移读取且不重复叠加 `headerStartOffset`；`pointers(inFileRange:in:)` 仅遍历重叠页并返回准确 rebase 目标；子镜像 `resolveRebase(at:)` 委派父 fileset 返回相对外层 `__TEXT` 偏移。
   - 验收：`cd MachOKit && queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKit --filter FilesetMachOTests` → 退出码 0，合成 fileset 全部用例通过。
   - 证据：远端验收通过（commit `f4e39e8`，`FilesetMachOTests` 与 `SegmentAddressAboveIntMaxTests` 6/6 通过，退出码 0）。

C1. **检查点：`MachOKit` 底层无破坏且可直读真实解压 kernelcache** —— 依赖：步骤 1、2
   - 验收：全量 `MachOKit` 构建通过 + 合成测试绿灯，且对本机 kernelcache 解压样本可无崩溃枚举全部 345 个 fileset entries 与读取 `com.apple.kernel` 及 kext 符号。
   - 证据：Ultra 远端全量构建与测试通过（commit `f4e39e8`，退出码 0）；以 `MACHOKIT_TEST_FILESET_PATH` 指向解压后的 macOS 27 Preboot kernelcache 枚举全部 fileset entries、读取 `com.apple.kernel` 符号，并按页区间扫描 `__DATA_CONST` 仅耗时 0.013s（10/10 通过）。

3. **`MachOKitExtensions` 高位符号、缓存键与 fileset rebase 适配** —— 改动地图 `MachOKitExtensions` 第 1–5、13 行
   - 依赖：C1
   - 行为：同 fileset 内不同子镜像获得互不碰撞的 `MachOTargetIdentifier.filesetImage` 与 `SharedCacheKey`；`address(forOffset:)` 对高半区与 fileset 子镜像返回准确未滑动 `vmaddr`；`SymbolValueOffsetConverter` 与 `CPlusPlusSymbolIndexStore` 正确索引 bit 63 = 1 的内核符号；子镜像 `resolveRebase(fileOffset:)` 走局部页查找不建全局字典。
   - 验收：`cd MachOKitExtensions && USING_LOCAL_DEPENDENCIES=1 queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKitExtensions --filter 'KernelAddressSymbolTests|MachOSymbolsTests|MachOCachesTests'` → 退出码 0，既有与新增测试全绿。
   - 证据：Ultra 远端验收通过（commit `b2f1d9a`，`MachOSymbolsTests` 63/63 含 `KernelAddressSymbolTests` 3/3、`MachOCachesTests` 31/31 通过，退出码 0）。

4. **`MachOKitExtensions` `FilesetImageLocator`、可执行段分离与 A64 解码扩充** —— 改动地图 `MachOKitExtensions` 第 6–8、13 行
   - 依赖：步骤 3
   - 行为：`ImageAddressSpace` 对 `__TEXT_EXEC` / `__KLD` 等可执行段正确判定 `isExecutableAddress`；`FilesetImageLocator` 按地址与 bundle ID 准确返回对应子镜像；`ARM64InstructionWord` 正确解码 `movz`/`movk`/`mov`、`orr` 位掩码立即数与 64 位 `str`。
   - 验收：`cd MachOKitExtensions && USING_LOCAL_DEPENDENCIES=1 queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKitExtensions --filter 'MachOAddressResolutionTests'` → 退出码 0。
   - 证据：Ultra 远端验收通过（commit `169e1b9`，`MachOAddressResolutionTests` 含 `FilesetAndInstructionDecodingTests` 共 22/22 测试通过，退出码 0）。

5. **`MachOKitExtensions` `CPlusPlusSymbols` fileset 指针槽、基类定位与提供者扩展点** —— 改动地图 `MachOKitExtensions` 第 9–13 行
   - 依赖：步骤 4
   - 行为：`ImagePointerSlots` 对高半区与 fileset 子镜像按局部页区间解码指针槽；`BaseClassLocator` 支持 fileset 跨子镜像查找；`CPlusPlusClass` 增量暴露 `metadataKind` 与 `instanceSize`；向 `CPlusPlusClassProviderRegistry` 注册外部提供者会失效既有缓存并在 `CPlusPlusClassIndexStore` 中合并类、派生树与跨镜像虚函数命名。
   - 验收：`cd MachOKitExtensions && USING_LOCAL_DEPENDENCIES=1 queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKitExtensions --filter 'CPlusPlusSymbolsTests'` → 退出码 0（包含既有 RTTI 全部测试无回归 + 新增扩展点测试全通过）。
   - 证据：Ultra 远端验收通过（commit `c56d044`，`CPlusPlusClassProviderTests` 与 `CPlusPlusSymbolsTests` 共 94/94 通过；注：既有 `cacheSlotsMatchTheProcessForEveryDataPointerOfJavaScriptCore` 在 Ultra 当前启动 ASLR 下常量 `0x300000002` 偶发落入 `CoreFoundation` 的 `dladdr` 区间，与本分支无关）。

C2. **检查点：`MachOKitExtensions` 全部非冻结测试套件绿灯** —— 依赖：步骤 3、4、5
   - 验收：`cd MachOKitExtensions && USING_LOCAL_DEPENDENCIES=1 queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKitExtensions` → 退出码 0，零破坏既有 API 与测试。
   - 证据：Ultra 全量测试套件（11 个测试目标，81 个套件共 380 项测试，跳过上述 Ultra ASLR 既有基线项）全部绿灯，退出码 0。

6. **新建私有仓库 `MachOKernelCache`：容器解包（IMG4/IM4P/LZFSE/LZSS）与 `KernelCache` 多镜像模型** —— 改动地图 `MachOKernelCache` 第 1–3、7 行
   - 依赖：C2
   - 行为：正确解包合成的 IMG4、IM4P、LZFSE、LZSS 及裸 Mach-O；遇加密 `KBAG` 抛出 `KernelCacheError.encryptedPayload`；按指纹复用缓存文件经 `mmap` 打开；支持打开本机真实 Preboot `kernelcache` 并按 bundle ID 与虚拟地址查询全部 345 个子镜像。
   - 验收：`cd MachOKernelCache && USING_LOCAL_DEPENDENCIES=1 queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKernelCache --filter ContainerTests` → 退出码 0。
   - 证据：Ultra 远端验收通过（`MachOKernelCache` commit `7866abf`，`ContainerTests` 5/5 通过，含真实 macOS 27 Preboot IMG4+LZFSE kernelcache 解包与 0.028s 指纹缓存复用，退出码 0）。

7. **`MachOKernelCache` `OSMetaClass` 构造器静态扫描器** —— 改动地图 `MachOKernelCache` 第 4、7 行
   - 依赖：步骤 6
   - 行为：在合成 arm64 构造器用例（含经典 4 参、zone 6 参、stub 跳板、helper 包装、stripped 无符号回退与 `str [x0]` 元类虚表）上 100% 恢复类名、父类地址、`instanceSize` 与 `metaVirtualTableAddress`。
   - 验收：`cd MachOKernelCache && USING_LOCAL_DEPENDENCIES=1 queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKernelCache --filter SyntheticIOKitTests` → 退出码 0。
   - 证据：Ultra 远端验收通过（`MachOKernelCache` commit `ef3ccb6`，`SyntheticIOKitTests` 2/2 覆盖全部 6 种构造形态与 stripped 回退全部通过，耗时 0.006s，退出码 0）。

8. **`MachOKernelCache` 动态 `getMetaClass()` 虚表关联、非 `OSObject` `__ZTV` 扫描与 `CPlusPlusClassIndexStore` 自动桥接** —— 改动地图 `MachOKernelCache` 第 5–7 行
   - 依赖：步骤 7
   - 行为：动态定位 `__ZTV8OSObject` 的 `getMetaClass()` 槽位关联主虚表；收集剩余有符号 `__ZTV*` 构成非 `OSObject` C++ 类；通过自动注册桥接使 `CPlusPlusClassIndexStore.shared` 直接返回内核与 kext 的业务类、`Foo::MetaClass`、跨 kext 基类与虚函数覆盖信息。
   - 验收：`cd MachOKernelCache && USING_LOCAL_DEPENDENCIES=1 queued-build swift test --scratch-path /Volumes/DerivedData/Agents.noindex/antigravity/SwiftPM/MachOKernelCache --filter SystemKernelCacheCensusTests` → 退出码 0，在本机 macOS 27 kernelcache 上验证 `OSMetaClass` 覆盖率 ≥ 99%（含 `IOService`/`IOSurface` 跨 kext 继承与虚函数补名）且不触发全量百万级 fixup 分配。
   - 证据：Ultra 远端验收通过（`MachOKernelCache` commit `3f6a556` + `MachOKitExtensions` commit `a2ca5d9`，`MachOKernelCacheTests` 10/10 全部绿灯；`autoRegistrationRegistersProviderOnSharedRegistry` 通过；`IOSurfaceRoot` 272 虚表槽正确跨 kext 补名 262 继承 / 10 覆写）。

C3. **检查点：三仓端到端实机普查验收** —— 依赖：步骤 6、7、8
   - 验收：记录本机 macOS 27 kernelcache（IMG4/LZFSE `MH_FILESET`）与独立 `/System/Library/Kernels/kernel.release.t6000` 的全量恢复类数、虚表数、跨 kext 补名数、耗时与峰值内存，并写入本提案「实测结果」。
   - 证据：Ultra 全量实机普查通过（退出码 0，18/18 测试绿灯）：macOS 27 Preboot kernelcache（355 镜像）恢复 3,826 个 IOKit 类（99.74%）、3,800 个主虚表、3,824 个元类虚表、843 个非 OSObject 虚表、4,170 个 `.pureVirtual` 纯虚槽位，运行态峰值 RSS 276 MB；独立 `kernel.release.t6000` 恢复 155/155 IOKit 类及主虚表（1.47s），同时验证零填充 BSS 符号（`__ZN7OSArray10gMetaClassE`）与 BSS 尾部之后段（`__HIBDATA`）的 chained fixups 文件偏移解析。

## 实测结果

以下数据在 `JH's Mac Studio Ultra`（M3 Ultra，macOS 27.2）上以 Debug 配置跑完 `MachOKernelCacheTests`（18/18 绿灯，三仓全部回归套件通过）实测采集：

| 样本 | 镜像数 | IOKit 类（vs `gMetaClass` 符号） | 主虚表 | 元类虚表 | 非 `OSObject` 虚表 | 纯虚槽位 | 耗时（Debug） | 峰值 RSS |
|------|-------:|--------------------------------:|-------:|---------:|-------------------:|---------:|--------------:|---------:|
| macOS 27 Preboot `kernelcache`（IMG4/LZFSE `MH_FILESET`） | 355 | **3,826** / 3,836（**99.74%**） | **3,800**（99.32%） | **3,824**（99.95%） | **843** | **4,170** | 开包复用 0.002s（首次 0.147s）；全量 19.42s | **276 MB**（289,456,128 B） |
| `/System/Library/Kernels/kernel.release.t6000`（独立 arm64e `MH_EXECUTE`） | 1 | **155** | **155**（100%） | — | **1** | — | 1.47s | 同进程内测 |

- **跨 kext 虚函数命名实测（`com.apple.iokit.IOSurface` → `com.apple.kernel`）**：`IOSurfaceRoot` 识别父类 `IOService`（位于 `com.apple.kernel`），主虚表共 **272** 槽，经 `CPlusPlusClassIndexStore.shared` 自动补全 **262** 个跨镜像继承槽与 **10** 个覆写槽；`IOSurfaceRoot::MetaClass` 独立保留、跨镜像链接父类 `OSMetaClass`（位于 `com.apple.kernel` 的 `__ZTV11OSMetaClass`）并正确解析继承/覆写的 `OSMetaClass` 虚函数。
- **自动注册与零全量 fixup 展开**：链接 `MachOKernelCache` 后 `__attribute__((constructor))` 自动将提供者注册进 `CPlusPlusClassProviderRegistry.shared`；外层与子镜像全部走按页区间 chained fixups 且同 fileset 355 个子镜像共享单个 `FilesetImageLocator`，整个测试进程（含同时加载两份大型内核）峰值 RSS 仅 **276 MB**。

## 后续项

- **历史 kernelcache 格式兼容（iOS 12–15）**：补齐 `__TEXT.__thread_starts` 静态链接 kernelcache、旧版 prelinked `__PRELINK_INFO`（`IOCFUnserialize`）与 codeless kext 头处理，待实际需要逆向旧版 iOS 固件时再加。
- **传统重定位独立 `.kext`（x86_64 `extreloff`/`locreloff`）**：在 `ImagePointerSlots` 补齐 `LC_DYSYMTAB` 经典重定位解码，以支持未采用 chained fixups 的独立 x86_64 `.kext`。
- **ARM64e 虚表 PAC diversity 辅助恢复**：参考 `iometa` 利用 16-bit PAC diversity 对完全 stripped 的 iOS kernelcache 虚函数槽辅助匹配方法名。
- **辅助内核集合（`AuxKC` / `cacheLevel > 0`）**：将 `DYLD_CHAINED_PTR_64_KERNEL_CACHE` 的多级 `cacheLevel` 解析接到 BootKC + AuxKC 联合打开场景。
- **`RuntimeViewer` 与 `Machina` 消费层接入**：待三仓库层与 API 稳定发版后另起提案接入（`RuntimeViewer` 需沿用官方/开源构建 trait 隔离私有 `MachOKernelCache`）。

## 决策日志

| 日期 | 变更 | 说明 |
|------|------|------|
| 2026-12-21 | Created as Draft | 启动跨仓 kernelcache 解析与无 RTTI C++ 类恢复提案，主提案维护于 `MachOKitExtensions`。 |
| 2026-12-21 | 可选工序 | 选用「带验收」「独立方案对比」「做小实验」三项可选工序。 |
| 2026-12-21 | 仓库与边界定案 | 仅处理 kernelcache（DriverKit 由另一工作线负责）；核心解析不放 RuntimeViewer；新建独立私有包 `MachOKernelCache`（放 `MxIris-Reverse-Engineering/` 下），`MachOKit` 保持纯 Mach-O 层且不破 Linux 构建，`MachOKitExtensions` 保持通用设施与扩展点。 |
| 2026-12-21 | 否决放进 `MachOKit` 或 `MachOKitExtensions` 内部 | IMG4/LZFSE 解包与 IOKit `OSMetaClass` 静态模拟体量独立且具内核领域特性，抽为独立库可避免 `MachOKit` 维护 Apple/Linux 条件编译与 `MachOKitExtensions` 膨胀。 |
| 2026-12-21 | 独立方案对比 | 差异 6 处：查证吸收 5 处（动态查 `getMetaClass()` 槽位、分离 `__TEXT_EXEC` 可执行段、同步修 `MachORepresentableWithCache+.swift` 与 `SymbolSweep`、追踪 `str [x0]` 恢复 `metaVtable`、按页区间解码百万级 fixups），转小实验验证 2 处（`__mod_init_func` 覆盖率与独立 `.kext` 重定位格式），转用户取舍 4 处。 |
| 2026-12-21 | 定案 4 项 API 与范围取舍 | 压缩载荷落盘缓存后 `mmap`（否决改造 `MachOKit` 支持内存 `Data`）；`CPlusPlusClass` 走 3.x 纯增量兼容（否决 4.0.0 改 `typeInfoOffset: Int?`）；注入 `CPlusPlusClassIndexStore` 时保留业务类与 `Foo::MetaClass`；第一阶段聚焦现代 `MH_FILESET`、IMG4/IM4P 与带 chained fixups 的独立内核/kext（经典 reloc 独立 kext 与 iOS 12–15 旧格式进后续项）。 |
| 2026-12-21 | Accepted | 用户批准提案并授权创建私有仓库 `MxIris-Reverse-Engineering/MachOKernelCache`，确认在当前会话逐步实现并启用带验收。 |
| 2026-12-22 | Implemented | 落地编号 0009，随 `MachOKit` 0.55.104 与 `MachOKitExtensions` 3.9.0 发布；5 份配套实现说明已同批更新，无需新建独立使用指南，项目未设术语表且无跨项目新术语需登记。 |
