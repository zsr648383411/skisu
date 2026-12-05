# S10 国行 (SM-G9730) SukiSU-Nova 内核

三星 Galaxy S10 国行 **SM-G9730**（beyond1q / 骁龙 855 / SM8150）的 4.14 内核，
内建 **SukiSU-Nova** 内核级 root，通过 GitHub Actions 云端编译，产出可直接刷入的
AnyKernel3 卡刷包。

> 本仓库只包含**编译流水线**，不含内核源码。源码在编译时从上游克隆，保持干净可复现。

---

## 为什么不能在自己电脑上编

内核编译必须在 Linux 下进行（需要 GNU make、binutils、Python、符号链接、大小写敏感文件系统）。
本机是 Windows + 双核 + 4GB 内存，且没有 WSL，直接编译这条路走不通。
GitHub Actions 免费提供 4 核 / 16GB 的 Ubuntu 22.04 机器，单次编译约 15–25 分钟。

---

## 用起来（3 步建仓 + 2 步编译）

### 1. 建一个空仓库并上传本目录

在 GitHub 新建一个**空**仓库（比如 `s10-kernel`），然后：

```bash
cd s10-sukisu-kernel
git init
git add .
git commit -m "S10 G9730 kernel build"
git branch -M main
git remote add origin https://github.com/<你的用户名>/s10-kernel.git
git push -u origin main
```

### 2. 第 ① 步：编纯净基线，只验证「能不能开机」

仓库页面 → **Actions** → 左侧 `Build S10 G9730 Kernel` → **Run workflow**，
`build_mode` 选 **`stock`** → Run。

产物：`S10-G9730-STOCK-BASELINE-4.14.357-日期.zip`

**刷入 → 确认能正常开机进系统 → 打电话、WiFi、相机随便试试。**

> 这个包**没有 root**，是刻意的。它只做一件事：证明「源码 + 高通 clang 10.0.6 +
> RKP 保护」这套组合在你的机器上能正常启动。这一步过了，后面出问题就一定是
> SukiSU 相关的，排查范围立刻缩小一半。

**如果这一步就开不了机**，问题在内核基线或 vbmeta，与 root 无关，
用 Odin 刷回原厂 `boot.img` 恢复后，把日志贴给我。

### 3. 第 ② 步：叠加 SukiSU-Nova

基线验证通过后，**再跑一次** Actions，`build_mode` 选 **`sukisu`**。

| 选项 | 说明 |
|---|---|
| `build_mode` | `stock` = 纯净基线；`sukisu` = 内建 root |
| `enable_kpm` | 内建 KPM 模块。**默认关闭**，4.14 需额外回移 `set_memory.h`，且可能影响稳定性 |
| `ksu_version` | 指定 SukiSU-Nova 的 tag/commit，留空 = 最新 tag |

产物：`S10-G9730-SukiSU-Nova-4.14.357-日期.zip`

刷入后安装对应版本的 **SukiSU-Nova 管理器** APK，打开应显示已获得 root。

---

## 刷入前必读

> **这是替换 boot 分区的内核刷机包，操作不当会导致开不了机。**

- **前提**：手机已解锁 BL（Knox 已熔断）。未解锁的设备无法刷入任何自编内核。
- **必须保留原厂 boot 备份**：用 TWRP 或 Odin 把当前 `boot.img` 备份到电脑。
  变砖后用 Odin 单刷 `AP` 里解出的原版 `boot.img` 即可救回（你 `D:\e` 里的
  `boot.img.lz4` 就是原厂镜像，**务必先留好**）。
- **系统版本要匹配**：本内核对应三星 Android 12（OneUI 4）源码。
  你的固件是 `G9730ZCU8HZE1`，基线一致。
- **刷入方式**：TWRP → 安装 → 选择 zip → 滑动确认。
  AnyKernel3 会自动解包原 boot、替换内核、按原参数重打包并回写。

### 关于防回滚 / vbmeta

`anykernel.sh` 里设了 `PATCH_VBMETA_FLAG=0`（不改 vbmeta）。如果刷完卡在开机 logo，
说明 AVB 校验没过，需要另外用 Magisk / SukiSU 管理器给 `vbmeta` 打禁用校验补丁，
或单刷一个 `vbmeta` 空白签名镜像。**先备份，再动手。**

### 首次开机

开机后安装 **SukiSU-Nova 管理器** APK（版本需与内核内建的 SukiSU 一致），
打开应显示已获得 root。若显示未安装，通常是管理器版本与内核版本不匹配。

---

## 技术要点（改之前请先看）

这套参数不是随便填的，每一条都对应一个真实的坑：

| 项 | 值 | 为什么 |
|---|---|---|
| 内核源码 | [`fengkeqei/android_kernel_samsung_sm8150`](https://github.com/fengkeqei/android_kernel_samsung_sm8150) `main` | 唯一明确标注「适用于 SM-G9730」且从三星官方 4.14.190 源码前移维护的仓库 |
| 版本 | 4.14.357-openela | 4.14.190 是 TZ 烧录时的布局基线，**不能 rebase 到新版**，只能在其上前移 |
| defconfig | `beyond1qlte_usa_single_defconfig` | 仓库内唯一的 S10 配置 |
| 编译器 | 高通 Snapdragon LLVM **10.0.6** | 换新版 clang 会让 RKP CFP 插桩和 TrustZone 校验对不上 → 开机 BRK 崩溃 |
| binutils | NDK **r16b** (`aarch64-linux-android-4.9`) | 内核树按 binutils 2.27 的行为编写 |
| Python | RKP 用 **python2.7**，FIPS 用 **python3** | `scripts/rkp_cfp/instrument.py` 是 py2 代码（`xrange`/`print` 语句）；`fips_crypto_integrity.py` 是 py3，靠 shebang 调用 |
| RKP | 保持开启 | `CONFIG_RKP_CFP/KDP/NS_PROT/DMAP_PROT` 是三星原厂配置，关掉反而可能与 TZ 不匹配 |
| `CONFIG_KPROBES` | **sukisu 模式必须显式开启** | `CONFIG_KSU` 依赖 `KPROBES && EXT4_FS`，而 `KPROBES` 是 `bool` 且无 `default y`（默认关闭）。不开它，`CONFIG_KSU` 会被 `olddefconfig` **静默丢弃** |

关键机制：`scripts/link-vmlinux.sh` 用**裸 `python` 命令**调用 RKP 插桩脚本，
所以脚本把 `python` 通过 shim 映射到 `python2.7`；而 FIPS 脚本有自己的
`#!/usr/bin/env python3` shebang，不受影响。

### 两种构建模式

| 模式 | 做什么 | 校验 |
|---|---|---|
| `stock` | 不集成 SukiSU，`CONFIG_KSU` 保持关闭 | 正向校验 RKP/KALLSYMS 全为 `y`，**反向校验 `CONFIG_KSU` 必须为 `n`** |
| `sukisu` | 集成 SukiSU，开启 `KPROBES` + `KSU` | 额外正向校验 `CONFIG_KSU/KPROBES/EXT4_FS` 全为 `y` |

任一校验失败立即终止，避免打出「编译成功但没 root」或「基线其实不干净」的包。
刷机包文件名带 `STOCK-BASELINE` / `SukiSU-Nova` 前缀，TWRP 里也能从
`kernel.string` 一眼分辨，不会刷错。

---

## 目录结构

```
.
├── .github/workflows/build.yml   # Actions 流水线
├── scripts/build.sh              # 编译主脚本（依赖安装→工具链→源码→SukiSU→编译→打包）
└── README.md
```

## 常见问题

**Q: 编译卡在 `RKP_CFP : instrumenting vmlinux` 报 SyntaxError？**
A: `python` 没指到 python2.7。检查 `install_deps` 是否装上 `python2`。

**Q: 报 `mkimage: command not found`？**
A: 缺 `u-boot-tools`。已在依赖列表里，若失败请重跑。

**Q: 编译成功但刷入后不开机？**
A: 先分清是哪一步：① **stock 基线就开不了机** → 问题在内核/RKP/vbmeta，与 root 无关，
  用 Odin 刷回原厂 `boot.img`，把 `build.log` 给我；② **stock 能开机、sukisu 不能** →
  问题在 SukiSU 集成，检查 `CONFIG_KSU/KPROBES` 是否真的为 `y`（日志里有 ✓ 列表）；
③ 两者都卡开机 logo → 多半是 vbmeta AVB 校验（见上文）。

**Q: stock 包刷完没有 root？**
A: 正常，这个包本来就不带 root，只用来验证能开机。

**Q: 想换内核源码或分支？**
A: 在 workflow 的 `env:` 里设 `KERNEL_REPO` / `KERNEL_BRANCH` / `DEFCONFIG` 即可，
无需改脚本。

---

## 免责声明

刷机有风险，可能导致设备变砖、数据丢失、保修失效（三星设备解锁即熔断 Knox）。
请务必先备份原厂 boot 与个人数据，自行承担操作后果。
