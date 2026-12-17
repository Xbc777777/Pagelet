# 浮页 Swift 版 Legado JVM 引擎接入

2026-12-17 落地（本地未推送）。目标：Swift 版书源检测/搜索/发现/
详情/目录/正文走真 JVM 引擎（内嵌 OpenJDK Mobile + Legado
Kotlin/Java 核心），替换原占位适配器；无引擎时如实报不可用。

## 本次改动

| 文件 | 说明 |
| --- | --- |
| `Fuye/Engine/LegadoHost.swift` | 五原语宿主（无头 WKWebView、toast/openUrl/copyText、cookie 镜像、platformQuery、域事件），移植自 Flutter 基线 `ios/Runner/MoyueLegadoHost.swift`（浮页原创）。验证码/网页登录仍降级返回空 |
| `Fuye/Engine/LegadoRuntime.swift` | JVM 启动状态机 + invoke 队列 + 超时/cancel，移植自 Flutter 基线桥的 Runtime，去掉 Flutter 通道层 |
| `Fuye/Engine/LegadoJvmEngineAdapter.swift` | 真适配器：book.search/explore/info/toc/content + source.login，payload/字段与 Dart 侧 LegadoPlatformEngine 一致；详情空封面保留列表封面 |
| `Fuye/FuyeApp.swift` | 启动后台预热 JVM（未链接时空操作） |
| `native/legado_engine/` | 引擎源码 vendored（2.5MB 全文本，与 Flutter 基线同一份）：LegadoJvmEngine + OpenJdkMobile + GPL-3.0 全文 |
| `LICENSE` | GPL-3.0（仓库根） |
| `docs/workflow-with-legado-jvm.yml` | CI 替换稿，需用户手动粘贴覆盖 Pagelet 仓库 workflow（GitHub App 无权写 workflow） |

评论（段评/本章说）：引擎有 `book.reviews` 动作，但 payload/结果
结构未核实，适配器暂返回空（整块不显示、不造假），核实
WebBookService.handleReviews 后再映射。

## 为什么本地编不了 xcframework

`build_xcframework.sh` 假设 macOS x86_64 主机（xcrun clang、
xcodebuild -create-xcframework、Boot JDK macos-x64、Host JDK
macosx-x86_64），且 OpenJDK 冷构建数小时。本机 Linux xtool 只能
编 App 本身（已验证：无 framework 路径 Build complete）。
xcframework 只能由 CI 的 macos-26-intel job 编（约 127MB，
actions/cache 缓存，源码不变命中缓存分钟级；macOS 分钟 10 倍计费，
冷构建注意额度）。失败降级打 `-nojvm` 包，不静默冒充。

## 链接方式

CI 拿到 xcframework 后放 `Frameworks/`，脚本给 project.yml 的
Fuye target 注入 dependencies（embed + codeSign）再 xcodegen；
本地 project.yml 保持无 framework 引用，无引擎照常编译。
带 JVM 包 iOS 16.0+（与现部署目标一致）。

## GPL-3.0 义务

引擎核心 GPL-3.0、OpenJDK Mobile GPL-2.0+Classpath Exception。
链接分发时整个 App 对应源码须按 GPL-3.0 提供给收到二进制的人；
引擎源码已 vendored 进仓库即为此。仓库私有期间若把带 JVM 的 IPA
发给他人，需同时提供对应源码。App Store 上架另有兼容性/ATS/动态
JS 审核风险，当前自签分发不受此限。

## 未验证 / 风险

- 带 framework 的编译从未跑过（本地无 xcframework）：宿主/运行时
  的 canImport 真实现分支只做过静态对齐，首次 CI 预期修一轮。
- JVM 冷启动时长、内存、真机适配源数量：装机检测后才知道，
  不报理论数。
- 自签工具需一并签 LegadoCoreEngine.framework，装机闪退先查签名链。
