import SwiftUI
import QuotaDeckCore

@main
struct QuotaDeckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = Store()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanel(store: store)
        } label: {
            // 菜单栏标签常驻(面板没打开时也存在),URL 处理挂在这里才收得到
            MenuBarIcon(signal: store.menuBarSignal)
                .onOpenURL { url in
                    guard url.scheme == "quotadeck", url.host == "open" else { return }
                    openMainWindow()
                }
        }
        .menuBarExtraStyle(.window)

        Window("QuotaDeck", id: "main") {
            MainSplitView(store: store)
                .frame(minWidth: 880, minHeight: 600)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button("立即刷新") { Task { await store.refreshAll() } }
                    .keyboardShortcut("r")
            }
        }
    }

    /// 唤出管理窗口。纯菜单栏应用(LSUIElement)下,点启动台图标只会把 URL 交给
    /// 已在跑的进程,系统不会自动开窗,必须显式打开。
    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {}
    func applicationSupportsSecureRestorableState(_ application: NSApplication) -> Bool { true }
}

// MARK: - 菜单栏双色图标

/// 菜单栏标签:左右对半两色,左 = Coding Plan 账号里最低的余量,右 = 最高的余量。
/// 每个账号取自己 5 小时窗与周窗里较低的那个;充值余额类(DeepSeek)不参与。
/// 悬停显示各账号明细(最紧张的排最前)。无任何有效数据时整块灰色。
struct MenuBarIcon: View {
    let signal: Store.AccountSignalTuple

    var body: some View {
        HStack(spacing: 1) {
            half(MenuBarIcon.color(signal.low))
            half(MenuBarIcon.color(signal.high))
        }
        .frame(width: 18, height: 13)
        .help(hoverText)
    }

    private func half(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(color)
            .frame(width: 8.5, height: 13)
    }

    /// 悬停明细:每账号一行,最紧张(最低)的排最前
    private var hoverText: String {
        guard !signal.accounts.isEmpty else { return "QuotaDeck · 暂无 Coding Plan 数据" }
        let lines = signal.accounts
            .sorted { ($0.fraction ?? 2) < ($1.fraction ?? 2) }
            .map { "\($0.name)  \($0.detail)" }
        return (["QuotaDeck · 左 = 最低,右 = 最高"] + lines).joined(separator: "\n")
    }

    /// 与面板进度条同一套阈值:≥50% 绿 / 20~50% 橙 / <20% 红 / 无数据 灰
    static func color(_ f: Double?) -> Color {
        guard let f else { return .gray }
        if f < 0.2 { return .red }
        if f < 0.5 { return .orange }
        return .green
    }
}

// MARK: - 菜单栏下拉面板

struct MenuBarPanel: View {
    @ObservedObject var store: Store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Coding Plan 余量")
                    .font(.headline)
                Spacer()
                if store.refreshing { ProgressView().controlSize(.small) }
                Text(store.lastRefresh.map { "更新于 \(TimeZone.current.abbreviation() != nil ? "" : "")\($0.formatted(date: .omitted, time: .shortened))" } ?? "未刷新")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(store.statuses) { status in
                MenuBarRow(status: status)
            }

            Divider()
            HStack(spacing: 14) {
                Button {
                    Task { await store.refreshAll() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                Button {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Label("管理窗口", systemImage: "macwindow")
                }
                Spacer()
                Button {
                    NSApp.terminate(nil)
                } label: {
                    Label("退出", systemImage: "power")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .labelStyle(.titleAndIcon)
            .font(.callout)
        }
        .padding(12)
        .frame(width: 340)
        .onAppear {
            store.startAutoRefresh()
        }
    }
}

struct MenuBarRow: View {
    let status: ProviderStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(status.name).font(.callout.weight(.medium))
                stateBadge
                Spacer()
                if status.windows.isEmpty {
                    Text(status.state.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(status.windows) { w in
                HStack(spacing: 6) {
                    Text(w.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 62, alignment: .leading)
                    BarShape(fraction: w.remainingFraction)
                    if let t = w.remainingText ?? TimeFormat.countdown(to: w.resetsAt) {
                        Text(t).font(.caption.monospacedDigit())
                            .frame(width: 62, alignment: .trailing)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .opacity(status.state == .disabled || status.state == .notConfigured ? 0.55 : 1)
    }

    @ViewBuilder
    private var stateBadge: some View {
        switch status.state {
        case .ok:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2).foregroundStyle(.green)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2).foregroundStyle(.orange)
        default:
            EmptyView()
        }
    }
}

// MARK: - 进度条

struct BarShape: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                if let f = fraction {
                    Capsule().fill(Self.color(f))
                        .frame(width: max(6, f * geo.size.width))
                } else {
                    Capsule().fill(Color.primary.opacity(0.18))
                        .frame(width: geo.size.width * 0.35)
                }
            }
        }
        .frame(height: 7)
        .animation(.easeInOut(duration: 0.3), value: fraction)
    }

    static func color(_ f: Double) -> Color {
        if f < 0.2 { return .red }
        if f < 0.5 { return .orange }
        return .green
    }
}
