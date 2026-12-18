import Foundation

// MARK: - Provider 协议与注册表

public protocol QuotaProvider {
    var id: String { get }
    var displayName: String { get }
    /// 是否已配置(决定显示"未配置"还是发起请求)
    func isConfigured(_ cfg: AppConfig) -> Bool
    func fetch(_ cfg: AppConfig) async -> ProviderStatus
}

extension QuotaProvider {
    public func fetch(_ cfg: AppConfig) async -> ProviderStatus {
        ProviderStatus(id: id, name: displayName, state: .error, errorMessage: "该接入未实现")
    }
}

public enum ProviderRegistry {
    static let knownFamilies = ["glm", "minimax", "deepseek", "relays", "kimi", "grok", "codex"]

    /// 归一化用户排序:剔除未知项,缺失的家族按默认顺序补到末尾
    public static func normalizedOrder(_ order: [String]) -> [String] {
        var seen = Set<String>()
        var out = order.filter { knownFamilies.contains($0) && seen.insert($0).inserted }
        for f in knownFamilies where !seen.contains(f) {
            out.append(f)
            seen.insert(f)
        }
        return out
    }

    /// 按配置装配全部 Provider(顺序 = 用户排序;Key 类厂商每账号一个实例)
    public static func providers(for cfg: AppConfig) -> [QuotaProvider] {
        var groups: [String: [QuotaProvider]] = [:]
        if cfg.glm.enabled {
            let accounts = cfg.glm.accounts.filter(\.enabled)
            if !accounts.isEmpty {
                groups["glm"] = accounts.map { GLMProvider(account: $0, family: cfg.glm) }
            } else if cfg.glm.useLocalFallback {
                // 无账号时保留纯本地估算入口(读 ~/.zcode,旧行为);静态账号保证进程内 id 稳定
                groups["glm"] = [GLMProvider(account: implicitGLMLocal, family: cfg.glm)]
            }
        }
        if cfg.minimax.enabled {
            groups["minimax"] = cfg.minimax.accounts.filter(\.enabled).map { MiniMaxProvider(account: $0) }
        }
        if cfg.deepseek.enabled {
            groups["deepseek"] = cfg.deepseek.accounts.filter(\.enabled).map { DeepSeekProvider(account: $0) }
        }
        let activeRelays = cfg.relays.filter(\.enabled).map { RelayProvider(relay: $0) }
        if !activeRelays.isEmpty { groups["relays"] = activeRelays }
        if cfg.kimi.enabled {
            groups["kimi"] = cfg.kimi.accounts.filter(\.enabled).map { KimiProvider(account: $0) }
        }
        if cfg.grok.enabled {
            groups["grok"] = cfg.grok.accounts.filter(\.enabled).map { GrokProvider(account: $0) }
        }
        if cfg.codex.enabled {
            let accounts = cfg.codex.accounts.filter(\.enabled)
            // 无启用账号时回退本机 ~/.codex 订阅(单条目,旧行为)
            groups["codex"] = accounts.isEmpty
                ? [CodexProvider(account: nil)]
                : accounts.map { CodexProvider(account: $0) }
        }
        return normalizedOrder(cfg.providerOrder).flatMap { groups[$0] ?? [] }
    }

    /// 纯本地估算的隐式 GLM 账号(无 key 时兜底)
    static let implicitGLMLocal = GLMAccount(name: "本地估算")

    /// 未配置/停用的家也展示出来(置灰),让用户知道可以开;顺序同用户排序
    public static func placeholderStatuses(for cfg: AppConfig) -> [ProviderStatus] {
        var byFamily: [String: [ProviderStatus]] = [:]

        // GLM:停用 → 已停用;启用但无启用账号且未开本地估算 → 未添加账号
        // (开了本地估算时无账号也有实际条目,不放占位)
        if !cfg.glm.enabled {
            byFamily["glm"] = [ProviderStatus(id: "glm", name: "GLM / Z.ai", state: .disabled)]
        } else if cfg.glm.accounts.filter(\.enabled).isEmpty, !cfg.glm.useLocalFallback {
            byFamily["glm"] = [ProviderStatus(id: "glm", name: "GLM / Z.ai", subtitle: "未添加账号", state: .notConfigured)]
        }

        // Key 类厂商:停用 → 未配置;启用但无启用账号 → 未添加账号
        func keyedPlaceholder(_ fid: String, _ name: String, _ subtitle: String, _ fam: KeyedProviderConfig) {
            if !fam.enabled {
                byFamily[fid] = [ProviderStatus(id: fid, name: name, subtitle: subtitle, state: .notConfigured)]
            } else if fam.accounts.filter(\.enabled).isEmpty {
                byFamily[fid] = [ProviderStatus(id: fid, name: name, subtitle: subtitle + " · 未添加账号", state: .notConfigured)]
            }
        }
        keyedPlaceholder("minimax", "MiniMax", "Token Plan · 直连", cfg.minimax)
        keyedPlaceholder("deepseek", "DeepSeek", "开放平台余额", cfg.deepseek)
        keyedPlaceholder("kimi", "Kimi", "Coding Plan", cfg.kimi)
        keyedPlaceholder("grok", "Grok", "xAI", cfg.grok)
        // Codex:启用且无账号时回退本机 ~/.codex(有实际条目),仅停用时放占位
        if !cfg.codex.enabled {
            byFamily["codex"] = [ProviderStatus(id: "codex", name: "Codex", subtitle: "ChatGPT 订阅", state: .notConfigured)]
        }
        return normalizedOrder(cfg.providerOrder).flatMap { byFamily[$0] ?? [] }
    }
}
