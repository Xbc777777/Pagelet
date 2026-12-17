import SwiftUI
import UniformTypeIdentifiers

// MARK: - 首页（可编辑小组件墙）
//
// 编辑模式：增删组件、长按拖动排序（另有上移/下移按钮兜底）、大/小尺寸切换；
// 布局与每日目标用 Persistence 自己的键持久化。接着读不在首页，在藏书页。

struct HomeView: View {
    @EnvironmentObject var store: AppStore
    @State private var layout = HomeLayoutStore.load()
    @State private var editing = false
    @State private var draggingKind: HomeWidgetKind?

    private let columns = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    if layout.items.isEmpty {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("首页还没有小组件").font(.headline).foregroundStyle(Yueli.ink)
                                Text("点右上角「编辑」，把推荐、追更、今日一句等组件加回来。")
                                    .font(.subheadline).foregroundStyle(Yueli.secondary)
                            }
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(layout.items) { item in
                                widgetCell(item)
                                    .gridCellColumns(item.size == .large ? 2 : 1)
                            }
                        }
                    }
                    if editing {
                        addSection
                        Text("长按组件可拖动排序；点组件下方按钮可切换大小或上下移动。布局会自动保存。")
                            .font(.caption).foregroundStyle(Yueli.secondary)
                    }
                }
                .padding(18).padding(.bottom, 110)
            }
        }
        .onChange(of: layout) { newLayout in
            HomeLayoutStore.save(newLayout)
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text("首页").font(.system(size: 26, weight: .bold, design: .serif))
                    .foregroundStyle(Yueli.ink)
                Text(todayText).font(.subheadline).foregroundStyle(Yueli.secondary)
            }
            Spacer()
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    editing.toggle()
                    draggingKind = nil
                }
            } label: {
                Label(editing ? "完成" : "编辑",
                      systemImage: editing ? "checkmark" : "slider.horizontal.3")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(editing ? .white : Yueli.ink)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(editing ? Yueli.accent : Color.white.opacity(0.75),
                                in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var todayText: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 EEEE"
        return formatter.string(from: Date())
    }

    // MARK: 单个组件（含编辑态控件）

    private func widgetCell(_ item: HomeWidgetItem) -> some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 8) {
                HomeWidgetCard(layout: $layout, item: item, editing: editing)
                    .overlay {
                        if editing {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(Yueli.accent.opacity(0.55),
                                        style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                        }
                    }
                if editing {
                    editBar(item)
                }
            }
            if editing {
                Button {
                    remove(item)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.white, Color.red.opacity(0.9))
                        .background(Circle().fill(Color.white))
                }
                .buttonStyle(.plain)
                .offset(x: -7, y: -7)
                .accessibilityLabel("删除\(item.kind.title)")
            }
        }
        .opacity(draggingKind == item.kind ? 0.55 : 1)
        .homeWidgetDragDrop(
            enabled: editing, kind: item.kind,
            items: $layout.items, dragging: $draggingKind)
    }

    private func editBar(_ item: HomeWidgetItem) -> some View {
        HStack(spacing: 8) {
            Button {
                toggleSize(item)
            } label: {
                Label(item.size == .large ? "变小" : "变大",
                      systemImage: item.size == .large
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.bold))
            }
            Spacer()
            Button {
                move(item, by: -1)
            } label: {
                Image(systemName: "chevron.up").font(.caption.weight(.bold))
            }
            .disabled(isFirst(item))
            Button {
                move(item, by: 1)
            } label: {
                Image(systemName: "chevron.down").font(.caption.weight(.bold))
            }
            .disabled(isLast(item))
        }
        .foregroundStyle(Yueli.accent)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Yueli.border, lineWidth: 0.8))
    }

    // MARK: 添加组件

    private var addSection: some View {
        let missing = HomeWidgetKind.allCases.filter { kind in
            !layout.items.contains { $0.kind == kind }
        }
        return GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("添加小组件").font(.headline).foregroundStyle(Yueli.ink)
                if missing.isEmpty {
                    Text("八种组件已全部在首页。")
                        .font(.subheadline).foregroundStyle(Yueli.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10)],
                              spacing: 10) {
                        ForEach(missing, id: \.self) { kind in
                            Button {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                    layout.items.append(HomeWidgetItem(
                                        kind: kind, size: kind.defaultSize))
                                }
                            } label: {
                                Label(kind.title, systemImage: kind.icon)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Yueli.ink)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(Yueli.accent.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: 14,
                                                                     style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 布局操作

    private func remove(_ item: HomeWidgetItem) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            layout.items.removeAll { $0.kind == item.kind }
        }
    }

    private func toggleSize(_ item: HomeWidgetItem) {
        guard let index = layout.items.firstIndex(where: { $0.kind == item.kind }) else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            layout.items[index].size = item.size == .large ? .small : .large
        }
    }

    private func move(_ item: HomeWidgetItem, by offset: Int) {
        guard let index = layout.items.firstIndex(where: { $0.kind == item.kind }) else { return }
        let target = index + offset
        guard layout.items.indices.contains(target) else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            layout.items.swapAt(index, target)
        }
    }

    private func isFirst(_ item: HomeWidgetItem) -> Bool {
        layout.items.first?.kind == item.kind
    }

    private func isLast(_ item: HomeWidgetItem) -> Bool {
        layout.items.last?.kind == item.kind
    }
}

// MARK: - 长按拖动排序

struct HomeWidgetDropDelegate: DropDelegate {
    var targetKind: HomeWidgetKind
    @Binding var items: [HomeWidgetItem]
    @Binding var dragging: HomeWidgetKind?

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != targetKind,
              let fromIndex = items.firstIndex(where: { $0.kind == dragging }),
              let toIndex = items.firstIndex(where: { $0.kind == targetKind }) else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            let moved = items.remove(at: fromIndex)
            items.insert(moved, at: toIndex)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

extension View {
    @ViewBuilder
    func homeWidgetDragDrop(
        enabled: Bool,
        kind: HomeWidgetKind,
        items: Binding<[HomeWidgetItem]>,
        dragging: Binding<HomeWidgetKind?>
    ) -> some View {
        if enabled {
            self
                .onDrag {
                    dragging.wrappedValue = kind
                    return NSItemProvider(object: kind.rawValue as NSString)
                }
                .onDrop(
                    of: [UTType.text],
                    delegate: HomeWidgetDropDelegate(
                        targetKind: kind, items: items, dragging: dragging))
        } else {
            self
        }
    }
}
