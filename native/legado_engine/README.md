# native/legado_engine — Legado JVM 引擎源码（vendored）

2026-12-17 从 Leaflow intake 快照（`Leaflow-HEAD`，无上游仓库地址/提交号
可考）原样 vendored 进本仓库，未做任何修改：

| 路径 | 来源 | 说明 |
| --- | --- | --- |
| `LegadoJvmEngine/` | Leaflow `LegadoJvmEngine/` | Kotlin/Java Legado 核心引擎 + ObjC++ JNI 桥（`objc/LegadoEngine.h/.mm`）+ `scripts/build_xcframework.sh` |
| `OpenJdkMobile/` | Leaflow `OpenJdkMobile/` | OpenJDK Mobile 工具链与 iOS 交叉编译脚本（`scripts/setup_toolchain.sh`、`scripts/build_openjdk_ios.sh`） |
| `docs/legado-core-engine-build.md` | Leaflow `docs/` | xcframework 本地复现构建指南 |
| `LICENSE.gpl-3.0` | Leaflow `LICENSE` | GPL-3.0 全文 |

为什么 vendored 而不是 CI 里 clone 上游：intake 快照没有可核实的上游
仓库地址；把源码随仓分发同时满足 GPL-3.0 的对应源码要求（见
`docs/ios-legado-jvm.md` 许可一节）。引擎源码约 2.5MB、全文本，
可随普通提交推送；构建产物 `LegadoCoreEngine.xcframework`（约 127MB）
不入库，由 CI 编译并缓存。

构建入口（macOS + Xcode 26.5+ + JDK 21，细节见
`docs/legado-core-engine-build.md` 与 `docs/ios-legado-jvm.md`）：

```bash
bash native/legado_engine/OpenJdkMobile/scripts/setup_toolchain.sh
# 编译 macOS Host JDK（见 docs/legado-core-engine-build.md 第 3 步）
bash native/legado_engine/OpenJdkMobile/scripts/build_openjdk_ios.sh all
bash native/legado_engine/LegadoJvmEngine/scripts/build_xcframework.sh
# 产物：native/legado_engine/LegadoJvmEngine/dist/LegadoCoreEngine.xcframework
```

注意脚本假设 x86_64 Mac 主机（Boot JDK 26 为 macos-x64、Host JDK 配置名
`macosx-x86_64-server-release`、模拟器切片 x86_64）。GitHub Actions 因此
使用 Intel runner（`macos-26-intel`），见 workflow 替换稿
`docs/release-workflow-with-legado-jvm.yml`。

许可：本目录代码 GPL-3.0（Leaflow / Legado）；构建时下载的 OpenJDK
Mobile 为 GPL-2.0 + Classpath Exception；浮页自身同为 GPL-3.0
（仓库根 `LICENSE`）。
