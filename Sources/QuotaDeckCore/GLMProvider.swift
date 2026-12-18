import Foundation

// MARK: - GLM / Z.ai Coding Plan

/// 查询协议与 ZCode 官方一致:
///   GET {base}/api/monitor/usage/quota/limit   Authorization: Bearer <coding-plan api key>
///   响应 data.limits: [{ type: "TIME_LIMIT" | ..., unit, number, usage, currentValue,
///                        remaining, percentage, nextResetTime, usageDetails }]
///   GET https://zcode.z.ai/api/v1/mcp/usage → { total_usage:{used,limit,remaining}, next_refresh_at }
/// 无 key 时回退:读 ~/.zcode/cli/db/db.sqlite 本地估算 5 小时窗口。
public struct GLMProvider: QuotaProvider {
    /// 该条目对应的账号(key/团队版为账号属性)
    public let account: GLMAccount
    /// 家族级设置(基址 / MCP / 本地估算上限)
    public let family: GLMConfig
    let http = SimpleHTTP()

    public var id: String { "glm:" + account.aid.uuidString }
    public var displayName: String { "GLM / Z.ai" + (account.name.isEmpty ? "" : "·" + account.name) }

    public init(account: GLMAccount, family: GLMConfig) {
        self.account = account
        self.family = family
    }

    public func isConfigured(_ cfg: AppConfig) -> Bool {
        cfg.glm.enabled && (!account.apiKey.isEmpty || family.useLocalFallback)
    }

    public func fetch(_ cfg: AppConfig) async -> ProviderStatus {
        var status = ProviderStatus(
            id: id, name: displayName,
            subtitle: account.teamContext ? "BigModel Coding Plan · 团队版" : "BigModel Coding Plan",
            state: .ok
        )
        var raws: [String] = []

        var gotRemote = false
        if !account.apiKey.isEmpty {
            do {
                let (win, level) = try await fetchQuotaLimit(&raws)
                status.windows.append(contentsOf: win)
                gotRemote = !win.isEmpty
                if let level, !level.isEmpty {
                    status.subtitle = (status.subtitle ?? "") + " · \(level)"
                }
            } catch {
                raws.append("quota/limit 失败: \(error.localizedDescription)")
            }
            if family.mcpEnabled {
                if let mcp = try? await fetchMcpUsage(&raws) {
                    status.windows.append(mcp)
                }
            }
        }

        if !gotRemote, family.useLocalFallback, let snap = ZCodeLocal.snapshot() {
            // 本地估算:5 小时窗口 + 周(7 天滚动)窗口
            let limit = max(1, family.assumed5hPromptLimit)
            let frac = max(0, 1.0 - Double(snap.promptsInWindow) / Double(limit))
            status.windows.append(QuotaWindow(
                kind: .fiveHour,
                remainingFraction: frac,
                remainingText: TimeFormat.countdown(to: snap.windowClosesAt) ?? "窗口未开启",
                resetsAt: snap.windowClosesAt,
                detail: "本地估算:窗口内 \(snap.promptsInWindow)/\(limit) prompts · 近24h \(snap.promptsIn24h)",
                source: .localEstimate
            ))
            let wLimit = max(1, family.assumedWeeklyPromptLimit)
            let wFrac = max(0, 1.0 - Double(snap.promptsIn7d) / Double(wLimit))
            status.windows.append(QuotaWindow(
                kind: .weekly,
                remainingFraction: wFrac,
                detail: "本地估算:近7天 \(snap.promptsIn7d)/\(wLimit) prompts",
                source: .localEstimate
            ))
            status.subtitle = (status.subtitle ?? "") + " · 本地估算"
            raws.append("本地数据库: \(ZCodeLocal.dbURL.path)")
            if let avail = snap.planEntryAvailable {
                raws.append("套餐缓存: \(avail ? "有可用套餐入口" : "无可用套餐入口")")
            }
        }

        status.rawResponse = raws.joined(separator: "\n\n")
        if status.windows.isEmpty {
            if !account.apiKey.isEmpty {
                status.state = .error
                status.errorMessage = "API 查询失败,且本地无用量数据(详见诊断)"
            } else {
                status.state = .notConfigured
                status.errorMessage = "未配置 API Key,仅本地估算(无 ~/.zcode 数据)"
            }
        }
        status.lastUpdated = Date()
        return status
    }

    /// quota/limit 接口 → (窗口列表, 套餐档位)
    func fetchQuotaLimit(_ raws: inout [String]) async throws -> ([QuotaWindow], String?) {
        var base = family.quotaBase
        if base.hasSuffix("/") { base.removeLast() }
        var url = base + "/api/monitor/usage/quota/limit"
        if account.teamContext { url += "?type=2" }

        let (data, resp) = try await http.get(url, headers: SimpleHTTP.bearer(account.apiKey))
        raws.append("[quota/limit] " + SimpleHTTP.diagnoseText(data, statusCode: resp.statusCode))
        guard let obj = JSON.parse(data),
              let dataObj = JSON.dict(obj)?["data"],
              let limits = JSON.array(JSON.dict(dataObj)?["limits"]), !limits.isEmpty
        else { throw HTTPError.httpStatus(resp.statusCode, "响应缺少 data.limits") }

        return (limits.map(mapLimit), JSON.string(dataObj, "level"))
    }

    /// 字段语义(2026-10-12 lite 套餐实测校准):
    ///   usage = 额度上限(credits);currentValue = 已用;remaining = 剩余;
    ///   percentage = 已用百分比(currentValue/usage 实测吻合);number = 窗口长度(5/1),不是额度;
    ///   unit:3=5h 窗,6=周窗;data.level = 套餐档位
    func mapLimit(_ limit: [String: Any]) -> QuotaWindow {
        let type = JSON.string(limit, "type") ?? ""
        let unit = JSON.double(limit, "unit")
        let cap = JSON.double(limit, "usage")
        let usedNow = JSON.double(limit, "currentValue")
        let remaining = JSON.double(limit, "remaining")
        let percentage = JSON.double(limit, "percentage")
        let reset = JSON.date(limit, "nextResetTime")

        var kind: WindowKind
        if type.uppercased().contains("TIME") || type.uppercased().contains("FIVE") || type.uppercased().contains("5H") {
            kind = .fiveHour
        } else if type.uppercased().contains("WEEK") {
            kind = .weekly
        } else if type.uppercased().contains("MCP") {
            kind = .mcp
        } else {
            kind = .other
        }
        if kind == .other, let u = unit {
            if u == 3 { kind = .fiveHour }
            else if u == 6 { kind = .weekly }
        }

        // 余量比例优先级:remaining/usage → 1 - percentage(已用) → 1 - currentValue/usage
        var frac: Double? = nil
        if let r = remaining, let c = cap, c > 0 {
            frac = min(1, max(0, r / c))
        } else if let p = percentage {
            frac = min(1, max(0, 1 - p / 100))
        } else if let u = usedNow, let c = cap, c > 0 {
            frac = min(1, max(0, 1 - u / c))
        }

        var detail: String? = nil
        if let c = cap {
            let usedValue = usedNow ?? remaining.map { max(0, c - $0) } ?? percentage.map { c * $0 / 100 }
            var text = "已用 \(usedValue.map { fmt($0) } ?? "?") / 额度 \(fmt(c)) credits"
            if let p = percentage { text += " · 已用 \(fmt(p))%" }
            detail = text
        } else if let p = percentage {
            detail = "已用 \(fmt(p))%"
        }
        return QuotaWindow(
            kind: kind,
            label: kind.defaultLabel,
            remainingFraction: frac,
            remainingText: TimeFormat.countdown(to: reset) ?? (remaining.map { "剩 \(fmt($0)) credits" }),
            resetsAt: reset,
            detail: detail,
            source: .server
        )
    }

    /// MCP 额度(zcode.z.ai,通常需 ZCode 在线凭据;失败静默)
    func fetchMcpUsage(_ raws: inout [String]) async throws -> QuotaWindow? {
        let url = "https://zcode.z.ai/api/v1/mcp/usage"
        do {
            let (data, resp) = try await http.get(url, headers: SimpleHTTP.bearer(account.apiKey))
            raws.append("[mcp/usage] " + SimpleHTTP.diagnoseText(data, statusCode: resp.statusCode))
            guard let obj = JSON.parse(data),
                  let total = JSON.dict(JSON.dict(obj)?["total_usage"]) else { return nil }
            let used = JSON.double(total, "used") ?? 0
            let limitV = JSON.double(total, "limit") ?? 0
            let remaining = JSON.double(total, "remaining")
            let frac: Double? = (limitV > 0 && remaining != nil) ? min(1, max(0, remaining! / limitV)) : nil
            return QuotaWindow(
                kind: .mcp,
                remainingFraction: frac,
                remainingText: remaining.map { "剩 \(fmt($0))" },
                resetsAt: JSON.date(obj, "next_refresh_at"),
                detail: "已用 \(fmt(used)) / 上限 \(fmt(limitV))"
            )
        } catch {
            raws.append("[mcp/usage] 失败(忽略): \(error.localizedDescription)")
            return nil
        }
    }

    func fmt(_ v: Double) -> String {
        v.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(v)) : String(format: "%.1f", v)
    }
}
