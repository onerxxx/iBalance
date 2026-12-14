// WorkBuddy.swift — CodeBuddy 积分 + 多号签到 + token 自动刷新
import AppKit
import Foundation

enum WorkBuddyService {

    // MARK: 当前登录账号（auth 文件）

    /// 5.13 起客户端的**权威**登录态：`~/.workbuddy/auth/workbuddy-desktop.info`（整份字段 `$wbEncrypted`）。
    /// 旧的共享路径（`CodeBuddyExtension/Data/Public/auth`）只剩兼容镜像的身份。
    /// ⚠️ 2026-12-14 实测：往旧路径写新账号后重启，客户端 observation.json 的 userId 仍是旧账号
    /// ⇒ **旧的切号写点已失效**，必须写这里（cockpit `resolve_auth_file` 同规则：
    /// 本地配置目录 `~/.workbuddy/auth` 有文件就用它，没有才退回共享 legacy 路径）。
    private static let canonicalAuthPath = NSHomeDirectory() + "/.workbuddy/auth/workbuddy-desktop.info"
    private static let legacyAuthPath = NSHomeDirectory() + "/Library/Application Support/CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info"

    /// 读写的权威路径（写 = 切号目标；读 = 当前账号判定）
    static var authPath: String {
        FileManager.default.fileExists(atPath: canonicalAuthPath) ? canonicalAuthPath : legacyAuthPath
    }

    /// 兼容镜像（CLI / 扩展 / 旧版客户端仍读它）：仅在它已存在时跟着写一份**明文**
    private static var mirrorAuthPath: String? {
        authPath == canonicalAuthPath && FileManager.default.fileExists(atPath: legacyAuthPath)
            ? legacyAuthPath : nil
    }

    /// 内存缓存：mtime 变化才重新读文件并解析，避免 syncPanel 频繁触发时的重复 IO 与 JSON 解析。
    private static var cachedAuth: (token: String, domain: String, uid: String, nickname: String, refreshToken: String, expiresAt: TimeInterval)?
    private static var cachedAuthMtime: Date?
    /// 缓存对应的文件路径（路径解析结果会随 5.13 迁移变化，路径变了缓存必须作废）
    private static var cachedAuthPath: String?
    private static var cachedAuthFetchedAt: Date = .distantPast
    private static let authCacheLock = NSLock()

    /// 读取 WorkBuddy Desktop 当前登录账号（路径见 `authPath`，优先 5.13 的新位置）。
    /// 该文件在账号切换或 token 刷新时由桌面端自动更新。
    /// 凭据字段可能是明文，也可能是 `$wbEncrypted` 密文包裹（2026-09-22 起桌面端为密文），
    /// 后者由 WBAtRestCrypto 用 native 静态钥解开（详见 WBAtRestCrypto.swift）。
    /// 返回的 refreshToken/expiresAt 用于把主账号持久化到 config（多号场景）。
    /// mtime 变化才重新解析；mtime 未变化但距上次读取 > 30s 也会重读（兜底，防止 mtime 精度丢失）。
    static func authInfo() -> (token: String, domain: String, uid: String, nickname: String, refreshToken: String, expiresAt: TimeInterval)? {
        authCacheLock.lock()
        defer { authCacheLock.unlock() }

        let path = authPath
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            cachedAuth = nil
            cachedAuthMtime = nil
            cachedAuthPath = nil
            cachedAuthFetchedAt = .distantPast
            return nil
        }
        let attrs = try? fm.attributesOfItem(atPath: path)
        let mtime = (attrs?[.modificationDate] as? Date) ?? .distantPast
        let now = Date()
        // mtime 未变且距上次读取 < 30s → 直接用缓存
        if let cached = cachedAuth,
           cachedAuthMtime == mtime,
           cachedAuthPath == path,
           now.timeIntervalSince(cachedAuthFetchedAt) < 30 {
            return cached
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let file = try? JSONDecoder().decode(AuthFile.self, from: data),
              let token = file.auth?.accessToken?.resolved(), !token.isEmpty,
              let domain = file.auth?.domain, !domain.isEmpty,
              let uid = file.account?.uid, !uid.isEmpty else {
            cachedAuth = nil
            cachedAuthMtime = mtime
            cachedAuthPath = path
            cachedAuthFetchedAt = now
            return nil
        }
        let nickname = file.account?.nickname?.resolved() ?? uid
        let refreshToken = file.auth?.refreshToken?.resolved() ?? ""
        // auth 文件 expiresAt 单位为毫秒，转成秒级绝对时间戳
        var expiresAt: TimeInterval = 0
        if let ms = file.auth?.expiresAt, ms > 0 {
            expiresAt = TimeInterval(ms) / 1000.0
        } else if let expIn = file.auth?.expiresIn, expIn > 0 {
            expiresAt = now.timeIntervalSince1970 + TimeInterval(expIn)
        }
        let result = (token, domain, uid, nickname, refreshToken, expiresAt)
        cachedAuth = result
        cachedAuthMtime = mtime
        cachedAuthPath = path
        cachedAuthFetchedAt = now
        return result
    }

    private struct AuthFile: Decodable {
        struct Auth: Decodable {
            // 2026-09-22 起桌面端把凭据字段写成 `{"$wbEncrypted":1,"envelope":…}` 密文包裹，
            // 故这里用 WBEncryptedField（明文/密文通吃），取值一律走 .resolved()
            let accessToken: WBEncryptedField?
            let domain: String?
            let refreshToken: WBEncryptedField?
            let expiresAt: Int64?      // 毫秒
            let expiresIn: Int64?      // 秒（fallback）
        }
        struct Account: Decodable {
            let uid: String?
            let nickname: WBEncryptedField?
        }
        let auth: Auth?
        let account: Account?
    }

    // MARK: 账号切换（写 auth 文件 + 重启 WorkBuddy Desktop）

    private static let wbBundleId = "com.tencent.workbuddy.mac"

    /// 供其他模块（归属守护 / 退出监听）用的 bundle id
    static var bundleIdentifier: String { wbBundleId }

    /// 切号进行中：归属守护等后台维护任务必须让路（切号自己会搬归属）
    private(set) static var isSwitching = false

    /// 切号代次：`scheduleAuthAudit` 的 +6s 复核只在「期间没再切过号」时有效。
    /// 否则 A→B 连切时，A 的审计会看到 auth 已是 B 而把文件改回 A，反而弄坏后一次切号。
    private static var switchGeneration = 0
    private static func nextSwitchGeneration() -> Int {
        authCacheLock.lock()
        defer { authCacheLock.unlock() }
        switchGeneration &+= 1
        return switchGeneration
    }
    private static func currentSwitchGeneration() -> Int {
        authCacheLock.lock()
        defer { authCacheLock.unlock() }
        return switchGeneration
    }

    /// 等 WorkBuddy 彻底退干净：主进程与**同可执行文件的 Electron 子进程**都必须为 0。
    /// 子进程（agent / CLI sidecar / prewarm 守护）会继续写 workbuddy.db、退出时还可能回写
    /// 登录态；主进程退完它还在，搬会话必被并发写打断（表现为「切了号，对话没搬」）。
    private static func waitUntilQuiet(_ timeout: TimeInterval) -> Bool {
        let execPath = ProcessUtil.appExecutablePath(bundleId: wbBundleId)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if ProcessUtil.mainPids(bundleId: wbBundleId).isEmpty {
                let children = execPath.map { ProcessUtil.allElectronPids(executablePath: $0) } ?? []
                if children.isEmpty { return true }
            }
            Thread.sleep(forTimeInterval: 0.12)
        }
        return false
    }

    /// 切号全流程：确认旧实例退干净 → 写 auth（保留既有顶层字段）→ 搬会话/记忆 → 重启 → 后台复核。
    /// 每一步没做成都**如实返回**，不再静默继续（历史表现：「切号成功、弹窗说搬了 0 条、对话没同步」）。
    static func switchAccount(_ account: WBAccount) -> AccountSwitchOutcome {
        let t0 = Date()
        Logger.log(.switchAccount, "[iBalance] switchAccount start: uid=\(account.uid) nickname=\(account.nickname)")
        isSwitching = true
        defer { isSwitching = false }
        let generation = nextSwitchGeneration()

        // 0. 凭据有效性前置校验：过期 token 写进 auth 会让客户端 `confirmed_expiry` → 直接登出
        //    （14:01 那次 logout-origin.json 的 reason=session_expired 就是它）。
        //    续期由 switchWbAccount 在调用前完成，这里只兜底拦截。
        let exp = effectiveExpiry(account)
        let now = Date().timeIntervalSince1970
        if exp > 0, exp - now < 30 {
            let detail = "账号「\(account.nickname)」的登录凭据已过期（\(exp < now ? "已于" : "将在") \(Int(abs(exp - now))) 秒内失效），写入后客户端会直接登出。请先续期或重新导入该账号"
            Logger.log(.switchAccount, "[iBalance] abort switch: token expired, exp=\(Int(exp)) now=\(Int(now))")
            return .failed(detail)
        }

        // 1. 先补一次探测：刚被 open 拉起、还没注册进 NSRunningApplication 的实例会判成「没在跑」，
        //    直接跳过 kill（日志里 `no WorkBuddy pids found, skipping kill`）→ 300ms 后再确认。
        let wasRunning = !ProcessUtil.mainPids(bundleId: wbBundleId).isEmpty
        if !wasRunning {
            Thread.sleep(forTimeInterval: 0.3)
        }
        ProcessUtil.killMainProcesses(bundleId: wbBundleId, label: "WorkBuddy")

        // 2. 退出校验：主进程 + 同可执行文件的子进程都清零才写 auth、搬库。
        //    旧实例稍后会把内存里的旧登录态回写，并且仍按旧 uid 过滤会话
        //    → 正是「切了号对话却没了」的那条路径。
        //    子进程赖着不退时按 relaunch 同口径主动清一次（SIGTERM → SIGKILL），
        //    避免因为一个 prewarm 守护而永远放弃切号。
        if !waitUntilQuiet(1.5), let execPath = ProcessUtil.appExecutablePath(bundleId: wbBundleId) {
            _ = ProcessUtil.cleanupRemainingElectronProcesses(executablePath: execPath, label: "WorkBuddy")
        }
        guard waitUntilQuiet(1.5) else {
            let alive = ProcessUtil.mainPids(bundleId: wbBundleId)
            let execPath = ProcessUtil.appExecutablePath(bundleId: wbBundleId)
            let orphans = execPath.map { ProcessUtil.allElectronPids(executablePath: $0) } ?? []
            let detail = "WorkBuddy 未能完全退出（主进程 \(alive)，残留进程 \(orphans.count) 个），本次未写认证、未搬会话，请重试"
            Logger.log(.switchAccount, "[iBalance] abort switch: \(detail)")
            // 认证文件没动过 → 直接把原账号的客户端拉回来，别让用户面对「App 被关了、号也没切」
            if wasRunning || !alive.isEmpty { restartWorkBuddy() }
            return .failed(detail)
        }

        // 3. 写认证（以现有文件为底 + 原子写 + 回读校验）
        if let err = writeAuthFile(account) {
            Logger.log(.switchAccount, "[iBalance] writeAuthFile FAILED: \(err)")
            restartWorkBuddy()
            return .failed("写入认证文件失败：\(err)（已重启恢复原账号）")
        }

        // 4. 同步共享：把全部会话归属搬给新账号 + 记忆广播（详见 WbShare.swift）。
        //    ⚠️ 这是「多账号共享全部对话历史」的唯一实现：WB 客户端按 sessions.user_id
        //    过滤会话列表，闭源改不了查询 ⇒ 想让每个账号都看到全部对话，只能每次切号
        //    把归属搬到当前账号。2026-10-25 曾一度移除此步（用户反馈切号后「历史丢失」），
        //    随后用户明确要求三账号都要看到全部对话 ⇒ 恢复自动搬移。
        //    前提：**切号必须走 iBalance**；在 WB 桌面端里手动切号只改 auth 不搬会话，
        //    而且搬走的会话在原账号就看不到了 —— 那是 10-20「338 条历史丢失」的根因。
        let share = WbShareSync.perform(targetUid: account.uid, nicknameByUid: [:])
        Logger.log(.switchAccount, "[wb-share] on-switch: uid=\(account.uid) movedSessions=\(share.movedSessions) movedSpaces=\(share.movedSpaces) movedAutomations=\(share.movedAutomations) movedModelSwitches=\(share.movedModelSwitches) orphanSpaces=\(share.orphanSpacesCleared) remainingForeign=\(share.remainingOtherUidSessions) memorySynced=\(share.memorySynced) err=\(share.error ?? "none")")

        // 5. 重启 WorkBuddy Desktop
        let launched = restartWorkBuddy()

        // 6. 后台复核（+6s）：5.13 客户端启动会把明文登录态迁移成 `~/.workbuddy/auth` 的密文副本；
        //    若这时把旧账号回写进明文文件，下一次任何读取都会回到旧账号。只纠文件 + 告知，不反复重启。
        scheduleAuthAudit(for: account, generation: generation)

        if !launched {
            return .partial("账号已切换，但 WorkBuddy 未能在 5 秒内启动，请手动打开")
        }
        if let err = share.error {
            return .partial("账号已切换，但会话未同步：\(err)")
        }
        Logger.log(.switchAccount, "[iBalance] switchAccount done, total \(ProcessUtil.ms(since: t0))ms")
        return .ok
    }

    /// 切号后 +6s 复核登录态：目标 uid 被换回别的账号时重写 auth 文件并提示。
    /// 只在**文件**层面纠正（不在客户端启动后再杀一次进程），用户重启 WorkBuddy 即回到目标账号。
    private static func scheduleAuthAudit(for account: WBAccount, generation: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6) {
            // 这 6 秒里又切了号？本次审计作废 —— 否则会把 auth 改回「上一个」账号，
            // 反而破坏后一次切号（A→B 连切时必踩）。
            guard currentSwitchGeneration() == generation else {
                Logger.log(.switchAccount, "[wb-switch] audit: 期间又切过号（gen \(generation) → \(currentSwitchGeneration())），本次复核作废")
                return
            }
            invalidateAuthCache()
            guard let now = authInfo() else {
                Logger.log(.switchAccount, "[wb-switch] audit: auth 文件此时不可读（客户端可能正在重写），跳过")
                return
            }
            guard now.uid != account.uid else { return }
            guard currentSwitchGeneration() == generation else { return }   // 读盘期间又切号 → 放弃纠写
            Logger.log(.switchAccount, "[wb-switch] audit: 登录态被回写成 \(now.uid)（目标 \(account.uid)），重写认证文件")
            if let err = writeAuthFile(account) {
                Logger.log(.switchAccount, "[wb-switch] audit rewrite FAILED: \(err)")
                return
            }
            DispatchQueue.main.async {
                (NSApp.delegate as? AppDelegate)?.notify(
                    "WorkBuddy 登录态被回写",
                    "切号后有进程把登录态改回了「\(now.nickname)」，已纠正认证文件；重启 WorkBuddy 即回到目标账号。")
            }
        }
    }

    /// 置空 auth 缓存（写入/复核后必须让下一次读取走磁盘）
    static func invalidateAuthCache() {
        authCacheLock.lock()
        cachedAuth = nil
        cachedAuthMtime = nil
        cachedAuthPath = nil
        cachedAuthFetchedAt = .distantPast
        authCacheLock.unlock()
    }

    /// 递归找 `$wbEncrypted` 包裹（判定「这份 auth 是否整份加密」）
    private static func containsEncrypted(_ value: Any) -> Bool {
        if let dict = value as? [String: Any] {
            if dict["$wbEncrypted"] != nil { return true }
            return dict.values.contains { containsEncrypted($0) }
        }
        if let list = value as? [Any] { return list.contains { containsEncrypted($0) } }
        return false
    }

    /// 新账号的最小 account 对象（文件里没有它的资料时用这个）
    private static func defaultAccountObject(_ account: WBAccount) -> [String: Any] {
        [
            "uid": account.uid,
            "nickname": account.nickname,
            "type": "personal",
            "lastLogin": true,
            "isCreator": false,
            "isAdmin": false,
            "pluginEnabled": true,
            "accountType": "",
            "idp": "",
            "areaInfoComplete": false,
            "isFirstLogin": false,
            "isCurrentOneIdEnterprise": false,
            "isCurrentOneIdPersonal": false,
            "oneidAccountId": "",
            "deployStatus": ["statusCode": 0, "statusMsg": "", "detailMsg": ""],
            "sso": ["domain": "", "domainModifiedTimes": 0],
        ]
    }

    /// 将账号凭据写入 auth 文件（原子写 + 回读校验）。
    /// 目标 = `authPath`（5.13 起是 `~/.workbuddy/auth/workbuddy-desktop.info`；这是**唯一生效的写点**）。
    /// 三条老规矩保留：
    ///  1. 以**现有文件为底**再覆盖 account/auth：顶层还有 `accounts`/`allAccounts`
    ///     （内置切号菜单的账号清单）与客户端自己写的字段，整份重建会清掉它们（cockpit #3482）；
    ///  2. 账号资料优先沿用同一 uid 在 `accounts[]` 里的完整条目（avatarUrl/uin/企业字段）；
    ///  3. **原本加密的文件，写进去的敏感字段也要加密**（`$wbEncrypted` AES-GCM，钥取自 native 绑定），
    ///     明文/密文混写会让客户端对不上；取钥失败就报错，不降级写明文。
    /// 返回 nil = 写入且校验通过；非 nil = 失败原因。
    private static func writeAuthFile(_ account: WBAccount) -> String? {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        // 到期时间**以 JWT 为准**：本地 expiresAt 是导入快照，会与 token 脱节；
        // 之前伪造「access 60 天 / refresh 90 天」会让客户端误判 token 仍有效 ——
        // 该刷新的不刷新，过期的一写进去就 confirmed_expiry 登出。
        let accessExp = jwtExpiry(account.token) ?? (account.expiresAt > 0 ? account.expiresAt : 0)
        let refreshExp = jwtExpiry(account.refreshToken)
        let expiresAtMs = accessExp > 0 ? Int64(accessExp * 1000) : nowMs + 3_600_000
        let refreshExpiresAtMs = (refreshExp ?? 0) > 0 ? Int64((refreshExp ?? 0) * 1000) : expiresAtMs
        let expiresInSec = max(0, (expiresAtMs - nowMs) / 1000)
        let refreshExpiresInSec = max(0, (refreshExpiresAtMs - nowMs) / 1000)

        let target = authPath
        let targetEncrypted: Bool = {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: target)) else {
                return target == canonicalAuthPath   // 文件不在：新位置默认按加密写（5.13 之后都是密文）
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) else { return false }
            return containsEncrypted(obj)
        }()

        func buildRoot(base: [String: Any], encrypt: Bool) -> [String: Any]? {
            func field(_ plain: String) -> Any? {
                guard encrypt else { return plain }
                return WBAtRestCrypto.seal(plain)   // nil = 取不到静态钥
            }
            guard let nick = field(account.nickname),
                  let token = field(account.token),
                  let refresh = field(account.refreshToken) else { return nil }

            // 资料底：同 uid 在 accounts/allAccounts 的条目 > 顶层 account > 最小模板
            func entry(_ value: Any?) -> [String: Any]? {
                (value as? [Any])?.first { ($0 as? [String: Any])?["uid"] as? String == account.uid }
                    as? [String: Any]
            }
            var profile = entry(base["accounts"]) ?? entry(base["allAccounts"])
            if profile == nil, (base["account"] as? [String: Any])?["uid"] as? String == account.uid {
                profile = base["account"] as? [String: Any]
            }
            var accountObj = profile ?? defaultAccountObject(account)
            accountObj["uid"] = account.uid
            accountObj["nickname"] = nick
            accountObj["lastLogin"] = true

            var root = base
            root["account"] = accountObj
            let authObj: [String: Any] = [
                "accessToken": token,
                "refreshToken": refresh,
                "tokenType": "Bearer",
                "domain": account.domain,
                "expiresAt": expiresAtMs,
                "expiresIn": expiresInSec,
                "refreshExpiresAt": refreshExpiresAtMs,
                "refreshExpiresIn": refreshExpiresInSec,
                "lastRefreshTime": nowMs,
                "scope": "openid profile offline_access email",
                "notBeforePolicy": 1724292326,
                "sessionState": "",
            ]
            root["auth"] = authObj
            // accounts / allAccounts：按 uid 就地替换，其余账号条目原样保留（否则内置切号菜单只剩一个号）
            func upsert(_ value: Any?) -> [Any] {
                var list = (value as? [Any]) ?? []
                var replaced = false
                list = list.map { item in
                    guard let dict = item as? [String: Any],
                          (dict["uid"] as? String) == account.uid else { return item }
                    replaced = true
                    var merged = dict
                    for (k, v) in accountObj { merged[k] = v }
                    return merged
                }
                if !replaced { list.append(accountObj) }
                return list
            }
            root["accounts"] = upsert(root["accounts"])
            root["allAccounts"] = upsert(root["allAccounts"])
            return root
        }

        func write(_ path: String, encrypt: Bool) -> String? {
            var base: [String: Any] = [:]
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                base = obj
            }
            guard let root = buildRoot(base: base, encrypt: encrypt) else {
                return "取不到 WorkBuddy 静态钥（native 绑定不可用），已停止写入以免破坏加密登录态"
            }
            guard JSONSerialization.isValidJSONObject(root),
                  let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted]) else {
                return "认证文件结构无法序列化"
            }
            do {
                try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
            } catch {
                return error.localizedDescription
            }
            return nil
        }

        // 切号前记下「登出标记」的原始内容：写完再删（只在内容没变时删，
        // 期间客户端若又写了新的登出事件就不动，避免盖掉真实事件）
        let markerCandidates = [target, mirrorAuthPath].compactMap { $0 }.flatMap {
            [$0 + ".logout-origin.json", $0 + ".logged-out"]
        }
        let staleMarkers: [(path: String, data: Data)] = markerCandidates.compactMap { p in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: p)) else { return nil }
            return (p, data)
        }

        if let err = write(target, encrypt: targetEncrypted) { return err }
        // 兼容镜像（CLI / 扩展 / 旧版客户端）：明文，失败不影响切号只记日志
        if let mirror = mirrorAuthPath, let err = write(mirror, encrypt: false) {
            Logger.log(.switchAccount, "[iBalance] mirror auth write FAILED (\(mirror)): \(err)")
        }

        // 清「登出标记」：客户端把 `logout-origin.json` 当作 `file_auth.logout_marker`，
        // 见到它就认定**上一个身份**已登出（`auth.loss / identity_became_unavailable`），
        // 然后回落到 `accounts` 里另一个号 —— 表现就是「切过去了，看到的却不是这个号的对话」。
        // cockpit 的 `write_auth_if_current` 也是「显式切号成功后清标记」。
        for marker in staleMarkers {
            guard let now = try? Data(contentsOf: URL(fileURLWithPath: marker.path)),
                  now == marker.data else { continue }
            try? FileManager.default.removeItem(atPath: marker.path)
            Logger.log(.switchAccount, "[iBalance] cleared stale logout marker: \(((marker.path as NSString).lastPathComponent))")
        }

        // 回读校验：磁盘上必须已经是目标账号（捕获「写完立刻被旧实例覆盖」）
        invalidateAuthCache()
        guard let written = authInfo() else { return "写入后回读失败（认证文件不可解析）" }
        guard written.uid == account.uid else { return "写入后被改回其他账号（uid=\(written.uid)）" }
        guard written.token == account.token else { return "写入后 accessToken 不一致" }
        return nil
    }

    /// 维护型操作（改 workbuddy.db / 搬历史目录）前：让客户端彻底退出。
    /// 与切号同一套「主进程 + 同 exe 子进程都清零」口径；返回 false = 仍有进程活着，别动库。
    @discardableResult
    static func stopForMaintenance() -> Bool {
        if ProcessUtil.mainPids(bundleId: wbBundleId).isEmpty {
            Thread.sleep(forTimeInterval: 0.3)
        }
        ProcessUtil.killMainProcesses(bundleId: wbBundleId, label: "WorkBuddy")
        if !waitUntilQuiet(1.5), let exec = ProcessUtil.appExecutablePath(bundleId: wbBundleId) {
            _ = ProcessUtil.cleanupRemainingElectronProcesses(executablePath: exec, label: "WorkBuddy")
        }
        return waitUntilQuiet(1.5)
    }

    /// WorkBuddy (Electron) 的 userData 目录，单实例锁文件所在处
    private static let wbUserDataDir = NSHomeDirectory() + "/.workbuddy/app"

    /// 重启 WorkBuddy Desktop（切号与同步共享复用）：走 ProcessUtil.relaunch 通用三件套
    ///（清单实例锁 → 清孤儿 Electron 进程 → open -b + 5s 验证重试），与 TRAE/ZCode 同口径。
    /// 可执行文件路径不再硬编码，由 bundle id 从 Info.plist 解析。
    /// 返回 false = 5s 内没等到主进程（冷启动失败），调用方需要提示用户。
    @discardableResult
    static func restartWorkBuddy() -> Bool {
        ProcessUtil.relaunch(bundleId: wbBundleId, label: "WorkBuddy",
                             lockDirs: [wbUserDataDir])
    }

    // MARK: 积分汇总

    /// 直接调用 CodeBuddy API 获取当前账号的剩余额度与总额度。
    /// POST /v2/billing/meter/get-user-resource，Bearer token + X-User-Id。
    /// 只累加 Status==0（有效）账户的 CycleCapacityRemainPrecise / CycleCapacitySizePrecise。
    static func fetchSummary() async -> (remain: Double, total: Double)? {
        guard let auth = authInfo() else { return nil }
        return await fetchSummaryForAccount(token: auth.token, uid: auth.uid, domain: auth.domain)
    }

    /// 查询指定 WorkBuddy 账号的剩余额度与总额度（多号场景）。
    static func fetchSummaryForAccount(token: String, uid: String, domain: String) async -> (remain: Double, total: Double)? {
        (await fetchSummaryForAccountDetailed(token: token, uid: uid, domain: domain)).summary
    }

    /// 带 HTTP 状态码的余额查询。401 = 会话被服务端吊销（JWT 的 exp 还看不出问题），
    /// 调用方应续期后重试一次；其它失败（网络/5xx）重试无益。
    static func fetchSummaryForAccountDetailed(token: String, uid: String, domain: String)
        async -> (summary: (remain: Double, total: Double)?, status: Int) {
        guard let url = URL(string: "https://\(domain)/v2/billing/meter/get-user-resource") else {
            return (nil, -1)
        }
        let headers = [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json",
            "X-User-Id": uid,
        ]
        let (data, status) = await HTTP.requestWithRetry(
            url: url, method: "POST", headers: headers, body: Data("{}".utf8), timeout: 10
        )
        guard status == 200, let data,
              let resp = try? JSONDecoder().decode(ResourceResponse.self, from: data) else { return (nil, status) }

        var remain: Double = 0
        var total: Double = 0
        for acc in resp.data?.Response?.Data?.Accounts ?? [] {
            guard acc.Status == 0 else { continue }
            if let precise = acc.CycleCapacityRemainPrecise, let v = Double(precise) {
                remain += v
            } else if let r = acc.CycleCapacityRemain {
                remain += r.value
            }
            if let sizePrecise = acc.CycleCapacitySizePrecise, let v = Double(sizePrecise) {
                total += v
            } else if let size = acc.CycleCapacitySize {
                total += size
            }
        }
        // 同一份响应顺手聚合成「积分包明细」：卡片 hover 直接读缓存，不再发第二个请求
        cacheCreditPackages(uid: uid, accounts: resp.data?.Response?.Data?.Accounts ?? [])
        return ((remain, total), status)
    }
    private struct ResourceResponse: Decodable {
        struct Layer1: Decodable {
            struct Layer2: Decodable {
                struct Layer3: Decodable {
                    struct Account: Decodable {
                        let Status: Int?
                        let CycleCapacityRemainPrecise: String?
                        let CycleCapacityRemain: FlexibleDouble?
                        let CycleCapacitySizePrecise: String?
                        let CycleCapacitySize: Double?
                        /// 积分包分类依据（官方 code 决定「套餐基础 / 平台奖励 / 加量包」）
                        let PackageCode: String?
                        let PackageName: String?
                    }
                    let Accounts: [Account]?
                }
                let Data: Layer3?
            }
            let Response: Layer2?
        }
        let data: Layer1?
    }

    // MARK: 积分包明细（卡片 hover 弹窗的数据源）

    /// 一组积分包（官方分类口径，对齐 cockpit `quota-model.ts` 的 base/activity/extra/other）
    struct CreditGroup {
        let key: String
        let label: String
        let total: Double
        let remain: Double
        var used: Double { max(0, total - remain) }
        /// 剩余百分比（0…100）
        var remainPercent: Double { total > 0 ? max(0, min(100, remain / total * 100)) : 0 }
    }

    struct CreditPackages {
        let uid: String
        let totalRemain: Double
        let groups: [CreditGroup]
        let fetchedAt: Date
    }

    /// 官方 PackageCode 片段 → 分类（code 形如 `TCACA_code_007_nzdH5h4Nl0`，只匹配前缀片段）
    private static let creditBaseCodes = ["code_001", "code_006", "code_008", "code_002", "code_003",
                                          "code_005", "code_023", "code_026", "code_027", "code_035",
                                          "code_039", "code_040", "code_enterprise"]
    private static let creditActivityCodes = ["code_007", "code_028", "code_029", "code_030", "code_037"]
    private static let creditExtraCodes = ["code_009", "code_036", "code_038"]

    private static func creditGroupKey(code: String?, name: String?) -> String {
        let c = code ?? ""
        let n = name ?? ""
        if creditBaseCodes.contains(where: { c.contains($0) }) || n.contains("基础") { return "base" }
        if creditActivityCodes.contains(where: { c.contains($0) }) || n.contains("赠") { return "activity" }
        if creditExtraCodes.contains(where: { c.contains($0) }) { return "extra" }
        return "other"
    }

    private static let creditGroupLabels: [(key: String, label: String)] = [
        ("base", "套餐基础积分"), ("activity", "平台奖励积分"),
        ("extra", "加量包"), ("other", "其他积分"),
    ]

    private static let creditCacheLock = NSLock()
    private static var creditCache: [String: CreditPackages] = [:]

    /// 上一次余额查询里顺带算好的积分包明细（Panel hover 同步读取，不发请求）
    static func creditPackages(uid: String) -> CreditPackages? {
        creditCacheLock.lock()
        defer { creditCacheLock.unlock() }
        return creditCache[uid]
    }

    /// 把一次 `get-user-resource` 的 Accounts 聚合成分类明细并缓存
    private static func cacheCreditPackages(uid: String, accounts: [ResourceResponse.Layer1.Layer2.Layer3.Account]) {
        var buckets: [String: (total: Double, remain: Double)] = [:]
        var totalRemain: Double = 0
        for acc in accounts {
            guard (acc.Status ?? 0) == 0 else { continue }   // 0 = 在期；3 = 已用尽
            let total = Double(acc.CycleCapacitySizePrecise ?? "") ?? acc.CycleCapacitySize ?? 0
            let remain = Double(acc.CycleCapacityRemainPrecise ?? "")
                ?? acc.CycleCapacityRemain?.value ?? 0
            let key = creditGroupKey(code: acc.PackageCode, name: acc.PackageName)
            var bucket = buckets[key] ?? (0, 0)
            bucket.total += total
            bucket.remain += remain
            buckets[key] = bucket
            totalRemain += remain
        }
        let groups = creditGroupLabels.compactMap { item -> CreditGroup? in
            guard let b = buckets[item.key], b.total > 0 else { return nil }
            return CreditGroup(key: item.key, label: item.label, total: b.total, remain: b.remain)
        }
        let snapshot = CreditPackages(uid: uid, totalRemain: totalRemain, groups: groups, fetchedAt: Date())
        creditCacheLock.lock()
        creditCache[uid] = snapshot
        creditCacheLock.unlock()
    }

    // MARK: 用户资源（裂变包重置日，口径参照 cockpit-tools）

    /// 拉取用户资源包列表：ProductCode p_tcaca、Status[0,3]（在期/已用尽）、
    /// PackageEndTimeRange 从现在到 +101 年取全量。失败返回 nil。
    static func fetchUserResources(token: String, uid: String, domain: String) async -> [[String: Any]]? {
        guard let url = URL(string: "https://\(domain)/v2/billing/meter/get-user-resource") else { return nil }
        let headers = [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json",
            "X-User-Id": uid,
        ]
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let now = Date()
        let body: [String: Any] = [
            "PageNumber": 1,
            "PageSize": 100,
            "ProductCode": "p_tcaca",
            "Status": [0, 3],
            "PackageEndTimeRangeBegin": df.string(from: now),
            "PackageEndTimeRangeEnd": df.string(from: now.addingTimeInterval(3600.0 * 24 * 365 * 101)),
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        let (data, status) = await HTTP.request(url: url, method: "POST", headers: headers, body: payload, timeout: 10)
        guard status == 200, let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let inner = nestedDict(json, keys: ["data", "Response", "Data"]) ?? [:]
        return inner["Accounts"] as? [[String: Any]]
    }

    /// 裂变包重置日：PackageName 含「裂变」优先，兜底 gift（code_006）/ activity
    /// （code_007 活动赠送包）。日期口径与官方一致 = 到期时间：
    /// DeductionEndTime（毫秒时间戳）→ ExpiredTime → CycleEndTime 兜底，
    /// 字符串兼容「2026/09/23 00:02:52」「2026-09-23T00:02:52」两种分隔。
    /// 多个命中取最早的。
    static func fetchFissionReset(token: String, uid: String, domain: String) async -> Date? {
        guard let resources = await fetchUserResources(token: token, uid: uid, domain: domain) else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func parseDate(_ r: [String: Any]) -> Date? {
            // 实测（2026-08-23）：官方「到期时间」展示的是在期包的 CycleEndTime；
            // DeductionEndTime 是滚动扣费窗口（≈当下），不能用作重置日
            for key in ["CycleEndTime", "ExpiredTime"] {
                guard let s = r[key] as? String, !s.isEmpty else { continue }
                let normalized = s.replacingOccurrences(of: "T", with: " ")
                    .replacingOccurrences(of: "/", with: "-")
                if let d = df.date(from: normalized) { return d }
            }
            if let ms = r["DeductionEndTime"] as? Double, ms > 0 {
                return Date(timeIntervalSince1970: ms / 1000)
            }
            return nil
        }
        // 名称含「裂变」优先（实测包名「CodeBuddy个人版国内运营裂变包」，同账号可有
        // 多条：已用尽 Status=3 是历史记录，在期 Status=0 才是官方展示口径），
        // 无名称命中退 gift/activity code。两级都只取未来日期，在期包优先。
        let now = Date()
        func pick(_ predicate: ([String: Any]) -> Bool) -> Date? {
            let matched = resources.filter(predicate)
            for wantActive in [true, false] {
                var best: Date?
                for r in matched {
                    let active = (r["Status"] as? Int) == 0
                    guard active == wantActive, let d = parseDate(r), d > now,
                          best == nil || d < best! else { continue }
                    best = d
                }
                if let best { return best }
            }
            return nil
        }
        return pick { (($0["PackageName"] as? String) ?? "").contains("裂变") }
            ?? pick { let c = ($0["PackageCode"] as? String) ?? ""
                return c == "TCACA_code_006_DbXS0lrypC" || c == "TCACA_code_007_nzdH5h4Nl0" }
    }

    // MARK: 签到状态 / 领取

    /// 查询签到状态：直接调用 daily-checkin（幂等，已签时返回非 0 bizCode + 状态信息）。
    /// 返回 (todayCheckedIn, available, continuousDays, reward)；失败返回 nil。
    static func fetchCheckinStatus(token: String, uid: String, domain: String) async -> (todayCheckedIn: Bool, available: Bool, continuousDays: Int, reward: Int)? {
        guard let url = URL(string: "https://\(domain)/v2/billing/meter/daily-checkin") else { return nil }
        let headers = [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json",
            "X-User-Id": uid,
        ]
        let (data, status) = await HTTP.request(url: url, method: "POST", headers: headers, body: Data("{}".utf8), timeout: 10)
        // 接受 200（签到成功）和 400（已签到 code=10001）两种情况
        guard (status == 200 || status == 400), let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let bizCode = (json["code"] as? Int) ?? (nestedDict(json, keys: ["data"])?["Code"] as? Int) ?? -1
        let inner = nestedDict(json, keys: ["data", "Response", "Data"]) ?? nestedDict(json, keys: ["data"]) ?? json
        // bizCode == 0 → 刚刚签到成功；bizCode == 10001 → 今天已签到
        let todayCheckedIn = bizCode == 0 || bizCode == 10001 || (inner["today_checked_in"] as? Bool ?? false)
        let available = bizCode == 0
        // 连续天数：尝试多种字段名
        let continuousDays = (inner["continuous_days"] as? Int)
            ?? (inner["streak"] as? Int)
            ?? (inner["consecutive_days"] as? Int)
            ?? (inner["days"] as? Int)
            ?? (inner["checkin_days"] as? Int)
            ?? 0
        // reward 可能是 dict { credit: 100 } 也可能是数字
        var reward = 0
        if let r = inner["reward"] as? [String: Any] {
            reward = (r["credit"] as? Int) ?? (r["credits"] as? Int) ?? (r["today_credit"] as? Int) ?? 0
        }
        if reward == 0 {
            reward = (inner["credit"] as? Int)
                ?? (inner["today_credit"] as? Int)
                ?? (inner["credits"] as? Int)
                ?? (inner["reward_credit"] as? Int)
                ?? 0
        }
        // 字符串形式的数字
        if reward == 0 {
            for k in ["credit", "today_credit", "credits", "reward_credit"] {
                if let s = inner[k] as? String, let v = Int(s) { reward = v; break }
            }
        }
        return (todayCheckedIn, available, continuousDays, reward)
    }

    /// 执行签到。返回 (success, creditDesc, msg)。
    static func claimCheckin(token: String, uid: String, domain: String) async -> (success: Bool, creditDesc: String, msg: String) {
        guard let url = URL(string: "https://\(domain)/v2/billing/meter/daily-checkin") else {
            return (false, "", "URL 非法")
        }
        let headers = [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json",
            "X-User-Id": uid,
        ]
        let (data, status) = await HTTP.request(url: url, method: "POST", headers: headers, body: Data("{}".utf8), timeout: 10)
        guard status == 200, let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (false, "", "HTTP \(status)")
        }
        let bizCode = (json["code"] as? Int) ?? (nestedDict(json, keys: ["data"])?["Code"] as? Int) ?? -1
        guard bizCode == 0 else {
            let errMsg = (json["message"] as? String) ?? (json["msg"] as? String) ?? "code \(bizCode)"
            return (false, "", errMsg)
        }
        let inner = nestedDict(json, keys: ["data", "Response", "Data"]) ?? nestedDict(json, keys: ["data"]) ?? json
        let reward = inner["reward"] as? [String: Any]
        let credit = reward?["credit"] ?? inner["credit"] ?? inner["today_credit"]
        let creditDesc = (credit != nil) ? "\(credit!)" : ""
        return (true, creditDesc, "")
    }

    // MARK: token 自动刷新

    /// 从 JWT 取 `exp`（access / refresh 都是 JWT；解不出返回 nil）。
    /// ⚠️ 本地 `account.expiresAt` 是**导入时的快照**，token 在别处刷新/轮换后它就失真了
    /// （12-14 实测：expiresAt 说还有效，JWT 里其实早过期 → 401 / 切号后客户端直接登出）。
    static func jwtExpiry(_ token: String) -> TimeInterval? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = obj["exp"] as? NSNumber else { return nil }
        return exp.doubleValue
    }

    /// 账号真实到期时间：JWT 的 exp 优先，解不出才退回本地字段
    static func effectiveExpiry(_ account: WBAccount) -> TimeInterval {
        jwtExpiry(account.token) ?? account.expiresAt
    }

    /// 已提醒过的「非 iBalance 切号」uid（只在 uid 变化后提醒一次，不刷屏）
    private static var lastForeignWarnUid: String?

    /// 检测到「客户端内切号 / 客户端自动回落到另一个号」后是否需要提醒
    static func shouldWarnOutOfBandSwitch(uid: String) -> Bool {
        authCacheLock.lock()
        defer { authCacheLock.unlock() }
        if lastForeignWarnUid == uid { return false }
        lastForeignWarnUid = uid
        return true
    }

    /// 从 JWT 取 `sub`（= 账号 uid），用于把别处存的票对上号
    static func jwtSubject(_ token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["sub"] as? String
    }

    /// 兜底取凭据：自己续期失败后，从 cockpit 账号库拿同一 uid 的票。
    /// ⚠️ cockpit 的票同样可能是死的（2026-12-14 实测 `invalid_grant: Offline user session not found`），
    /// 所以**必须验活通过才返回**；返回 nil 就表示「那边也没有可用凭据」，不要当成成功。
    static func adoptFromCockpit(_ account: WBAccount) async -> WBAccount? {
        guard let cred = CockpitCreds.credential(forUid: account.uid) else {
            Logger.log(.switchAccount, "[wb-cred] cockpit 里没有 uid=\(account.uid.prefix(8)) 的可用凭据")
            return nil
        }
        var candidate = account
        candidate.token = cred.accessToken
        candidate.refreshToken = cred.refreshToken
        if let exp = jwtExpiry(cred.accessToken) { candidate.expiresAt = exp }

        // 1) 直接用它的 access token 试一次
        var status = (await fetchSummaryForAccountDetailed(token: candidate.token, uid: candidate.uid,
                                                          domain: candidate.domain)).status
        // 2) 401 → 用它的 refresh token 换一次新票（端点已修正为 copilot 网关）
        if status == 401, case let (renewed?, _) = await refreshToken(candidate, margin: .infinity) {
            candidate = renewed
            status = (await fetchSummaryForAccountDetailed(token: candidate.token, uid: candidate.uid,
                                                          domain: candidate.domain)).status
        }
        guard status == 200 else {
            Logger.log(.switchAccount, "[wb-cred] cockpit 的凭据也不可用 uid=\(account.uid.prefix(8)) status=\(status)")
            return nil
        }
        Logger.log(.switchAccount, "[wb-cred] 已采用 cockpit 的凭据 uid=\(account.uid.prefix(8)) exp=\(Int(effectiveExpiry(candidate)))")
        return candidate
    }

    /// 切号前验活：返回「服务端认可」的 account，或失败原因。
    /// ⚠️ JWT 的 exp 只说明「这张票本来能用到什么时候」，看不出**会话已被吊销**
    /// （在别处登出、客户端刷新换票、权限变更都会让旧 access token 变成 401）。
    /// 把死票写进 auth，客户端一启动就 `confirmed_expiry` 登出 —— 所以这里必须打一次真接口确认。
    static func verifiedForSwitch(_ account: WBAccount) async -> (WBAccount?, String?) {
        var target = account
        if case let (renewed?, _) = await refreshToken(target, margin: 600) { target = renewed }

        func probe() async -> Int {
            (await fetchSummaryForAccountDetailed(token: target.token, uid: target.uid, domain: target.domain)).status
        }
        var status = await probe()
        if status == 401, case let (r2?, _) = await refreshToken(target, margin: .infinity),
           r2.token != target.token {
            Logger.log(.switchAccount, "[iBalance] switch verify: 401 → 续期后重试 uid=\(target.uid)")
            target = r2
            status = await probe()
        }
        // 兜底：自己续不了，试试 cockpit 那边存的票（同样要验活）
        if status == 401, let adopted = await adoptFromCockpit(target) {
            target = adopted
            status = 200
        }
        if status == 401 {
            return (nil, "账号「\(account.nickname)」的凭据已被服务端吊销（本地 refreshToken 与 cockpit 里的副本都换不出新票），切过去客户端会直接登出。请先在 WorkBuddy 里重新登录该账号再导入")
        }
        return (target, nil)
    }

    /// 若 access_token 距过期不足 `margin` 秒（按 JWT exp 判），用 refreshToken 续期。
    /// 返回的 account 可能已被更新（新 token/refreshToken/expiresAt），调用方负责持久化。
    static func refreshTokenIfNeeded(account: WBAccount, margin: TimeInterval = 3600) async -> WBAccount {
        (await refreshToken(account, margin: margin)).0 ?? account
    }

    /// 续期（不满足条件时原样返回同一个 account）。
    /// 返回 (nil, 失败原因) = 需要续期但没成功——**调用方必须当成失败处理**，
    /// 把过期凭据写进 auth 会让客户端 `confirmed_expiry` 直接登出。
    static func refreshToken(_ account: WBAccount, margin: TimeInterval = 3600) async -> (WBAccount?, String?) {
        // 无 refreshToken（如当前登录账号由 workbuddy-desktop.info 自动刷新）→ 不归我们管
        guard !account.refreshToken.isEmpty else {
            return (effectiveExpiry(account) > Date().timeIntervalSince1970 ? account : nil,
                    "该账号没有保存 refreshToken，无法续期")
        }
        let nowTs = Date().timeIntervalSince1970
        let exp = effectiveExpiry(account)
        if exp == 0 || exp - nowTs > margin { return (account, nil) }
        // ⚠️ 续期端点不在账号 domain 上，而是共用的 copilot 网关；且必须带 UA +
        //    `X-Auth-Refresh-Source: plugin` + `X-Domain`——少任何一个都是 401/403
        //    （2026-12-14 实测：旧写法打 `https://{domain}/v2/plugin/auth/token/refresh` 直接 401，
        //    表现成「续期失败 / 凭据已失效」，其实票是好的）。
        guard let url = URL(string: "https://copilot.tencent.com/v2/plugin/auth/token/refresh") else {
            return (nil, "续期地址无效")
        }
        let headers = [
            "Authorization": "Bearer \(account.token)",
            "X-Refresh-Token": account.refreshToken,
            "X-Auth-Refresh-Source": "plugin",
            "X-Domain": account.domain,
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            "Content-Type": "application/json",
            "Accept": "application/json",
        ]
        let (data, status) = await HTTP.request(url: url, method: "POST", headers: headers, body: Data("{}".utf8), timeout: 15)
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, "续期请求失败（HTTP \(status)，响应非 JSON）")
        }
        let code = (json["code"] as? Int) ?? -1
        guard status == 200, code == 0 || code == 200, let d = json["data"] as? [String: Any] else {
            let msg = (json["message"] as? String) ?? (json["msg"] as? String) ?? "HTTP \(status)"
            // 12153 / invalid_grant = 服务端已经没有这个 offline session（在别处登出、被换票踢掉）
            let hint = (msg.contains("invalid_grant") || code == 12153)
                ? "（该号的 offline session 已被服务端清除，只能在 WorkBuddy 里重新登录）" : ""
            return (nil, (code > 0 ? "code \(code): " : "") + msg + hint)
        }
        let newToken = (d["accessToken"] as? String) ?? (d["access_token"] as? String) ?? ""
        guard !newToken.isEmpty else { return (nil, "续期返回空 accessToken") }
        var updated = account
        updated.token = newToken
        if let newRefresh = (d["refreshToken"] as? String) ?? (d["refresh_token"] as? String), !newRefresh.isEmpty {
            updated.refreshToken = newRefresh
        }
        if let ea = d["expiresAt"] as? Double { updated.expiresAt = ea }
        else if let ea = d["expires_at"] as? Double { updated.expiresAt = ea }
        else if let ea = d["expiresAt"] as? Int { updated.expiresAt = TimeInterval(ea) }
        else if let ea = d["expires_at"] as? Int { updated.expiresAt = TimeInterval(ea) }
        else if let jwt = jwtExpiry(newToken) { updated.expiresAt = jwt }
        else {
            let expIn: Double = (d["expiresIn"] as? Double) ?? Double((d["expiresIn"] as? Int) ?? 0)
            if expIn > 0 { updated.expiresAt = nowTs + expIn }
        }
        return (updated, nil)
    }
}
