import Foundation

// MARK: - 刷新记录(统计页)

public struct ProviderRefreshOutcome: Codable, Hashable {
    public var providerId: String
    public var ok: Bool
    public var durationMs: Int
    public var error: String?
}

public struct RefreshRecord: Codable, Identifiable, Hashable {
    public var id: UUID = UUID()
    public var time: Date
    public var outcomes: [ProviderRefreshOutcome]

    public var okCount: Int { outcomes.filter(\.ok).count }
    public var failCount: Int { outcomes.count - okCount }
}

// MARK: - 状态缓存

enum StatusCache {
    static var url: URL { ConfigStore.appSupportDir.appendingPathComponent("status-cache.json") }

    static func save(_ statuses: [ProviderStatus]) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(statuses) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func load() -> [ProviderStatus]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode([ProviderStatus].self, from: data)
    }
}

// MARK: - Store

@MainActor
public final class Store: ObservableObject {
    @Published public private(set) var statuses: [ProviderStatus] = []
    @Published public private(set) var lastRefresh: Date?
    @Published public private(set) var refreshing = false
    @Published public private(set) var history: [RefreshRecord] = []
    @Published public var config: AppConfig {
        didSet { ConfigStore.save(config) }
    }

    private var providers: [QuotaProvider] = []
    private var loopTask: Task<Void, Never>?

    public init(config: AppConfig? = nil) {
        let cfg = config ?? ConfigStore.load()
        self.config = cfg
        if let cached = StatusCache.load() {
            self.statuses = cached
            self.lastRefresh = cached.compactMap(\.lastUpdated).max()
        }
        rebuildProviders()
        startAutoRefresh()
    }

    public func rebuildProviders() {
        providers = ProviderRegistry.providers(for: config)
        // 追加未启用的占位,让总览可见
        let placeholders = ProviderRegistry.placeholderStatuses(for: config)
        let activeIds = providers.map(\.id)
        // 多条目模式下占位 id(无冒号)与活动条目 id(家族:aid)不同名,家族激活后旧占位需显式清掉;
        // 开关关掉的家不再产生占位,旧占位也在此清掉——无冒号且不在「想要的占位」里的,都是过期占位。
        // 带冒号的账号卡不在此处理(查询失败时窗口可能为空,但不能误删)
        let wantedPlaceholders = Set(placeholders.map(\.id))
        statuses.removeAll { !$0.id.contains(":") && !wantedPlaceholders.contains($0.id) }
        let known = Set(statuses.map(\.id))
        let extra = placeholders.filter { !activeIds.contains($0.id) && !known.contains($0.id) }
        statuses.append(contentsOf: extra)
        sortStatusesByUserOrder()
    }

    /// 立即按用户排序重排(不等下一轮刷新);多条目 id(relay:xxx / 家族:aid)归入对应家族槽位,
    /// 同家族内按配置里的条目顺序(中转站数组 / 账号列表)
    func sortStatusesByUserOrder() {
        let order = ProviderRegistry.normalizedOrder(config.providerOrder)
        func familyRank(_ id: String) -> Int {
            let family = id.split(separator: ":", maxSplits: 1).first.map(String.init) ?? id
            return order.firstIndex(of: family) ?? order.count
        }
        // 条目的家族内次序:取自配置数组下标;家族占位(无冒号)排在家族末尾
        var entryRank: [String: Int] = [:]
        for (i, r) in config.relays.enumerated() { entryRank["relay:" + r.name] = i }
        let keyedLists = [config.minimax.accounts, config.deepseek.accounts,
                          config.kimi.accounts, config.grok.accounts, config.codex.accounts]
        for accounts in keyedLists {
            for (i, a) in accounts.enumerated() { entryRank[a.aid.uuidString] = i }
        }
        for (i, a) in config.glm.accounts.enumerated() { entryRank[a.aid.uuidString] = i }
        func subRank(_ id: String) -> Int {
            guard id.contains(":") else { return Int.max }
            let tail = String(id.split(separator: ":", maxSplits: 1)[1])
            return entryRank[tail] ?? Int.max
        }
        statuses.sort {
            let f0 = familyRank($0.id), f1 = familyRank($1.id)
            if f0 != f1 { return f0 < f1 }
            let s0 = subRank($0.id), s1 = subRank($1.id)
            if s0 != s1 { return s0 < s1 }
            return $0.name < $1.name
        }
    }

    /// 启动定时刷新循环
    public func startAutoRefresh() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = max(15, self.config.refreshIntervalSec)
                await self.refreshAll()
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            }
        }
    }

    public func stopAutoRefresh() {
        loopTask?.cancel()
        loopTask = nil
    }

    /// 并发刷新全部 Provider
    public func refreshAll() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }

        // 同步一次最新配置里的 provider 集合
        providers = ProviderRegistry.providers(for: config)
        let list = providers
        let cfg = config
        guard !list.isEmpty else {
            statuses = ProviderRegistry.placeholderStatuses(for: config)
            return
        }

        let started = Date()
        let results = await withTaskGroup(of: (QuotaProvider, ProviderStatus, Int).self) { group in
            for p in list {
                group.addTask {
                    let t0 = DispatchTime.now()
                    var status = await p.fetch(cfg)
                    let ms = Int((DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000)
                    status.state = (status.state == .ok && status.errorMessage == nil) ? .ok : status.state
                    return (p, status, ms)
                }
            }
            var collected: [(QuotaProvider, ProviderStatus, Int)] = []
            for await r in group { collected.append(r) }
            return collected
        }

        var record = RefreshRecord(time: started, outcomes: [])
        for (p, status, ms) in results {
            let ok = status.state == .ok
            record.outcomes.append(ProviderRefreshOutcome(
                providerId: p.id, ok: ok, durationMs: ms,
                error: ok ? nil : (status.errorMessage ?? "未知错误")
            ))
        }
        // 输出顺序 = provider 列表顺序(即用户排序)
        var merged: [ProviderStatus] = []
        let byId = Dictionary(results.map { ($0.1.id, $0.1) }, uniquingKeysWith: { first, _ in first })
        merged = list.compactMap { byId[$0.id] }
        // 保留当前配置下应该存在的占位卡(开关开着但没加账号的家);
        // 多条目(中转站/账号,id 含 ":")只由 list 提供,停用/移除即不残留;
        // 开关关掉的家不产生占位,旧占位也不保留
        let wantedPlaceholders = Set(ProviderRegistry.placeholderStatuses(for: config).map(\.id))
        merged.append(contentsOf: statuses.filter {
            !$0.id.contains(":") && wantedPlaceholders.contains($0.id) && $0.windows.isEmpty
        })
        statuses = merged
        lastRefresh = started
        history.append(record)
        if history.count > 50 { history.removeFirst(history.count - 50) }
        StatusCache.save(statuses)
    }

    /// 菜单栏摘要:最紧张的一个窗口
    public var menuTitle: String {
        let candidates = statuses.flatMap { s -> [(String, String, QuotaWindow)] in
            s.windows.map { (s.id, s.name, $0) }
        }
        .filter { $0.2.remainingFraction != nil }
        guard let worst = candidates.min(by: {
            ($0.2.remainingFraction ?? 1) < ($1.2.remainingFraction ?? 1)
        }) else {
            return "QuotaDeck"
        }
        let pct = Int(((worst.2.remainingFraction ?? 1) * 100).rounded())
        let short = worst.2.kind == .weekly ? "周" : (worst.2.kind == .fiveHour ? "5h" : "")
        let name = menuShortName(id: worst.0, name: worst.1)
        return short.isEmpty ? "\(name) \(pct)%" : "\(name) \(short) \(pct)%"
    }

    /// 菜单栏缩略名:账号条目(id 含 ":" 且非中转站)取「家族短名·账号名」(如 GLM·主号),
    /// 其余维持 prefix(6)
    private func menuShortName(id: String, name: String) -> String {
        guard id.contains(":"), !id.hasPrefix("relay:") else { return String(name.prefix(6)) }
        let parts = name.split(separator: "·", maxSplits: 1)
        guard parts.count == 2 else { return String(name.prefix(6)) }
        let family = parts[0].split(separator: "/").first.map {
            $0.trimmingCharacters(in: .whitespaces)
        } ?? String(parts[0])
        return family + "·" + String(parts[1])
    }

    // MARK: - 菜单栏双色图标信号

    /// 一个 Coding Plan 账号的最紧张余量(5 小时窗与周窗取较低者);nil = 该账号无有效数据
    public struct AccountSignal: Identifiable {
        public var id: String
        public var name: String
        public var fraction: Double?
        public var detail: String
    }

    /// 菜单栏图标信号:只看 Coding Plan 账号(充值余额类如 DeepSeek 不参与),排除中转站。
    /// low / high 为各账号最紧张余量的最小 / 最大值;无任何有效数据时均为 nil
    public struct AccountSignalTuple {
        public var accounts: [AccountSignal]
        public var low: Double?
        public var high: Double?
    }

    public var menuBarSignal: AccountSignalTuple {
        let accounts = statuses.compactMap { s -> AccountSignal? in
            // 占位(无冒号 id)、中转站、充值余额类不参与配色
            guard s.id.contains(":"), !s.id.hasPrefix("relay:") else { return nil }
            let planWindows = s.windows.filter { $0.kind == .fiveHour || $0.kind == .weekly }
            guard !planWindows.isEmpty else { return nil }
            let worst = planWindows.compactMap(\.remainingFraction).min()
            let detail = planWindows.map { w -> String in
                let pct = w.remainingFraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "-"
                let kind = w.kind == .weekly ? "周" : "5h"
                return "\(kind) \(pct)"
            }.joined(separator: " · ")
            return AccountSignal(id: s.id, name: menuShortName(id: s.id, name: s.name), fraction: worst, detail: detail)
        }
        let fractions = accounts.compactMap(\.fraction)
        return AccountSignalTuple(accounts: accounts, low: fractions.min(), high: fractions.max())
    }

    /// 手动编辑配置后调用
    public func applyConfigChange() {
        rebuildProviders()
    }
}
