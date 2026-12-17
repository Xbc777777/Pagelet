import SwiftUI

/// 发现页：页眉（选源 + 版式切换）+ 六版式分发（素页默认 / 一屏一书 / 混排流 /
/// 源流 / 源墙 / 源塔罗，见 DiscoverLayouts.swift）。
/// 切换版式只换版式，当前书源与分类不变并记住选择；换源整套分类书单跟着换。
struct DiscoverView: View {
    @EnvironmentObject var store: AppStore
    @State private var showSourceDrawer = false
    @State private var showLayoutPicker = false

    private var layout: DiscoverLayout { store.discoverLayout }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                Group {
                    switch layout {
                    case .plain: PlainLayout()
                    case .oneBook: OneBookLayout()
                    case .mosaic: MosaicLayout()
                    case .stream: StreamLayout()
                    case .wall: PosterWallLayout()
                    case .tarot: TarotLayout()
                    }
                }
                // 页眉下渐隐，避免滚动内容与标题硬撞（不挡触摸）。
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [(layout.isDark
                                  ? Color(red: 0.13, green: 0.08, blue: 0.26)
                                  : Yueli.background).opacity(0.94),
                                 Color.clear],
                        startPoint: .top, endPoint: .bottom)
                        .frame(height: 112)
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)
                VStack(spacing: 10) {
                    header
                    if let error = store.lastError {
                        errorBanner(error)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
            }
            .sheet(isPresented: $showSourceDrawer) { SourceDrawerView() }
            .sheet(isPresented: $showLayoutPicker) { LayoutPickerView() }
            .task {
                // 首次进入才拉；从详情返回不刷新、不跳顶。
                if store.categories.isEmpty {
                    await store.loadDiscover()
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("发现")
                .font(.system(size: 26, weight: .bold, design: .serif))
                .foregroundStyle(layout.isDark ? .white : Yueli.ink)
            Spacer()
            // 选源胶囊：当前源名只在页眉出现一次，书单里不逐本重复。
            Button {
                showSourceDrawer = true
            } label: {
                HStack(spacing: 6) {
                    Text("书源").foregroundStyle(Yueli.secondary)
                    Text(store.currentSource?.bookSourceName ?? "未选择")
                        .foregroundStyle(Yueli.ink)
                        .lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption)
                        .foregroundStyle(Yueli.secondary)
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .yueliGlass(.capsule, interactive: true)
            }
            .buttonStyle(.plain)
            // 版式切换入口。
            Button {
                showLayoutPicker = true
            } label: {
                Image(systemName: layout.icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Yueli.ink)
                    .frame(width: 40, height: 40)
                    .yueliGlass(.circle, interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切换版式，当前\(layout.label)")
        }
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color(red: 0.78, green: 0.42, blue: 0.31))
            Text(error)
                .font(.system(size: 13))
                .foregroundStyle(Yueli.ink)
                .lineLimit(3)
            Spacer(minLength: 0)
            Button {
                store.lastError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Yueli.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .yueliGlass(.rounded(16))
    }
}

/// 选源底部抽屉：胶囊云，当前源绿色高亮。换源整套分类书单跟着换。
struct SourceDrawerView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("切换书源").font(.headline)
            if store.sources.filter(\.enabled).isEmpty {
                Text("还没有启用的书源，先到「我的」添加书源。")
                    .font(.subheadline)
                    .foregroundStyle(Yueli.secondary)
            } else {
                ScrollView {
                    FlowLayout(spacing: 8) {
                        ForEach(store.sources.filter(\.enabled)) { source in
                            Button {
                                dismiss()
                                Task { await store.switchSource(source) }
                            } label: {
                                Text("\(source.bookSourceName) · \(source.mediaType.label)")
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 14).padding(.vertical, 9)
                                    .background(store.currentSource?.id == source.id
                                                ? Yueli.accent
                                                : Color(red: 0.93, green: 0.95, blue: 0.94),
                                                in: Capsule())
                                    .foregroundStyle(store.currentSource?.id == source.id
                                                     ? .white : Yueli.ink)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            Text("管理全部书源 ›").font(.subheadline.weight(.semibold)).foregroundStyle(Yueli.accent)
        }
        .padding(20)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// 简易流式布局（胶囊云换行）。
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
