// CockpitCreds.swift — iBalance
// 兜底取凭据：从 cockpit-tools 的账号库（`account_store.sqlite`）里取同一 uid 的 WorkBuddy 凭据。
// cockpit 自己会周期刷新 token（`refresh_all_tokens`），所以它那份偶尔比我们手里的新。
//
// 约束：
// - **只读**：不写 cockpit 的任何文件/DB，避免破坏它的索引与 hash 校验。
// - 取到的票**必须**先在服务端验活（调用方负责），不能盲写进 auth ——
//   死票写进 auth 会让 WorkBuddy 客户端 confirmed_expiry 直接登出。
// - 明细文件 `workbuddy_accounts/<id>.json` 是密文（cockpit 自己的钥），这里不碰；
//   只读 `account_records.account_json`（当前版本是明文 JSON）。

import Foundation
import SQLite3

enum CockpitCreds {

    struct Credential {
        let uid: String
        let nickname: String
        let domain: String
        let accessToken: String
        let refreshToken: String
    }

    /// cockpit 数据目录：`~/.cockpit_tools` 是 `~/.antigravity_cockpit` 的软链，两个都试
    private static var dbPaths: [String] {
        let home = NSHomeDirectory()
        return [home + "/.antigravity_cockpit/account_store.sqlite",
                home + "/.cockpit_tools/account_store.sqlite"]
    }

    static var available: Bool {
        dbPaths.contains { FileManager.default.fileExists(atPath: $0) }
    }

    static func credential(forUid uid: String) -> Credential? {
        for path in dbPaths where FileManager.default.fileExists(atPath: path) {
            if let cred = read(path: path, uid: uid) { return cred }
        }
        return nil
    }

    private static func read(path: String, uid: String) -> Credential? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
                                 "SELECT account_json FROM account_records WHERE platform = 'workbuddy'",
                                 -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cstr = sqlite3_column_text(stmt, 0),
                  let data = String(cString: cstr).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = obj["access_token"] as? String, !access.isEmpty,
                  WorkBuddyService.jwtSubject(access) == uid else { continue }
            let refresh = (obj["refresh_token"] as? String) ?? ""
            guard !refresh.isEmpty else { continue }
            return Credential(uid: uid,
                              nickname: (obj["nickname"] as? String) ?? "",
                              domain: (obj["domain"] as? String) ?? "",
                              accessToken: access,
                              refreshToken: refresh)
        }
        return nil
    }
}
