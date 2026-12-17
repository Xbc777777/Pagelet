import SwiftUI

struct MineView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var themeStore = ThemePackStore.shared

    private var pack: ThemePack { themeStore.current }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("我的")
                        .font(.system(size: 26, weight: .bold, design: .serif))
                        .foregroundStyle(pack.ink)
                    GlassCard {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("本地资料").font(.headline).foregroundStyle(pack.ink)
                            Text("昵称与头像仅保存在本机；书源登录在书源管理里单独处理。")
                                .font(.subheadline).foregroundStyle(pack.secondary)
                        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    NavigationLink { SourcesView() } label: {
                        entryCard(icon: "books.vertical",
                                  title: "书源管理",
                                  subtitle: "已添加 \(store.sources.count) 个书源。导入走识别页：先检测、勾选后再添加。")
                    }.buttonStyle(.plain)
                    NavigationLink { ThemeWorkshopView() } label: {
                        entryCard(icon: "paintpalette",
                                  title: "主题工坊",
                                  subtitle: "当前：\(pack.name)。配色、纸纹、图标、圆角整套一键替换，可自制与导入导出。")
                    }.buttonStyle(.plain)
                    Text("浮页 v0.2.0 (build 2) · Swift 原生重写")
                        .font(.footnote).foregroundStyle(pack.secondary)
                    // TODO(后续阶段): 检测配置、清除本地数据细分、阅读统计
                }
                .padding(18).padding(.bottom, 110)
            }
            .background(ThemePaperBackground(pack: pack))
        }
        .preferredColorScheme(pack.isDark ? .dark : .light)
    }

    private func entryCard(icon: String, title: String, subtitle: String) -> some View {
        GlassCard {
            HStack(spacing: 12) {
                Image(systemName: pack.iconStyle.symbol(icon))
                    .font(.system(size: 20, weight: pack.iconStyle.weight))
                    .foregroundStyle(pack.accent)
                    .frame(width: 40, height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: pack.cornerRadius * 0.6, style: .continuous)
                            .fill(pack.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline).foregroundStyle(pack.ink)
                    Text(subtitle)
                        .font(.subheadline).foregroundStyle(pack.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(pack.secondary)
            }.padding(16)
        }
    }
}
