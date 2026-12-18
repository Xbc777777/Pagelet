import SwiftUI
import UIKit

// MARK: - 漫画阅读器（竖滑 / 横翻 / 捏合缩放 / 进度续读）
//
// - 竖滑：LazyVStack 整页宽连续滚动，点页进全屏捏合放大；
// - 横翻：TabView 分页，页内直接捏合缩放、双击放大/还原、放大后拖动平移；
// - 进度走 store.recordProgress（pageIndex = 页码），进接着读；
// - 模式选择用 Persistence 自己的键持久化，不动 AppStore。

struct ZoomImageItem: Identifiable {
    var path: String
    var id: String { path }
}

/// 本地图片普通展示（降采样 + 缓存，异步解码不卡滚动）。
struct LocalFileImageView: View {
    var path: String
    var maxPixel: CGFloat = 1600
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else if failed {
                ZStack {
                    Color.gray.opacity(0.15)
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .foregroundStyle(Yueli.secondary)
                        Text("图片无法显示").font(.caption).foregroundStyle(Yueli.secondary)
                    }
                }
                .frame(minHeight: 180)
            } else {
                ZStack {
                    Color.gray.opacity(0.10)
                    ProgressView()
                }
                .frame(minHeight: 180)
            }
        }
        .task(id: path) {
            let targetPath = path
            let targetPixel = maxPixel
            let loaded = await Task.detached(priority: .userInitiated) {
                LocalImageLoader.image(atPath: targetPath, maxPixel: targetPixel)
            }.value
            if let loaded {
                image = loaded
                failed = false
            } else {
                failed = true
            }
        }
    }
}

/// 可捏合缩放的图片：捏合 1–4 倍、放大后拖动平移、双击在 1 / 2.5 倍间切换。
struct ZoomableImageView: View {
    var path: String
    var maxPixel: CGFloat = 2200
    @State private var image: UIImage?
    @State private var failed = false
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            Group {
                if let image {
                    let fitted = fittedSize(imageSize: image.size, in: geo.size)
                    if scale > 1.01 {
                        imageView(image, size: fitted).gesture(panGesture)
                    } else {
                        imageView(image, size: fitted)
                    }
                } else if failed {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 28)).foregroundStyle(.white.opacity(0.7))
                        Text("图片无法显示").font(.subheadline).foregroundStyle(.white.opacity(0.7))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .task(id: path) {
            scale = 1
            lastScale = 1
            offset = .zero
            lastOffset = .zero
            let targetPath = path
            let targetPixel = maxPixel
            let loaded = await Task.detached(priority: .userInitiated) {
                LocalImageLoader.image(atPath: targetPath, maxPixel: targetPixel)
            }.value
            if let loaded {
                image = loaded
                failed = false
            } else {
                failed = true
            }
        }
    }

    private func imageView(_ image: UIImage, size: CGSize) -> some View {
        Image(uiImage: image)
            .resizable()
            .frame(width: size.width, height: size.height)
            .scaleEffect(scale)
            .offset(offset)
            .gesture(magnificationGesture)
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.22)) {
                    if scale > 1.01 {
                        scale = 1
                        lastScale = 1
                        offset = .zero
                        lastOffset = .zero
                    } else {
                        scale = 2.5
                        lastScale = 2.5
                    }
                }
            }
    }

    private var magnificationGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(max(lastScale * value, 1), 4)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1.01 {
                    withAnimation(.easeOut(duration: 0.18)) {
                        scale = 1
                        offset = .zero
                    }
                    lastScale = 1
                    lastOffset = .zero
                }
            }
    }

    private var panGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height)
            }
            .onEnded { _ in
                lastOffset = offset
            }
    }

    private func fittedSize(imageSize: CGSize, in container: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0,
              container.width > 0, container.height > 0 else {
            return container
        }
        let ratio = min(container.width / imageSize.width,
                        container.height / imageSize.height)
        return CGSize(width: imageSize.width * ratio, height: imageSize.height * ratio)
    }
}

struct ComicReaderView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    var book: Book
    var record: LocalBookRecord
    var startPage: Int = 0

    /// 0 竖滑 / 1 横翻
    @State private var mode: Int = Persistence.load(Int.self, name: "comicReaderMode", fallback: 0)
    @State private var pageIndex = 0
    @State private var sliderValue: Double = 1
    @State private var jumpTarget: Int?
    @State private var zoomImage: ZoomImageItem?
    @State private var sessionStart = Date()
    @State private var lastProgressSave = Date.distantPast
    @State private var didRestore = false
    @State private var restoreSettled = false
    @State private var showMore = false
    @State private var showPages = false
    @State private var showGear = false

    private var pageCount: Int { record.pageFiles.count }
    private var backdrop: Color { Color(red: 0.07, green: 0.065, blue: 0.06) }
    /// 深色画布上的浮岛墨色（与文本阅读深色纸面一致的奶油字）。
    private var islandInk: Color { Color(red: 0.969, green: 0.945, blue: 0.898) }
    private var islandSecondary: Color { Color.white.opacity(0.62) }

    var body: some View { content.hidesTabBar() }
    private var content: some View {
        ZStack {
            backdrop.ignoresSafeArea()
            if pageCount == 0 {
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 30)).foregroundStyle(.white.opacity(0.7))
                    Text("没有可显示的漫画页").foregroundStyle(.white.opacity(0.7))
                }
            } else if mode == 0 {
                verticalReader
            } else {
                horizontalReader
            }
            if pageCount > 0 { islands }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showMore) { moreSheet.glassSheet() }
        .sheet(isPresented: $showPages) { pagesSheet.glassSheet() }
        .sheet(isPresented: $showGear) { gearSheet.glassSheet() }
        .onAppear {
            sessionStart = Date()
            if !didRestore {
                didRestore = true
                pageIndex = min(max(startPage, 0), max(pageCount - 1, 0))
                sliderValue = Double(pageIndex + 1)
                if mode == 0 {
                    jumpTarget = pageIndex
                }
                saveProgress(force: true)
            }
        }
        .onChange(of: pageIndex) { newValue in
            sliderValue = Double(newValue + 1)
            saveProgress(force: false)
        }
        .onChange(of: mode) { newMode in
            Persistence.save(newMode, name: "comicReaderMode")
            if newMode == 0 {
                jumpTarget = pageIndex
            }
        }
        .onDisappear {
            saveProgress(force: true)
            ReadingActivityStore.record(
                seconds: min(Date().timeIntervalSince(sessionStart), 4 * 3600),
                pages: 0)
        }
        .fullScreenCover(item: $zoomImage) { item in
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                ZoomableImageView(path: item.path)
                Button {
                    zoomImage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 30)).foregroundStyle(.white.opacity(0.85))
                }
                .padding(18)
            }
        }
    }

    // MARK: 竖滑

    private var verticalReader: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(record.pageFiles.indices, id: \.self) { index in
                        let path = LocalLibrary.fileURL(
                            for: record, relative: record.pageFiles[index]).path
                        LocalFileImageView(path: path, maxPixel: 1600)
                            .frame(maxWidth: .infinity)
                            .background(Color.white.opacity(0.04))
                            .onTapGesture { zoomImage = ZoomImageItem(path: path) }
                            .id(index)
                            .onAppear {
                                // 续读定位完成前不让首屏页的 onAppear 覆盖目标页。
                                if mode == 0, restoreSettled, abs(index - pageIndex) <= 1 {
                                    pageIndex = index
                                }
                            }
                    }
                }
                .padding(.top, 76).padding(.bottom, 128)
            }
            .onChange(of: jumpTarget) { target in
                guard let target else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo(target, anchor: .top)
                }
                jumpTarget = nil
            }
            .task {
                // 首帧布局完成后再定位到续读页，避免 scrollTo 落空。
                try? await Task.sleep(nanoseconds: 120_000_000)
                if mode == 0, pageIndex > 0 {
                    proxy.scrollTo(pageIndex, anchor: .top)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                restoreSettled = true
            }
        }
    }

    // MARK: 横翻

    private var horizontalReader: some View {
        TabView(selection: $pageIndex) {
            ForEach(record.pageFiles.indices, id: \.self) { index in
                ZoomableImageView(
                    path: LocalLibrary.fileURL(for: record, relative: record.pageFiles[index]).path)
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .padding(.top, 64).padding(.bottom, 128)
    }

    // MARK: v18 铬层（左下目录胶囊 / 右下齿轮胶囊，与在线漫画同风格）

    private var islands: some View {
        MediaReaderChromeV18(
            book: book, inkColor: islandInk, secondaryColor: islandSecondary,
            captionText: "\(pageIndex + 1) / \(pageCount) 页 · \(mode == 0 ? "竖滑 · 点页全屏放大" : "横翻 · 捏合缩放")",
            onDismiss: { dismiss() },
            onAvatar: { showMore = true },
            onTOC: { showPages = true },
            onGear: { showGear = true })
    }

    /// 齿轮菜单：翻页模式切换 + 页面目录 + 上/下一页（全部真功能）。
    private var gearSheet: some View {
        NavigationStack {
            List {
                Section("翻页模式") {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) { mode = 0 }
                    } label: {
                        Label("竖滑", systemImage: mode == 0 ? "checkmark" : "arrow.up.and.down")
                    }
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) { mode = 1 }
                    } label: {
                        Label("横翻", systemImage: mode == 1 ? "checkmark" : "arrow.left.and.right")
                    }
                }
                Section {
                    Button {
                        showGear = false
                        showPages = true
                    } label: { Label("页面目录", systemImage: "list.bullet") }
                    Button { goToPage(pageIndex - 1) } label: {
                        Label("上一页", systemImage: "chevron.left")
                    }
                    .disabled(pageIndex <= 0)
                    Button { goToPage(pageIndex + 1) } label: {
                        Label("下一页", systemImage: "chevron.right")
                    }
                    .disabled(pageIndex >= pageCount - 1)
                }
            }
            .navigationTitle("漫画设置")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private var pagesSheet: some View {
        ReaderTOCSheet(titles: (0..<pageCount).map { "第 \($0 + 1) 页" },
                       currentIndex: pageIndex,
                       inkColor: Color.primary, secondaryColor: Color.secondary) { i in
            showPages = false
            goToPage(i)
        }
    }

    private var moreSheet: some View {
        ReaderMoreSheet(
            book: book,
            canPrevChapter: pageIndex > 0,
            canNextChapter: pageIndex < pageCount - 1,
            onTOC: { showMore = false; showPages = true },
            onBookmarks: {}, onSettings: {}, onThemeWorkshop: {},
            onPrevChapter: { goToPage(pageIndex - 1) },
            onNextChapter: { goToPage(pageIndex + 1) },
            showsReaderActions: false,
            tocLabel: "页面目录", prevLabel: "上一页", nextLabel: "下一页")
    }

    private func goToPage(_ index: Int) {
        let target = min(max(index, 0), max(pageCount - 1, 0))
        pageIndex = target
        if mode == 0 {
            jumpTarget = target
        }
        saveProgress(force: true)
    }

    private func saveProgress(force: Bool) {
        guard pageCount > 0 else { return }
        let now = Date()
        // 滚动时页码变化频繁，节流落盘；离开页面时强制保存最终页。
        if !force, now.timeIntervalSince(lastProgressSave) < 1.0 { return }
        lastProgressSave = now
        store.recordProgress(book: book, progress: ReadingProgress(
            chapterIndex: 0,
            chapterTitle: "第 \(pageIndex + 1) 页",
            pageIndex: pageIndex,
            totalChapters: pageCount,
            lastReadAt: now))
    }
}
