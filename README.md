# 浮页 Swift 原生版

iOS 16+，SwiftUI。奶油白月璃液态玻璃、底部滑动玻璃胶囊导航、首页 / 藏书 / 发现 / 我的四页。
书源引擎走 JVM 桥（LegadoCoreEngine.xcframework）接入点，当前为协议 + 占位实现，未接入时如实报错、不假装可用。

## 构建方式

### GitHub macOS CI（推荐，无 Mac 时）
仓库 `.github/workflows/ios.yml`：macOS runner 安装 XcodeGen 生成工程，
`xcodebuild -scheme Fuye -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO`
构建未签名 IPA 并上传 artifact。workflow 文件需仓库所有者手动添加（GitHub 不允许应用代写）。

### 本地 Xcode
```bash
brew install xcodegen
xcodegen generate
open Fuye.xcodeproj
```
最低 iOS 16.0，包名 `com.moyue.app`（与 Flutter 版一致）。

## JVM 引擎接入点
`Fuye/Engine/LegadoJvmEngineAdapter.swift`：把 CI 编好的
`LegadoCoreEngine.xcframework` 放到 `Frameworks/` 并在 `project.yml` 链接，
再实现动作映射（book.search / book.explore / book.info / book.toc / book.content / source.login）。
引擎核心为 GPL-3.0：分发带引擎的包必须同时提供对应源码，上架前单独评估。
本工程代码为自研，未复制 Leaflow 代码，仅借鉴动作划分思路。

## 与 Flutter 版功能对照

| 功能 | Flutter 版 | Swift 版 |
| --- | --- | --- |
| 四页 + 玻璃胶囊导航 | ✅ | ✅ 玻璃双轨（iOS 26 真液态玻璃 glassEffect，16–25 材质模拟） |
| 发现六版式（素页/一屏一书/混排流/源流/源墙/源塔罗） | ✅ | ✅ 六版式原生重画，切换只换版式记住选择；无书数/分类数、不重复源名、状态真实才显示、加载更多追加 |
| 选源底部抽屉胶囊云 | ✅ | ✅ 骨架 |
| 书源管理 / 导入识别检测 | ✅ | ✅ 链接/粘贴/文件导入，识别页并发检测勾选，配置默认只测搜索 8 并发 10 秒 |
| 搜索流式合并 / 换源匹配 | ✅ | ✅ 流式聚合先回先显、同书多源合并、精确匹配置顶；换源匹配阶段 3 |
| 详情目录卡 / 阅读分页三档阅读感 | ✅ | ✅ 目录首章/最新/展开，高度分页测高拆段，三档+自定义，进度落盘 |
| 真实段评 / 本章说 / 作者说 | ✅ | ✅ 气泡段末内联、点开只该段；本章说章末真实前三条、无则不显示；数据待 JVM 引擎 book.comments |
| 主题包工坊 / 首页小组件 | ✅ | ✅ 主题整套替换全局换色、可删同名覆盖、导入导出；首页小组件编辑增删拖动缩放、真实数据 |
| 本地导入 EPUB/TXT/漫画/视频 | ✅ | ✅ 自写 zip 读取、EPUB 封面三声明+图片章节、TXT 编码探测切章、漫画双模式、视频 AVPlayer 续播 |
| JVM 书源引擎 | 安卓已接、iOS 待编 | 接口层就绪，待 xcframework |

## 分阶段计划
1. **骨架（本版）**：工程、主题、四页、导航、引擎协议、数据模型、CI。
2. **核心流程（本版）**：玻璃双轨、书源导入识别检测、搜索流式聚合、详情目录、阅读分页与三档阅读感、藏书持久化与接着读。xcframework 接入真引擎待 CI 编出后链接。
3. **特色版式与长尾（本版）**：发现六版式、段评/本章说、主题包全局换色、首页小组件编辑、本地导入 EPUB/TXT/漫画/视频。剩余：xcframework 接入真引擎（段评/推荐池随之真实）、换源匹配、CI 首轮编译修复与真机手势验收。
