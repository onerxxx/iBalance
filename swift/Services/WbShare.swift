// WbShare.swift — iBalance
// WorkBuddy 多账号「同步共享」：把全部历史会话归属到当前登录账号（sessions.user_id 转移），
// 并以最近更新的记忆为基准广播到所有账号的 memory 文件——切到任何账号都能看到同一份
// 对话历史（可续聊）与记忆。
// (2026-09-01, 由「聚合查看」方案改写为「同步共享」方案)
//
// ─── 数据事实（2026-09-01 实测 / 2026-09-03 补充）─────────────────────────────
// - workbuddy.db sessions.user_id 是会话归属的唯一键；jsonl 正文路径
//   projects/{cwd编码}/{sessionId}.jsonl 与 artifact-index 均不含 uid
//   → 只转移 user_id，目标账号即可在会话列表看到并直接续聊
// - **spaces.user_id 是项目分组的归属键**（2026-11-11 `0020_create_spaces` 引入）：
//   WB 客户端 `SpaceRepositoryImpl` 全部查询都带 `spaces.user_id = 当前uid`，全局搜索还硬性
//   要求 `sp.user_id = s.user_id` ⇒ 只搬 sessions 会让目标账号一个项目分组都拿不到，
//   表现为「项目分组的对话全部不同步，只剩零散的未归组单对话」（2026-12-06 根因 + 修复）。
// - **automations.owner_user_id 是定时任务的归属键**：客户端列表就是
//   `FROM automations WHERE owner_user_id = ?` ⇒ 与 spaces 同型，切号后整块消失。
//   `owner_status` 不参与列表过滤，不用动。
// - **session_model_switch_events.user_id**：读模型切换历史要 `session_id = ? AND user_id = ?`
//   双匹配 ⇒ 会话搬走了它不搬，续聊时读不到切换记录。跟着 sessions 一起搬。
// - 未删除口径与客户端一致 = `(deleted_at IS NULL OR deleted_at < 0)`；spaces 用 -1，
//   原先只判 `IS NULL` 会漏掉 cloud 会话与全部分组。
// - 记忆按 memory/{uid}_memory.md 分账号，三份为同构文档（~90% 重复）
//   → 合并拼接无意义，以 mtime 最新为基准广播到各账号文件
// - 根目录 SOUL.md / IDENTITY.md / USER.md / MEMORY.md 是全局单份（所有账号共用
//   同一路径，db 无按账号副本）→ 无需广播，但客户端云端同步可能覆盖 → 备份留档可回滚
// - workspaces 表无 user_id（全局共享，无需处理）；automations 有 user_id 但 v1 不动
//
// ⚠️ 风险与约束
// - 必须先杀 WorkBuddy 再写库：WAL 并发写会 BUSY，且客户端内存态可能覆盖本地修改
//   （杀/等/强杀复用 ProcessUtil.killMainProcesses，与账号切换同款）
// - 转移不可从 db 反推：执行前把 (id, 旧 user_id) 明细导出到
//   ~/Library/Application Support/com.local.ibalance/wb_share_backup.json 留回滚依据
// - 记忆广播前把各账号原文件备份为 {uid}_memory.md.pre-share（保留首次，不覆盖）
// - 广播目标补齐：目标账号还没有 {uid}_memory.md 时也纳入（新账号切过去同样看到共享记忆）
// - 只写四张表的归属列（sessions.user_id / spaces.user_id / automations.owner_user_id /
//   session_model_switch_events.user_id）+ memory 文件 + 根目录 MD 备份，不碰其他表/目录
//   （WorkBuddy 升级零耦合）

import Cocoa
import SQLite3

/// Swift 的 SQLite3 module 不暴露 SQLITE_TRANSIENT 宏，自行构造等价 destructor
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - 同步核心

enum WbShareSync {

    struct Preview {
        let totalSessions: Int       // 未删除会话总数
        let toMove: Int              // 将从其他账号转入的会话条数
        let totalSpaces: Int         // 未删除项目分组（spaces）总数
        let toMoveSpaces: Int        // 将从其他账号转入的项目分组数
        let totalAutomations: Int    // 未删除定时任务总数
        let toMoveAutomations: Int   // 将从其他账号转入的定时任务数
        let memoryCount: Int         // 账号记忆文件数
        let memoryBaseNickname: String?  // mtime 最新的记忆归属账号（nil = 无记忆文件）
    }

    /// 根目录个性化 MD（全局单份，切号/云端同步覆盖前留档用）
    static let personaFiles = ["SOUL.md", "IDENTITY.md", "USER.md", "MEMORY.md"]

    struct Report {
        var movedSessions = 0
        var movedSpaces = 0
        var movedAutomations = 0
        var movedModelSwitches = 0
        /// 搬移后清掉的孤儿 space_id 引用（会话在、空间归别的账号/已删 → 客户端 JOIN 过滤后对话不可见）
        var orphanSpacesCleared = 0
        /// 搬移后仍归属其他账号的未删除会话数（并发写入才会 > 0，> 0 即报错）
        var remainingOtherUidSessions = 0
        var memorySynced = 0
        var personaBackedUp = 0
        var memoryBaseNickname: String?
        var backupPath: String?
        /// 非 nil = 本次**没有**完成搬移（不是「本来就没有」）：调用方必须据此提示并允许重试
        var error: String?
    }

    static var home: String { NSHomeDirectory() + "/.workbuddy" }
    static var dbPath: String { home + "/workbuddy.db" }

    /// 同步备份文件（id → 原 user_id 明细）
    static var backupPath: String {
        NSHomeDirectory() + "/Library/Application Support/com.local.ibalance/wb_share_backup.json"
    }

    /// 备份文件是否存在（回滚按钮可用性判断）
    static var hasBackup: Bool { FileManager.default.fileExists(atPath: backupPath) }

    /// 备份时间（弹窗展示「回滚到何时」），nil = 无备份
    static var backupDate: String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: backupPath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let date = obj["date"] as? String else { return nil }
        return date
    }

    private static func openDb(flags: Int32) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 2000)
        return db
    }

    // MARK: 预览（只读，弹窗确认前调用）

    /// 「未删除」口径 —— 与 WB 客户端 `spaceActiveDeletedAt()` / `ya` 完全一致。
    /// 2026-12-06 修正：原来只判 `deleted_at IS NULL`，漏掉 cloud 会话（`deleted_at = -1`）
    /// 与 **spaces（同样用 -1 表示未删除）**；spaces 侧栏按 `deleted_at < 0` 判定，
    /// 搬的时候必须同一口径，否则一条都搬不动。
    private static let aliveSQL = "(deleted_at IS NULL OR deleted_at < 0)"

    /// 归属列名（表内常量，无注入面）：sessions / spaces / session_model_switch_events 用
    /// `user_id`，automations 用 `owner_user_id`。
    private static let defaultOwnerColumn = "user_id"
    /// 无删除标记的 append-only 表（session_model_switch_events 没有 deleted_at 列）
    /// 传这个 —— 否则 aliveSQL 会让 prepare 失败、一条都搬不动。
    private static let noAliveFilter = ""

    /// 统计某表未删除行数 / 其中不属 targetUid 的行数
    private static func countAlive(db: OpaquePointer, table: String, targetUid: String,
                                   ownerColumn: String = defaultOwnerColumn,
                                   filter: String = aliveSQL) -> (total: Int, toMove: Int) {
        var stmt: OpaquePointer?
        let cond = filter.isEmpty ? "" : " AND \(filter)"
        let sql = """
            SELECT count(*), sum(CASE WHEN \(ownerColumn) != ?1 THEN 1 ELSE 0 END)
            FROM \(table) WHERE 1=1\(cond)
            """
        guard prepare(db: db, sql: sql, stmt: &stmt, table: table) else { return (0, 0) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, targetUid, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, 0) }
        return (Int(sqlite3_column_int64(stmt, 0)), Int(sqlite3_column_int64(stmt, 1)))
    }

    /// 读出某表未删除且不属 targetUid 的 (id, 归属) 明细（备份 / 回滚依据）
    private static func collectIds(db: OpaquePointer, table: String, targetUid: String,
                                   ownerColumn: String = defaultOwnerColumn,
                                   filter: String = aliveSQL) -> [(id: String, uid: String)] {
        var stmt: OpaquePointer?
        let cond = filter.isEmpty ? "" : " AND \(filter)"
        let sql = "SELECT id, \(ownerColumn) FROM \(table) WHERE \(ownerColumn) != ?1\(cond)"
        guard prepare(db: db, sql: sql, stmt: &stmt, table: table) else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, targetUid, -1, SQLITE_TRANSIENT)
        var out: [(id: String, uid: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let uid = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            out.append((id, uid))
        }
        return out
    }

    /// 把某表未删除且不属 targetUid 的行全部改归 targetUid，返回改动行数
    @discardableResult
    private static func moveUserId(db: OpaquePointer, table: String, targetUid: String,
                                   ownerColumn: String = defaultOwnerColumn,
                                   filter: String = aliveSQL) -> Int {
        var upd: OpaquePointer?
        let cond = filter.isEmpty ? "" : " AND \(filter)"
        let sql = "UPDATE \(table) SET \(ownerColumn) = ?1 WHERE \(ownerColumn) != ?1\(cond)"
        guard prepare(db: db, sql: sql, stmt: &upd, table: table) else { return 0 }
        defer { sqlite3_finalize(upd) }
        sqlite3_bind_text(upd, 1, targetUid, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(upd) == SQLITE_DONE else { return 0 }
        return Int(sqlite3_changes(db))
    }

    /// prepare 包装：失败一律落日志（表/列不存在、上游 schema 又变了都能从日志看出来），
    /// 绝不让「搬不动」伪装成「本来就没有」—— 2026-12-06 就是靠这条发现
    /// session_model_switch_events 没有 deleted_at 列的。
    private static func prepare(db: OpaquePointer, sql: String, stmt: inout OpaquePointer?,
                                table: String) -> Bool {
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK { return true }
        let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
        Logger.log(.switchAccount, "[wb-share] prepare FAILED table=\(table): \(msg)")
        return false
    }

    /// 按备份明细逐条还原某表的归属列（按 id 精确 UPDATE），返回还原条数
    @discardableResult
    private static func restoreUserIds(db: OpaquePointer, table: String,
                                      rows: [[String: String]],
                                      ownerColumn: String = defaultOwnerColumn) -> Int {
        guard !rows.isEmpty else { return 0 }
        var upd: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE \(table) SET \(ownerColumn) = ?1 WHERE id = ?2",
                                 -1, &upd, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(upd) }
        var n = 0
        for row in rows {
            guard let id = row["id"], let uid = row["user_id"] else { continue }
            sqlite3_reset(upd)
            sqlite3_bind_text(upd, 1, uid, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(upd, 2, id, -1, SQLITE_TRANSIENT)
            if sqlite3_step(upd) == SQLITE_DONE { n += 1 }
        }
        return n
    }

    static func preview(targetUid: String, nicknameByUid: [String: String]) -> Preview {
        var total = 0, toMove = 0, totalSpaces = 0, toMoveSpaces = 0
        var totalAutomations = 0, toMoveAutomations = 0
        if let db = openDb(flags: SQLITE_OPEN_READONLY) {
            defer { sqlite3_close(db) }
            (total, toMove) = countAlive(db: db, table: "sessions", targetUid: targetUid)
            (totalSpaces, toMoveSpaces) = countAlive(db: db, table: "spaces", targetUid: targetUid)
            (totalAutomations, toMoveAutomations) = countAlive(db: db, table: "automations",
                                                               targetUid: targetUid,
                                                               ownerColumn: "owner_user_id")
        }
        let memFiles = accountMemoryFiles()
        let base = memFiles.max(by: { $0.value.mtime < $1.value.mtime })
        let baseNick = base.flatMap { nicknameByUid[$0.key] ?? String($0.key.prefix(6)) }
        return Preview(totalSessions: total, toMove: toMove,
                       totalSpaces: totalSpaces, toMoveSpaces: toMoveSpaces,
                       totalAutomations: totalAutomations, toMoveAutomations: toMoveAutomations,
                       memoryCount: memFiles.count, memoryBaseNickname: baseNick)
    }

    // MARK: 执行（调用前必须已杀 WorkBuddy）

    /// 只读统计：未删除、`transport='local'`、归属**不是** uid 的会话数。
    /// 用来检测「在 WorkBuddy 客户端里切号」——那种切号只换 auth、不搬 sessions.user_id，
    /// 新账号的列表里就看不到这些对话。返回 0 = 一致或读取失败。
    static func countAliveForeign(uid: String) -> Int {
        guard let db = openDb(flags: SQLITE_OPEN_READONLY) else { return 0 }
        defer { sqlite3_close(db) }
        let localOnly = hasColumn(db: db, table: "sessions", column: "transport") ? " AND transport = 'local'" : ""
        return max(0, countOtherAlive(db: db, table: "sessions", targetUid: uid, extra: localOnly))
    }

    /// 表是否有某列（5.x 各版本 schema 增列节奏不同，缺列必须整段跳过而不是让 SQL 报错）
    private static func hasColumn(db: OpaquePointer, table: String, column: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM pragma_table_info('\(table)') WHERE name = ?1",
                                 -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, column, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// `PRAGMA data_version`：**只反映其他连接**对库的修改（同连接自己的写入不涨）。
    /// 事务前后对比即可判断「切号期间 WorkBuddy（或其子进程）是否又写了库」——
    /// 与 cockpit-tools `remap_with_sqlite_snapshot` 的校验同口径。
    private static func dataVersion(_ db: OpaquePointer) -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &stmt, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return sqlite3_column_int64(stmt, 0)
    }

    /// 搬移后复核：未删除且仍属其他账号的会话数（0 = 全部落到目标账号）
    private static func countOtherAlive(db: OpaquePointer, table: String, targetUid: String,
                                        ownerColumn: String = defaultOwnerColumn,
                                        extra: String) -> Int {
        let sql = "SELECT count(*) FROM \(table) WHERE \(ownerColumn) != ?1 AND \(aliveSQL)\(extra)"
        var stmt: OpaquePointer?
        guard prepare(db: db, sql: sql, stmt: &stmt, table: table) else { return -1 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, targetUid, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static func rollbackTxn(_ db: OpaquePointer) {
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
    }

    /// 转移全部未删除会话归属到 targetUid，并把最新记忆广播到所有账号文件。
    /// ⚠️ 任何一步没做成都会写 `report.error` 并**不继续**——历史上这里是静默跳过，
    ///    表现为「切号成功、对话没同步」（2026-12-14 修）。
    static func perform(targetUid: String, nicknameByUid: [String: String]) -> Report {
        var report = Report()
        guard let db = openDb(flags: SQLITE_OPEN_READWRITE) else {
            report.error = "无法打开 workbuddy.db（\(dbPath)）"
            return report
        }
        defer { sqlite3_close(db) }

        // 官方 5.x 的会话列表按 `JOIN spaces sp ON sp.id = s.space_id AND sp.user_id = s.user_id`
        // 过滤，且按 transport 分派（cloud 行是服务端缓存，归属由服务端决定）：
        //   · 只搬 `transport = 'local'`，搬 cloud 行既无效又会让本地与服务端身份打架；
        //   · 缺 transport 列的老库不加这个条件（整表都是本地会话）。
        let localOnly = hasColumn(db: db, table: "sessions", column: "transport")
            ? " AND transport = 'local'" : ""

        // 1. 导出 (id, 旧归属) 备份 → 回滚依据（写 iBalance 自己的目录，不污染 ~/.workbuddy）
        let rows = collectIds(db: db, table: "sessions", targetUid: targetUid,
                              filter: aliveSQL + localOnly)
        let spaceRows = collectIds(db: db, table: "spaces", targetUid: targetUid)
        let automationRows = collectIds(db: db, table: "automations", targetUid: targetUid,
                                        ownerColumn: "owner_user_id")
        let modelSwitchRows = collectIds(db: db, table: "session_model_switch_events",
                                         targetUid: targetUid, filter: noAliveFilter)
        let willMove = !rows.isEmpty || !spaceRows.isEmpty || !automationRows.isEmpty || !modelSwitchRows.isEmpty
        if willMove, let data = try? JSONSerialization.data(withJSONObject: [
            "date": ISO8601DateFormatter().string(from: Date()),
            "targetUid": targetUid,
            "rows": rows.map { ["id": $0.id, "user_id": $0.uid] },
            "spaces": spaceRows.map { ["id": $0.id, "user_id": $0.uid] },
            "automations": automationRows.map { ["id": $0.id, "user_id": $0.uid] },
            "modelSwitches": modelSwitchRows.map { ["id": $0.id, "user_id": $0.uid] },
        ]) {
            let dir = NSHomeDirectory() + "/Library/Application Support/com.local.ibalance"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let path = dir + "/wb_share_backup.json"
            try? data.write(to: URL(fileURLWithPath: path))
            report.backupPath = path
        }

        // 2. 四张表的归属列一起改（单事务原子提交）。WB 客户端对每一张都按归属列硬过滤，
        //    少搬任何一张都会让切号后的账号缺一块：
        //    ⚠️ spaces（2026-11-11 `0020_create_spaces` 引入的「项目分组」）：`SpaceRepositoryImpl`
        //       全部查询都带 `spaces.user_id = 当前uid`，全局搜索还硬性要求 `sp.user_id = s.user_id`
        //       ⇒ 只搬 sessions 会让目标账号一个项目分组都拿不到 —— 表现即「项目分组的对话全部
        //       不同步，只剩零散的未归组单对话」（2026-12-06 根因）。
        //    ⚠️ automations：客户端列表就是 `FROM automations WHERE owner_user_id = ?`
        //       ⇒ 切号后定时任务整块消失（与 spaces 同型）。`owner_status` 不参与过滤，不用动。
        //    ⚠️ session_model_switch_events：读历史要 `session_id = ? AND user_id = ?` 双匹配
        //       ⇒ 会话搬走了它不搬，续聊时模型切换记录读不到。
        let v0 = dataVersion(db)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            report.error = "无法获取会话库写锁（\(msg)），WorkBuddy 可能仍在写入，本次未搬移会话"
            Logger.log(.switchAccount, "[wb-share] BEGIN IMMEDIATE FAILED: \(msg)")
            return report
        }
        guard dataVersion(db) == v0 else {
            rollbackTxn(db)
            report.error = "会话库在切号期间被 WorkBuddy 写入（data_version 变化），本次未搬移会话，请重试"
            Logger.log(.switchAccount, "[wb-share] aborted: data_version changed \(v0) → \(dataVersion(db))")
            return report
        }
        report.movedSessions = moveUserId(db: db, table: "sessions", targetUid: targetUid,
                                          filter: aliveSQL + localOnly)
        report.movedSpaces = moveUserId(db: db, table: "spaces", targetUid: targetUid)
        report.movedAutomations = moveUserId(db: db, table: "automations", targetUid: targetUid,
                                             ownerColumn: "owner_user_id")
        report.movedModelSwitches = moveUserId(db: db, table: "session_model_switch_events",
                                               targetUid: targetUid, filter: noAliveFilter)
        // 孤儿 space_id：会话已搬、space 仍属别的账号或被删 → 客户端 JOIN 过滤后「空间在、对话没了」。
        // 只清刚搬来这批，置 NULL 按「未归组会话」显示；`'-1'` 是官方的「无空间」哨兵值，保留。
        if hasColumn(db: db, table: "sessions", column: "space_id") {
            var upd: OpaquePointer?
            let sql = """
                UPDATE sessions SET space_id = NULL
                WHERE user_id = ?1 AND \(aliveSQL)\(localOnly)
                  AND space_id IS NOT NULL AND space_id != '-1'
                  AND NOT EXISTS (SELECT 1 FROM spaces sp WHERE sp.id = sessions.space_id AND sp.user_id = ?1)
                """
            if sqlite3_prepare_v2(db, sql, -1, &upd, nil) == SQLITE_OK {
                sqlite3_bind_text(upd, 1, targetUid, -1, SQLITE_TRANSIENT)
                if sqlite3_step(upd) == SQLITE_DONE { report.orphanSpacesCleared = Int(sqlite3_changes(db)) }
                sqlite3_finalize(upd)
            } else {
                Logger.log(.switchAccount, "[wb-share] orphan space cleanup prepare FAILED: \(sqlite3_errmsg(db).map { String(cString: $0) } ?? "")")
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            rollbackTxn(db)
            report.error = "提交会话库事务失败（\(msg)），本次未搬移会话"
            Logger.log(.switchAccount, "[wb-share] COMMIT FAILED: \(msg)")
            return report
        }
        Logger.log(.switchAccount, "[wb-share] moved: sessions=\(report.movedSessions) spaces=\(report.movedSpaces) automations=\(report.movedAutomations) modelSwitches=\(report.movedModelSwitches) orphanSpaces=\(report.orphanSpacesCleared) → uid=\(targetUid)")

        // 2.5 复核：搬完仍有别人的未删除会话 = 期间被并发写入（或被客户端回写），必须报错
        report.remainingOtherUidSessions = countOtherAlive(db: db, table: "sessions",
                                                          targetUid: targetUid, extra: localOnly)
        if report.remainingOtherUidSessions > 0 {
            report.error = "搬移后仍有 \(report.remainingOtherUidSessions) 条会话归属其他账号（会话库被并发写入），请重试"
            Logger.log(.switchAccount, "[wb-share] verify FAILED: \(report.remainingOtherUidSessions) sessions still foreign")
            return report
        }

        // 3. 记忆广播：mtime 最新为基准，写入其余账号文件（原文件备份 .pre-share，保留首次）
        var memFiles = accountMemoryFiles()
        // 目标账号还没有记忆文件（新登录账号）时也纳入广播，切过去同样能看到共享记忆
        if !memFiles.isEmpty, memFiles[targetUid] == nil {
            let url = URL(fileURLWithPath: home + "/memory/\(targetUid)_memory.md")
            memFiles[targetUid] = (url, "", .distantPast)
            Logger.log(.switchAccount, "[wb-share] target uid has no memory file, will create: \(targetUid)")
        }
        if let base = memFiles.max(by: { $0.value.mtime < $1.value.mtime }) {
            let baseContent = base.value.content
            report.memoryBaseNickname = nicknameByUid[base.key] ?? String(base.key.prefix(6))
            for (uid, info) in memFiles where uid != base.key {
                let path = info.url.path
                let bak = path + ".pre-share"
                if FileManager.default.fileExists(atPath: path), !FileManager.default.fileExists(atPath: bak) {
                    try? FileManager.default.copyItem(atPath: path, toPath: bak)
                }
                if (try? baseContent.write(toFile: path, atomically: true, encoding: .utf8)) != nil {
                    report.memorySynced += 1
                } else {
                    Logger.log(.switchAccount, "[wb-share] memory write FAILED: \(path)")
                }
            }
            Logger.log(.switchAccount, "[wb-share] memory base=\(base.key) synced=\(report.memorySynced) files")
        }

        // 4. 根目录个性化 MD 备份保护：SOUL/IDENTITY/USER/MEMORY 全局单份，
        //    客户端云端同步或账号切换可能覆盖 → 留档 .pre-share（保留首次，不覆盖）
        let fm = FileManager.default
        for name in personaFiles {
            let p = home + "/" + name
            let bak = p + ".pre-share"
            guard fm.fileExists(atPath: p), !fm.fileExists(atPath: bak) else { continue }
            if (try? fm.copyItem(atPath: p, toPath: bak)) != nil {
                report.personaBackedUp += 1
            }
        }
        if report.personaBackedUp > 0 {
            Logger.log(.switchAccount, "[wb-share] persona files backed up: \(report.personaBackedUp)")
        }
        return report
    }

    // MARK: 回滚（调用前必须已杀 WorkBuddy）

    struct RollbackReport {
        var restoredSessions = 0
        var restoredSpaces = 0
        var restoredAutomations = 0
        var restoredModelSwitches = 0
        var restoredMemories = 0
        var error: String?
    }

    /// 按最近一次同步的备份恢复：会话 / 项目分组 / 定时任务 / 模型切换记录归属逐条还原
    /// （按 id 精确 UPDATE），记忆从 .pre-share 拷回（备份文件保留，回滚可重复执行）。
    /// 注意：同步之后新建的行不在备份明细里，归属保持现状（合理——它们本来就属于当前账号）。
    static func rollback() -> RollbackReport {
        var report = RollbackReport()
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: backupPath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["rows"] as? [[String: String]] else {
            report.error = "备份文件缺失或损坏（\(backupPath)）"
            return report
        }
        guard let db = openDb(flags: SQLITE_OPEN_READWRITE) else {
            report.error = "无法打开 workbuddy.db"
            return report
        }
        defer { sqlite3_close(db) }

        // 1. 四张表的归属逐条还原（单事务）。
        //    `spaces` / `automations` / `modelSwitches` 明细自 2026-12-06 起才写进备份；
        //    老备份没有这些键 → 如实还原 0 条（老备份本来就没搬过它们，现状即原状）。
        let spaceRows = obj["spaces"] as? [[String: String]] ?? []
        let automationRows = obj["automations"] as? [[String: String]] ?? []
        let modelSwitchRows = obj["modelSwitches"] as? [[String: String]] ?? []
        if sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK {
            report.restoredSessions = restoreUserIds(db: db, table: "sessions", rows: rows)
            report.restoredSpaces = restoreUserIds(db: db, table: "spaces", rows: spaceRows)
            report.restoredAutomations = restoreUserIds(db: db, table: "automations", rows: automationRows,
                                                        ownerColumn: "owner_user_id")
            report.restoredModelSwitches = restoreUserIds(db: db, table: "session_model_switch_events",
                                                          rows: modelSwitchRows)
            sqlite3_exec(db, "COMMIT", nil, nil, nil)
        }
        Logger.log(.switchAccount, "[wb-share] rollback restored: sessions=\(report.restoredSessions) spaces=\(report.restoredSpaces) automations=\(report.restoredAutomations) modelSwitches=\(report.restoredModelSwitches)")

        // 2. 记忆从 .pre-share 拷回（copy 而非 move：备份保留，回滚幂等）
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: home + "/memory"),
                                                   includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasSuffix(".pre-share") {
                let target = URL(fileURLWithPath: String(f.path.dropLast(".pre-share".count)))
                // 目标已存在先删（copyItem 不覆盖），copy 而非 move：备份保留，回滚幂等
                if fm.fileExists(atPath: target.path) {
                    try? fm.removeItem(at: target)
                }
                if (try? fm.copyItem(at: f, to: target)) != nil {
                    report.restoredMemories += 1
                } else {
                    report.error = report.error ?? "记忆恢复失败：\(target.lastPathComponent)"
                }
            }
        }
        // 3. 根目录个性化 MD 从 .pre-share 拷回（同上：备份保留，回滚幂等）
        for name in personaFiles {
            let f = URL(fileURLWithPath: home + "/" + name + ".pre-share")
            guard fm.fileExists(atPath: f.path) else { continue }
            let target = URL(fileURLWithPath: home + "/" + name)
            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: target)
            }
            if (try? fm.copyItem(at: f, to: target)) != nil {
                report.restoredMemories += 1
            } else {
                report.error = report.error ?? "个性化文件恢复失败：\(name)"
            }
        }
        Logger.log(.switchAccount, "[wb-share] rollback memories restored: \(report.restoredMemories)")
        return report
    }

    // MARK: 记忆文件枚举

    private static func accountMemoryFiles() -> [String: (url: URL, content: String, mtime: Date)] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: home + "/memory"),
                                                      includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return [:]
        }
        var result: [String: (URL, String, Date)] = [:]
        for f in files {
            let name = f.lastPathComponent
            guard name.hasSuffix("_memory.md") else { continue }  // 跳过 .bak / .pre-share
            guard let content = try? String(contentsOf: f, encoding: .utf8) else { continue }
            let uid = String(name.dropLast("_memory.md".count))
            let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            result[uid] = (f, content, mtime)
        }
        return result
    }
}

// MARK: - 弹窗与编排

@MainActor
extension AppDelegate {

    /// 同步共享：确认弹窗 → 杀 WorkBuddy → 转移会话归属 + 广播记忆 → 重启 WorkBuddy → 结果弹窗。
    /// 入口：设置窗口（原面板操作卡片「同步共享」磁贴 2026-09-13 随操作板块退场）。
    /// 整段必须包在 keepPanelAliveDuring 内（含首个确认弹窗）：否则 .transient popover 会把
    /// 「与弹窗的交互」判为点击面板外 → popoverDidClose 里 NSApp.hide 连弹窗一起隐藏
    /// （表现即「弹窗一出现就消失」，与 API Key 等弹窗同一坑，见 main.swift 注释）。
    @objc func onShareWbHistory() {
        keepPanelAliveDuring {
            // 当前登录账号（auth 文件实时读；无登录则提示后返回）
            guard let auth = WorkBuddyService.authInfo() else {
                let warn = DialogShell()
                warn.addIcon(makeWbBrandIcon())
                warn.addTitle("同步共享")
                warn.addInfo("未检测到 WorkBuddy 登录信息（workbuddy-desktop.info 不存在或无效），请先登录任一账号。")
                warn.addButton("好")
                _ = warn.present()
                return
            }
            let nickByUid: [String: String] = {
                var m: [String: String] = [:]
                for a in wbCheckinAccounts() where !a.nickname.isEmpty { m[a.uid] = a.nickname }
                if m[auth.uid] == nil { m[auth.uid] = auth.nickname }
                return m
            }()
            let pv = WbShareSync.preview(targetUid: auth.uid, nicknameByUid: nickByUid)

            // 确认弹窗：执行同步（默认）/ 回滚 / 取消
            let shell = DialogShell()
            shell.addIcon(makeWbBrandIcon())
            shell.addTitle("同步共享")
            var info = "将全部历史会话、项目分组、定时任务与记忆同步给当前登录账号「\(auth.nickname)」。\n"
            info += "共 \(pv.totalSessions) 条会话（\(pv.toMove) 条将从其他账号转入）、"
            info += "\(pv.totalSpaces) 个项目分组（\(pv.toMoveSpaces) 个将从其他账号转入）、"
            info += "\(pv.totalAutomations) 个定时任务（\(pv.toMoveAutomations) 个将从其他账号转入），"
            if let base = pv.memoryBaseNickname {
                info += "\(pv.memoryCount) 份账号记忆以最近更新的「\(base)」为基准同步。"
            } else {
                info += "未找到账号记忆文件。"
            }
            info += "\n执行时会退出并重启 WorkBuddy；会话正文与记忆内容不受影响，原归属已备份可回滚。"
            if let date = WbShareSync.backupDate {
                info += "\n（已有备份：\(date.prefix(16).replacingOccurrences(of: "T", with: " "))，可用「回滚」还原）"
            }
            shell.addInfo(info)
            // 注意：DialogShell.present() 返回按钮索引（0/1/2，Esc/关闭 = -1），不是 ModalResponse
            let idxSync = shell.addButton("执行同步")
            let idxRollback = shell.addButton("回滚")
            _ = shell.addButton("取消")
            let choice = shell.present()
            if choice != idxSync && choice != idxRollback { return }  // 取消 / Esc / 关闭：什么都不做

            // 执行：杀 → 同步/回滚 → （若原本在运行）重启
            let wasRunning = !ProcessUtil.mainPids(bundleId: "com.tencent.workbuddy.mac").isEmpty
            ProcessUtil.killMainProcesses(bundleId: "com.tencent.workbuddy.mac", label: "WorkBuddy")
            let t0 = Date()

            // 结果弹窗（回滚分支）
            if choice == idxRollback {
                let rb = WbShareSync.rollback()
                Logger.log(.switchAccount, "[wb-share] rollback done in \(ProcessUtil.ms(since: t0))ms")
                if wasRunning { WorkBuddyService.restartWorkBuddy() }
                let done = DialogShell()
                done.addIcon(makeWbBrandIcon())
                done.addTitle("同步共享 · 回滚")
                if let err = rb.error {
                    done.addInfo("回滚失败：\(err)")
                } else {
                    var msg = "已按最近一次同步前的备份还原：\(rb.restoredSessions) 条会话、"
                    msg += "\(rb.restoredSpaces) 个项目分组、\(rb.restoredAutomations) 个定时任务回到原账号归属，"
                    msg += "\(rb.restoredMemories) 份记忆/个性化文件恢复原内容。\n"
                    msg += wasRunning ? "WorkBuddy 正在重启。" : "WorkBuddy 未在运行，下次启动即生效。"
                    msg += "\n注意：用 iBalance 切号时会自动重新执行同步；但在 WB 桌面端里手动切号不会搬移。"
                    done.addInfo(msg)
                }
                done.addButton("好")
                _ = done.present()
                return
            }

            // 同步分支
            let report = WbShareSync.perform(targetUid: auth.uid, nicknameByUid: nickByUid)
            Logger.log(.switchAccount, "[wb-share] perform done in \(ProcessUtil.ms(since: t0))ms")
            if wasRunning { WorkBuddyService.restartWorkBuddy() }

            // 结果弹窗
            let done = DialogShell()
            done.addIcon(makeWbBrandIcon())
            done.addTitle("同步共享")
            if let err = report.error {
                done.addInfo("同步失败：\(err)（WorkBuddy 数据未被改动）")
            } else {
                var msg = "已将 \(report.movedSessions) 条会话、\(report.movedSpaces) 个项目分组、"
                msg += "\(report.movedAutomations) 个定时任务归属到「\(auth.nickname)」。\n"
                if let base = report.memoryBaseNickname, report.memorySynced > 0 {
                    msg += "记忆已按「\(base)」（最近更新）同步到 \(report.memorySynced) 个账号文件。"
                }
                if report.personaBackedUp > 0 {
                    if report.memorySynced > 0 { msg += "\n" }
                    msg += "个性化文件（SOUL/IDENTITY/USER/MEMORY）已留档可回滚。"
                }
                if wasRunning { msg += "\nWorkBuddy 正在重启。" } else { msg += "\nWorkBuddy 未在运行，下次启动即生效。" }
                done.addInfo(msg)
            }
            done.addButton("好")
            _ = done.present()
        }
    }

    // MARK: - 工作区重绑（目录改名/移动后的会话历史）

    /// 重绑工作区：把旧路径编码目录下的会话历史复制到新路径编码目录，并更新 `sessions.cwd`。
    /// 对齐 cockpit `workbuddy_workspace_rebind.rs`（changelog #2426）：
    /// 官方按 `projects/<cwd编码>/<sessionId>.jsonl` 存正文、`sessions.cwd` 做索引，
    /// 目录一改名两者都对不上 ⇒ 列表里整个项目的对话消失，重启也不会自愈。
    /// 入口：状态栏菜单「重绑 WorkBuddy 工作区…」。
    @objc func onRebindWbWorkspace() {
        keepPanelAliveDuring {
            guard let old = promptWorkspacePath(title: "重绑 WorkBuddy 工作区",
                                                info: "旧的工作区目录（会话历史现在记在这个路径下）：",
                                                prefill: "") else { return }
            let count = WbWorkspaceRebind.sessionCount(oldCwd: old)
            guard count > 0 else {
                let warn = DialogShell()
                warn.addIcon(makeWbBrandIcon())
                warn.addTitle("没有需要重绑的会话")
                warn.addInfo("「\(old)」下没有未删除的 WorkBuddy 会话（`sessions.cwd` 没有等于它的行）。\n路径要与 WorkBuddy 记的一致，建议从会话标题右键或项目里复制。")
                warn.addButton("好")
                _ = warn.present()
                return
            }
            guard let new = promptWorkspacePath(title: "重绑 WorkBuddy 工作区",
                                                info: "「\(old)」下共 \(count) 条会话。\n新的工作区目录（历史要迁到的路径）：",
                                                prefill: old), new != old else { return }

            let shell = DialogShell()
            shell.addIcon(makeWbBrandIcon())
            shell.addTitle("重绑工作区")
            shell.addInfo("把 \(count) 条会话的历史文件从\n「\(old)」\n复制到\n「\(new)」，并更新 WorkBuddy 会话索引。\n\n原文件保留（可回滚）；目标已存在且内容不同会停止、不覆盖。执行时会退出并重启 WorkBuddy。")
            let idxOK = shell.addButton("执行重绑")
            _ = shell.addButton("取消")
            guard shell.present() == idxOK else { return }

            let wasRunning = !ProcessUtil.mainPids(bundleId: "com.tencent.workbuddy.mac").isEmpty
            let done = DialogShell()
            done.addIcon(makeWbBrandIcon())
            done.addTitle("重绑工作区")

            DispatchQueue.global(qos: .userInitiated).async {
                guard WorkBuddyService.stopForMaintenance() else {
                    DispatchQueue.main.async {
                        done.addInfo("WorkBuddy 没能完全退出（仍有进程存活），本次未改动任何文件与会话索引。")
                        done.addButton("好")
                        _ = done.present()
                    }
                    return
                }
                let report = WbWorkspaceRebind.perform(oldCwd: old, newCwd: new)
                if wasRunning { WorkBuddyService.restartWorkBuddy() }
                DispatchQueue.main.async {
                    if let err = report.error {
                        done.addInfo("重绑失败：\(err)\n\n已完成的部分是**复制**，原历史未删；会话索引 \(report.sessions) 条未全部更新。")
                    } else if report.sessions == 0 {
                        done.addInfo("没有需要重绑的会话。")
                    } else {
                        var msg = "已重绑 \(report.sessions) 条会话：复制 \(report.copiedFiles) 个历史文件"
                        msg += report.skippedFiles > 0 ? "、跳过 \(report.skippedFiles) 个已存在且一致的文件。" : "。"
                        msg += "\n索引已指向「\(new)」，历史目录 = \(report.destinationKey)。"
                        msg += "\n源目录保留未删，确认无误后可自行清理。"
                        msg += wasRunning ? "\nWorkBuddy 正在重启。" : "\nWorkBuddy 未在运行，下次启动即生效。"
                        done.addInfo(msg)
                    }
                    done.addButton("好")
                    _ = done.present()
                }
            }
        }
    }

    /// 路径输入框（工作区目录用，去空白；空串视为取消）
    private func promptWorkspacePath(title: String, info: String, prefill: String) -> String? {
        let dialog = InputDialog(title: title, info: info, linkText: "",
                                 linkURL: URL(string: "about:blank")!, prefill: prefill,
                                 icon: makeWbBrandIcon())
        guard let text = dialog.present() else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
