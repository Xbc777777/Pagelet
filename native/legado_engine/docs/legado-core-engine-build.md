# LegadoCoreEngine.xcframework 构建指南

`Leaflow.xcodeproj` 依赖 `LegadoJvmEngine/dist/LegadoCoreEngine.xcframework`。该框架内嵌了精简版 OpenJDK Mobile（Zero 解释器 + 13 个标准模块 `jimage`）、Legado 核心 Kotlin/Java 引擎（`legado-core-all.jar`）以及 ObjC++ JNI 桥接层（`LegadoEngine.mm`），总体积约 127 MB，因此未直接提交至 Git 仓库，需要本地复现构建（或从 Release 下载预构建产物放入该路径）。

---

## 1. 工具链目录约定

所有构建脚本默认使用隔离目录 `$HOME/.local/legado-toolchain`（不污染系统环境）：

- **JDK 21**（需提前准备）：`$HOME/.local/legado-toolchain/jdk21/Contents/Home`（用于运行 Gradle 8.13 与编译 Kotlin/JVM 21 目标字节码）
- **Boot JDK 26.0.2**、**GNU M4 / Autoconf / Make**、**Gradle 8.13**、**libffi 3.5.2 (iOS 静态库)** 与 **`openjdk/mobile` 源码**：由 `OpenJdkMobile/scripts/setup_toolchain.sh` 自动下载并编译安装到 `$HOME/.local/legado-toolchain`
- **Xcode & Command Line Tools**：Xcode 26.5+

---

## 2. 从零构建步骤

### 第 1 步：准备 JDK 21

将 macOS 版 JDK 21（如 Eclipse Temurin 21）安装或软链接到：

```bash
$HOME/.local/legado-toolchain/jdk21/Contents/Home
```

验证：

```bash
"$HOME/.local/legado-toolchain/jdk21/Contents/Home/bin/java" -version
```

### 第 2 步：初始化 OpenJDK Mobile 构建工具链

```bash
bash OpenJdkMobile/scripts/setup_toolchain.sh
```

脚本会自动准备 Boot JDK 26、GNU 构建工具、Gradle 8.13、跨平台编译好的 `libffi-ios`（`device` / `simulator-x86_64` / `simulator-arm64`），并浅克隆 `https://github.com/openjdk/mobile.git` 到 `$HOME/.local/legado-toolchain/src/openjdk-mobile`。

### 第 3 步：编译 Host JDK 与 iOS OpenJDK 静态库

1. **编译 macOS Host JDK**（用于后续打包 `jimage` 时调用同版本 `jmod` / `jlink`）：

   ```bash
   cd "$HOME/.local/legado-toolchain/src/openjdk-mobile"
   PATH="$HOME/.local/legado-toolchain/tools/bin:$PATH" \
     bash configure \
       --with-conf-name=macosx-x86_64-server-release \
       --with-boot-jdk="$HOME/.local/legado-toolchain/jdk26/Contents/Home" \
       --disable-warnings-as-errors \
       --enable-headless-only
   PATH="$HOME/.local/legado-toolchain/tools/bin:$PATH" \
     make CONF=macosx-x86_64-server-release JOBS="$(sysctl -n hw.ncpu)" jdk-image
   ```

2. **编译 iOS 真机（arm64）与模拟器（x86_64）静态库**：

   ```bash
   bash OpenJdkMobile/scripts/build_openjdk_ios.sh all
   ```

   该命令会依次构建：
   - `iossim-x86_64-zero-release`（iOS 模拟器 `x86_64`）
   - `ios-aarch64-zero-release`（iOS 真机 `arm64`）

   （如需单独构建某个切片，可传参 `sim-x86_64`、`sim-arm64` 或 `device`。）

### 第 4 步：打包 `LegadoCoreEngine.xcframework`

回到项目根目录执行：

```bash
bash LegadoJvmEngine/scripts/build_xcframework.sh
```

脚本会依次完成：
1. 调用 Gradle `fatJar` 任务构建 `LegadoJvmEngine/build/libs/legado-core-all.jar`；
2. 用 `jmod` / `jlink` 组装包含 13 个核心模块的精简 `jimage`（`java.base`、`java.logging`、`java.xml`、`java.naming`、`java.sql`、`java.prefs`、`java.security.sasl`、`java.transaction.xa`、`jdk.crypto.ec`、`jdk.charsets`、`jdk.localedata`、`jdk.unsupported`、`jdk.net`）；
3. 将 OpenJDK 静态库、`libffi.a` 与 `LegadoJvmEngine/objc/LegadoEngine.mm` 链接为动态框架，并内嵌 `modules`、`tzdb.dat`、`cacerts` 与 `legado-core-all.jar`；
4. 使用 `xcodebuild -create-xcframework` 生成最终产物：

```text
LegadoJvmEngine/dist/LegadoCoreEngine.xcframework
```

> **提示**：默认打包的模拟器切片为 `x86_64`（真机切片为 `arm64`）。在 Apple Silicon Mac 上运行 iOS 模拟器时，请在 Xcode 中选择 Rosetta 模拟器目标，或使用 `iphoneos (arm64)` 真机构建。

---

## 3. 常用开发命令

### 运行 JVM 侧单元测试

```bash
JAVA_HOME="$HOME/.local/legado-toolchain/jdk21/Contents/Home" \
  "$HOME/.local/legado-toolchain/gradle/bin/gradle" -p LegadoJvmEngine --no-daemon test
```

### 校验与上游 Legado 核心的同步状态（可选）

```bash
python3 LegadoJvmEngine/scripts/sync_upstream_legado.py --legado-root /path/to/legado --check
```
