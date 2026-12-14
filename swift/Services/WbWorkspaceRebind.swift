// WbWorkspaceRebind.swift — iBalance
// WorkBuddy 工作区目录改名/移动后的「会话重绑」。
// 对齐 cockpit-tools 的 `src-tauri/src/modules/workbuddy_workspace_rebind.rs`
// （changelog #2426「工作区目录改名后，可按实例批量重绑会话，恢复主会话和子会话历史」）。
//
// 数据事实（2026-12-14 实测本机 5.13）：
// - 会话正文按**工作区路径**编码成目录：`~/.workbuddy/projects/<cwd编码>/<sessionId>.jsonl`，
//   编码规则 = 路径里的 `/ \ : -` 一律变 `-`、丢空段；结果 > 255 字节时截前 180 字节 + `-` + djb2 base36。
// - `workbuddy.db` 的 `sessions.cwd` 是唯一指向该目录的索引列（`spaces`/`workspaces` 不含 uid，
//   也不用改）；工作区一改名，cwd 与目录名都对不上 ⇒ 列表里整个项目的对话消失。
// - 重启客户端不会自愈：它按新路径新建目录、老历史永远躺着。
//
// 约束：
// - **只复制、不删除**：源目录原样保留（回滚依据），目标已存在且内容不同则报冲突、不覆盖。
// - 改库前必须让客户端退干净（主进程 + 同 exe 子进程），单事务 + 条数复核。
// - 幂等：重复执行只会跳过（目标已存在且一致），不会重复搬。

import Foundation
import SQLite3

/// Swift 的 SQLite3 module 不暴露 SQLITE_TRANSIENT 宏（与 WbShare.swift 同款本地构造）
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum WbWorkspaceRebind {

    struct Report {
        var sessions = 0
        var copiedFiles = 0
        var skippedFiles = 0
        var destinationKey = ""
        var sources: [String] = []
        var error: String?
    }

    static var projectsRoot: String { NSHomeDirectory() + "/.workbuddy/projects" }
    private static var dbPath: String { NSHomeDirectory() + "/.workbuddy/workbuddy.db" }

    // MARK: - 路径 → 目录名（与官方一致）

    /// 路径分隔符全部换成 `-`，丢掉空段
    static func workspaceBase(_ path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" || $0 == "-" })
            .filter { !$0.isEmpty }
            .joined(separator: "-")
    }

    /// 目录名：≤255 字节直接用；超了 = 前 180 字节（按字符边界）+ `-` + djb2 base36
    static func projectKey(_ base: String) -> String {
        if base.utf8.count <= 255 { return base }
        var hash: UInt32 = 5381
        for byte in base.utf8 { hash = (hash &* 33) ^ UInt32(byte) }
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")
        var digits: [Character] = []
        var value = hash
        repeat {
            digits.append(alphabet[Int(value % 36)])
            value /= 36
        } while value != 0
        return bytePrefix(base, 180) + "-" + String(digits.reversed())
    }

    private static func bytePrefix(_ value: String, _ limit: Int) -> String {
        var data = Data(value.utf8)
        guard data.count > limit else { return value }
        data = Data(data.prefix(limit))
        while !data.isEmpty, String(data: data, encoding: .utf8) == nil { data.removeLast() }
        return String(data: data, encoding: .utf8) ?? value
    }

    /// 旧路径可能已经被改名/移动掉：找**最深的已存在祖先**做 realpath，再拼回余下段。
    /// （macOS 上 `/Volumes/x` 常是指向 `/System/Volumes/Data/Volumes/x` 的软链，
    ///  客户端写历史时用的是 realpath，所以两个 key 都要试。）
    static func canonicalOldPath(_ path: String) -> String? {
        var candidate = URL(fileURLWithPath: path)
        var tail: [String] = []
        while candidate.path != "/" && !candidate.path.isEmpty {
            if FileManager.default.fileExists(atPath: candidate.path) {
                let real = candidate.resolvingSymlinksInPath().path
                return tail.isEmpty ? real : real + "/" + tail.reversed().joined(separator: "/")
            }
            tail.append(candidate.lastPathComponent)
            candidate = candidate.deletingLastPathComponent()
        }
        return nil
    }

    private static func isValidComponent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && value.trimmingCharacters(in: .whitespaces) == value
            && !value.contains("/") && !value.contains("\\") && !value.contains("\0")
            && value != "." && value != ".."
    }

    /// 会话可能落盘的所有成员（正文 / ACP 绑定 / 元数据 / 回滚记录 / quickask / 会话目录）
    private static func members(_ id: String) -> [String] {
        [id, id + ".jsonl", id + ".acp-session.json", id + ".meta.json",
         id + ".file-rollback.ndjson", id + ".quickask"]
    }

    /// ACP 绑定指向的正文文件也要一起搬
    private static func aliasTarget(project: String, id: String) -> String? {
        let path = project + "/" + id + ".acp-session.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let target = obj["acpSessionId"] as? String, isValidComponent(target) else { return nil }
        return target
    }

    // MARK: - 预览（只读）

    /// 旧路径下有多少条未删除会话要重绑
    static func sessionCount(oldCwd: String) -> Int {
        guard let db = openDb(readonly: true) else { return 0 }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM sessions WHERE cwd = ?1 AND deleted_at IS NULL",
                                 -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, oldCwd, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - 执行（调用前必须已让 WorkBuddy 退干净）

    static func perform(oldCwd: String, newCwd: String) -> Report {
        var report = Report()
        let old = oldCwd.trimmingCharacters(in: .whitespaces)
        let new = newCwd.trimmingCharacters(in: .whitespaces)
        guard !old.isEmpty, !new.isEmpty, old != new else {
            report.error = "旧/新路径为空或相同"
            return report
        }
        guard FileManager.default.fileExists(atPath: dbPath) else {
            report.error = "找不到 workbuddy.db（\(dbPath)）"
            return report
        }

        let destKey = projectKey(workspaceBase(new))
        guard isValidComponent(destKey) else {
            report.error = "新路径无法编码成 WorkBuddy 历史目录名"
            return report
        }
        report.destinationKey = destKey
        let destination = projectsRoot + "/" + destKey

        // 源目录候选：旧路径原名 + realpath 名
        var baseKeys: [String] = []
        if let canonical = canonicalOldPath(old) {
            let key = projectKey(workspaceBase(canonical))
            if isValidComponent(key) { baseKeys.append(key) }
        }
        let rawKey = projectKey(workspaceBase(old))
        if isValidComponent(rawKey), !baseKeys.contains(rawKey) { baseKeys.append(rawKey) }
        report.sources = baseKeys

        // 1. 读出要改的会话 id
        guard let db = openDb(readonly: false) else {
            report.error = "无法打开 workbuddy.db"
            return report
        }
        defer { sqlite3_close(db) }
        var ids: [(id: String, hasActivity: Bool)] = []
        do {
            var stmt: OpaquePointer?
            let sql = "SELECT id, last_activity_at FROM sessions WHERE cwd = ?1 AND deleted_at IS NULL ORDER BY id"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                report.error = "读取会话索引失败：\(errmsg(db))"
                return report
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, old, -1, SQLITE_TRANSIENT)
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let cstr = sqlite3_column_text(stmt, 0) else { continue }
                let hasActivity = sqlite3_column_type(stmt, 1) != SQLITE_NULL
                ids.append((String(cString: cstr), hasActivity))
            }
        }
        report.sessions = ids.count
        guard !ids.isEmpty else { return report }   // 没有要搬的，不是错误

        // 2. 逐个会话复制历史（只复制，不删）
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: destination) {
                try fm.createDirectory(atPath: destination, withIntermediateDirectories: true)
            }
            for entry in ids {
                guard isValidComponent(entry.id) else {
                    report.error = "会话 id 非法：\(entry.id)"
                    return report
                }
                var wanted = members(entry.id)
                // 源目录里同一成员可能出现多个候选（原名/realpath 名），逐个找第一个存在的
                if let firstSource = baseKeys.lazy.compactMap({ key -> String? in
                    let dir = projectsRoot + "/" + key
                    return fm.fileExists(atPath: dir + "/" + entry.id + ".jsonl") || fm.fileExists(atPath: dir + "/" + entry.id) ? dir : nil
                }).first, let alias = aliasTarget(project: firstSource, id: entry.id) {
                    wanted.append(alias + ".jsonl")
                }
                for member in wanted {
                    guard let source = baseKeys.lazy.map({ projectsRoot + "/" + $0 + "/" + member })
                        .first(where: { fm.fileExists(atPath: $0) }) else { continue }
                    let target = destination + "/" + member
                    if fm.fileExists(atPath: target) {
                        if fm.contentsEqual(atPath: source, andPath: target) {
                            report.skippedFiles += 1
                            continue
                        }
                        report.error = "目标已存在且内容不同，已停止（未覆盖）：\(target)"
                        return report
                    }
                    // 目录成员（裸 id）可能与文件同名，交给 copyItem 自己判断
                    try fm.copyItem(atPath: source, toPath: target)
                    report.copiedFiles += 1
                }
                _ = entry.hasActivity
            }
        } catch {
            report.error = "复制历史文件失败：\(error.localizedDescription)"
            return report
        }

        // 3. 单事务改索引 + 条数复核
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            report.error = "无法获取会话库写锁（\(errmsg(db))）"
            return report
        }
        var upd: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE sessions SET cwd = ?2 WHERE cwd = ?1 AND deleted_at IS NULL",
                                 -1, &upd, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            report.error = "构造会话索引更新失败：\(errmsg(db))"
            return report
        }
        sqlite3_bind_text(upd, 1, old, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(upd, 2, new, -1, SQLITE_TRANSIENT)
        let stepped = sqlite3_step(upd) == SQLITE_DONE
        sqlite3_finalize(upd)
        let changed = Int(sqlite3_changes(db))
        guard stepped, changed == ids.count else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            report.error = "会话索引在重绑期间被改动（预期 \(ids.count) 条，实际 \(changed) 条），已回滚索引"
            return report
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            report.error = "提交会话索引失败：\(errmsg(db))"
            return report
        }
        Logger.log(.switchAccount, "[wb-rebind] \(old) → \(new): sessions=\(report.sessions) copied=\(report.copiedFiles) skipped=\(report.skippedFiles) dest=\(destKey) sources=\(baseKeys)")
        return report
    }

    // MARK: - 工具

    private static func openDb(readonly: Bool) -> OpaquePointer? {
        var db: OpaquePointer?
        let flags = readonly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 3000)
        return db
    }

    private static func errmsg(_ db: OpaquePointer) -> String {
        sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
    }
}
