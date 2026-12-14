// WbOwnershipGuard.swift — iBalance
// 会话归属守护：把「当前登录账号 == 全部本地会话的 owner」当成一条**持续维持的不变量**，
// 而不是只在 iBalance 切号那一刻成立。
//
// 为什么需要它：
// - WorkBuddy 客户端按 `sessions.user_id = 当前 uid` 过滤会话列表；会话正文按 cwd 存盘、与 uid 无关。
// - 只要账号不是经 iBalance 切的（客户端内置账号菜单、客户端自己回落、别处登录顶掉），
//   uid 变了但 `sessions.user_id` 没变 ⇒ 新账号列表是空的，看起来就是「切号后对话全丢，且重启不自愈」。
// - 客户端运行中不能动 workbuddy.db（它会持续写、且内存态可能覆盖），所以修复必须挑**客户端已退出**的窗口：
//     ① iBalance 启动时（客户端没在跑）
//     ② 监听到 WorkBuddy 退出后 1s
//     ③ 刷新轮询里发现不一致且客户端没在跑
//   客户端正在跑又发现不一致时**不杀它**，只提醒一次，等它自己退出时再补（自动，无需用户操作）。
//
// 安全边界：
// - 只写四张表的归属列 + 记忆文件（复用 `WbShareSync.perform`，内部单事务 + data_version 校验 + 复核）。
// - 客户端在跑 / iBalance 正在切号 / 已有一次修复在跑 → 直接跳过（不排队的即时任务，下一轮再来）。
// - 修完把该 uid 的侧栏快照缓存删掉：那是 per-uid 的**首帧**缓存，不删会先画上一次的旧列表。

import Foundation

enum WbOwnershipGuard {

    private static let lock = NSLock()
    private static var repairing = false

    /// 客户端是否真的没在跑（连拉起的 300ms 窗口也判掉）
    private static func workBuddyIdle() -> Bool {
        guard ProcessUtil.mainPids(bundleId: WorkBuddyService.bundleIdentifier).isEmpty else { return false }
        Thread.sleep(forTimeInterval: 0.3)
        return ProcessUtil.mainPids(bundleId: WorkBuddyService.bundleIdentifier).isEmpty
    }

    /// 尝试把全部本地会话归属补齐到「当前登录账号」。返回 true = 真的做了修复。
    /// 只在安全窗口内执行；任何前置条件不满足就静默返回 false（下一轮触发点还会来）。
    @discardableResult
    static func reconcileIfSafe(reason: String) -> Bool {
        if WorkBuddyService.isSwitching {
            Logger.log(.refresh, "[wb-own] skip(\(reason)): iBalance 正在切号")
            return false
        }
        guard let auth = WorkBuddyService.authInfo() else { return false }
        let foreign = WbShareSync.countAliveForeign(uid: auth.uid)
        guard foreign > 0 else { return false }        // 归属一致，什么都不用做

        guard workBuddyIdle() else {
            // 运行中不动库：等客户端退出（有退出监听）或下一轮再看
            Logger.log(.refresh, "[wb-own] skip(\(reason)): WorkBuddy 正在运行，等它退出后再补 \(foreign) 条")
            return false
        }

        lock.lock()
        if repairing { lock.unlock(); return false }
        repairing = true
        lock.unlock()
        defer { lock.lock(); repairing = false; lock.unlock() }

        let t0 = Date()
        let report = WbShareSync.perform(targetUid: auth.uid, nicknameByUid: [:])
        if let err = report.error {
            Logger.log(.refresh, "[wb-own] FAILED(\(reason)) uid=\(auth.uid.prefix(8)) foreign=\(foreign): \(err)")
            return false
        }
        // 侧栏快照是 per-uid 首帧缓存：不删会先画上一次的旧列表（对话看起来还是"没同步"）
        let snapshot = NSHomeDirectory() + "/.workbuddy/" + auth.uid + "/sidebar-list-snapshot.json"
        if FileManager.default.fileExists(atPath: snapshot) {
            try? FileManager.default.removeItem(atPath: snapshot)
        }
        Logger.log(.refresh, "[wb-own] repaired(\(reason)) uid=\(auth.uid.prefix(8)) sessions=\(report.movedSessions) spaces=\(report.movedSpaces) automations=\(report.movedAutomations) modelSwitches=\(report.movedModelSwitches) memory=\(report.memorySynced) \(ProcessUtil.ms(since: t0))ms")
        return true
    }
}
