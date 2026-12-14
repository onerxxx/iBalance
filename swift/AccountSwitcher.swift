// AccountSwitcher.swift — iBalance
// 多账号采集与切换:WB 当前账号 JSON 导入、TRAE/Codex/ZCode 导入、performAccountSwitch 统一切号编排
// (2026-08-24 自 main.swift/Panel.swift 拆出,纯代码搬移)

import Cocoa

/// 切号结果。区分三态是因为「账号切过去了、会话没搬过去」既不算成功也不算没切——
/// 只报成功会让用户以为对话丢了（2026-12-14 之前就是这个表现），只报失败又会误导去重试登录。
enum AccountSwitchOutcome {
    case ok                       // 凭据已写入 + 会话归属已搬 + 客户端已启动
    case partial(String)          // 账号已切换，但会话/记忆未同步或客户端没启动（需要用户知道并重试）
    case failed(String)           // 未切换：认证写入/退出校验失败，已重启回原账号
}

extension AppDelegate {

    // MARK: - WorkBuddy 添加账号（读取本机已登录账号）

    @objc func onAddWbAccount() {
        importWbFromAuthFile()
    }

    /// 从 WorkBuddy Desktop 当前登录账号导入：读取 auth 文件（workbuddy-desktop.info，JSON 格式），
    /// uid 去重后写入 config（已存在则更新凭据），随后拉取余额刷新卡片。
    private func importWbFromAuthFile() {
        guard let auth = WorkBuddyService.authInfo() else {
            let shell = DialogShell()
            shell.addTitle("导入失败")
            shell.addInfo("未读取到 WorkBuddy Desktop 的登录信息。\n请先在 WorkBuddy Desktop 中登录账号后重试。")
            shell.addButton("好的", keyEquivalent: "\r")
            _ = keepPanelAliveDuring { shell.present() }
            return
        }
        let account = WBAccount(token: auth.token, uid: auth.uid, domain: auth.domain,
                                nickname: auth.nickname, refreshToken: auth.refreshToken, expiresAt: auth.expiresAt)
        let existed = config.workbuddyAccounts.contains { $0.uid == account.uid }
        if let idx = config.workbuddyAccounts.firstIndex(where: { $0.uid == account.uid }) {
            config.workbuddyAccounts[idx] = account
        } else {
            config.workbuddyAccounts.append(account)
        }
        ConfigStore.save(config)
        // 重新导入 = 拿到新凭据，清掉「凭据失效待重登」标记（否则刷新循环会一直跳过它）
        UserDefaults.standard.removeObject(forKey: UDKey.wbNeedsLogin(account.uid))
        syncPanel()
        // 导入后立即拉取余额刷新卡片；自动签到开启时补一次签到
        refreshSeq &+= 1
        let importSeq = refreshSeq
        Logger.log(.refresh, "[\(importSeq)] importWbFromAuthFile triggering ad-hoc WB refresh")
        Task { await refreshOneWorkBuddy(config, seq: importSeq) }
        if config.workbuddyAutoCheckin {
            Task { await wbAutoCheckinIfNeeded() }
        }
        let shell = DialogShell()
        shell.addTitle("导入成功")
        shell.addInfo(existed
            ? "已更新账号「\(account.nickname)」的凭据（共 \(config.workbuddyAccounts.count) 个账号）"
            : "已导入账号「\(account.nickname)」（共 \(config.workbuddyAccounts.count) 个账号）")
        shell.addButton("好的", keyEquivalent: "\r")
        _ = keepPanelAliveDuring { shell.present() }
    }

    // MARK: - TRAE 多账号采集 / 切换

    /// 采集当前 storage.json 中的登录账号到 config（用户在 TRAE 内登录后触发）
    @objc func onCollectTraeAccount() {
        guard !traeCollectInProgress else { return }
        traeCollectInProgress = true
        traeCollectMenuItem.title = "正在采集…"
        syncPanel()

        let result = TraeService.collectCurrentAccount(storagePath: config.traeStoragePath)
        var msg: String
        var success = false
        var isExisting = false
        switch result {
        case .success(let info):
            let account = TraeAccount(uid: info.uid, username: info.username, encryptedAuthInfo: info.encryptedAuthInfo)
            if let idx = config.traeAccounts.firstIndex(where: { $0.uid == account.uid }) {
                config.traeAccounts[idx] = account
                isExisting = true
            } else {
                config.traeAccounts.append(account)
            }
            ConfigStore.save(config)
            msg = isExisting
                ? "账号「\(info.username)」已存在，已更新其凭证"
                : "已添加账号「\(info.username)」（共 \(config.traeAccounts.count) 个 TRAE 账号）"
            success = true
        case .failure(let err):
            msg = err
        }
        traeCollectInProgress = false
        traeCollectMenuItem.title = "采集 TRAE 当前账号…"
        syncPanel()

        // 弹窗提示（成功/失败/已存在 三种状态）
        let shell = DialogShell()
        // 弹窗图标用 TRAE 品牌 logo（非 template，保持原色）
        if let url = Bundle.main.url(forResource: "trae", withExtension: "png"),
           let traeIcon = NSImage(contentsOf: url) {
            traeIcon.size = NSSize(width: DialogMetrics.iconSize, height: DialogMetrics.iconSize)
            shell.addIcon(traeIcon)
        }
        shell.addTitle(success ? (isExisting ? "账号已存在" : "添加账号成功") : "添加账号失败")
        shell.addInfo(msg)
        shell.addButton("好", keyEquivalent: "\r")
        _ = keepPanelAliveDuring { shell.present() }

        if success {
            Task { onRefresh() }
        }
    }

    // MARK: - Codex 添加账号（轮询相关目录批量导入）

    /// 按 cockpit-tools-main 同款策略：轮询默认 CODEX_HOME + 多实例 userDataDir +
    /// 运行态进程 CODEX_HOME + cockpit 受管 homes + ~/.codex* / Application Support 候选目录，
    /// 从中导入还未被加入 iBalance 的 Codex 账号；已存在者仅刷新本地凭据。
    @objc func onAddCodexAccount() {
        let batch = CodexService.importDiscoverableAccounts(
            existingUids: Set(config.codexAccounts.map { $0.uid })
        )
        var success = false
        let addedCount = batch.added.count
        let refreshedCount = batch.refreshed.count
        var msg: String
        if addedCount == 0, refreshedCount == 0, !batch.skippedErrors.isEmpty {
            // 真实报错：无有效账号
            if batch.skippedErrors.count == 1 {
                msg = "扫描到 1 个目录但无法导入：\n\(batch.skippedErrors[0])"
            } else {
                msg = "未找到任何可导入的 Codex 账号（\(batch.skippedErrors.count) 个目录读取失败）"
            }
        } else if addedCount == 0, refreshedCount == 0 {
            msg = "轮询相关目录未发现新的 Codex 账号；请先在 Codex 中登录对应账号"
        } else {
            // 应用新增 + 刷新
            for acc in batch.added { config.codexAccounts.append(acc) }
            for acc in batch.refreshed {
                if let idx = config.codexAccounts.firstIndex(where: { $0.uid == acc.uid }) {
                    config.codexAccounts[idx] = acc
                }
            }
            ConfigStore.save(config)
            success = true

            let emails = (batch.added.map { $0.email } + batch.refreshed.map { "\($0.email) (已更新凭据)" })
                .prefix(6)
                .joined(separator: "\n• ")
            let more = (batch.added.count + batch.refreshed.count) > 6
                ? "\n等共 \(batch.added.count + batch.refreshed.count) 个账号"
                : ""
            let summary = ["本次新增 \(addedCount) 个 Codex 账号，刷新 \(refreshedCount) 个已有账号凭据。",
                           "（共 \(config.codexAccounts.count) 个 Codex 账号）",
                           "",
                           "• \(emails)\(more)",
            ].joined(separator: "\n")
            msg = summary
            if !batch.skippedErrors.isEmpty {
                msg += "\n\n⚠️ \(batch.skippedErrors.count) 个目录无有效凭据（已忽略）："
                for e in batch.skippedErrors.prefix(3) {
                    msg += "\n  · \(e)"
                }
                if batch.skippedErrors.count > 3 {
                    msg += "\n  · …等共 \(batch.skippedErrors.count) 条"
                }
            }
        }
        syncPanel()

        let shell = DialogShell()
        // 弹窗图标随主题切 Codex 品牌图：深色 = codex.png（ClearDark）、浅色 = codex-light.png
        //（ClearLight，与余额卡同一套资产）；缺对应版时回退另一版
        let darkIcon = NSApp.effectiveAppearance.isDark
        let codexResource = darkIcon ? "codex" : "codex-light"
        if let url = Bundle.main.url(forResource: codexResource, withExtension: "png"),
           let icon = NSImage(contentsOf: url) {
            icon.isTemplate = false
            shell.addIcon(icon)
        } else if let url = Bundle.main.url(forResource: darkIcon ? "codex-light" : "codex",
                                            withExtension: "png"),
                  let icon = NSImage(contentsOf: url) {
            icon.isTemplate = false
            shell.addIcon(icon)
        }
        let title: String
        if addedCount > 0, refreshedCount > 0 {
            title = "新增并刷新 Codex 账号"
        } else if addedCount > 0 {
            title = "添加 Codex 账号成功"
        } else if refreshedCount > 0 {
            title = "已刷新 Codex 账号凭据"
        } else {
            title = "未发现新的 Codex 账号"
        }
        shell.addTitle(success ? title : "未发现可导入的 Codex 账号")
        shell.addInfo(msg)
        shell.addButton("好", keyEquivalent: "\r")
        _ = keepPanelAliveDuring { shell.present() }
        if success { Task { onRefresh() } }
    }

    // MARK: - ZCode 添加账号（JSON 导入）

    /// 从 ~/.zcode/v2/config.json 导入当前登录的 ZCode 账号（暂只支持此方式，无 OAuth）。
    /// 平台无昵称 API（OAuth token 加密不可读），导入后弹输入框让用户自定义昵称（可跳过）。
    @objc func onAddZcodeAccount() {
        var msg: String
        var success = false
        var isExisting = false
        switch ZcodeService.importCurrentAccount() {
        case .success(let imported):
            var account = imported
            // 昵称：优先从 credentials.json 解密 user_info 自动带出（OAuth 登录资料），
            // 拿不到时弹输入框手填兜底（预填已有昵称）
            if account.nickname.isEmpty {
                if let nick = keepPanelAliveDuring({
                    promptForZcodeNickname(prefill: config.zcodeAccounts.first { $0.uid == account.uid }?.nickname ?? "")
                }) {
                    account.nickname = nick
                }
            }
            if let idx = config.zcodeAccounts.firstIndex(where: { $0.uid == account.uid }) {
                config.zcodeAccounts[idx] = account
                isExisting = true
            } else {
                config.zcodeAccounts.append(account)
            }
            ConfigStore.save(config)
            msg = isExisting
                ? "账号 \(account.displayName) 已存在，已更新其凭证"
                : "已添加账号 \(account.displayName)（共 \(config.zcodeAccounts.count) 个 ZCode 账号）"
            success = true
        case .failure(let err):
            msg = err
        }
        syncPanel()

        // 弹窗提示（成功/失败/已存在 三种状态）
        let shell = DialogShell()
        // 弹窗图标用 ZCode 品牌 logo（PNG，非 template，保持原色）
        if let url = Bundle.main.url(forResource: "zcode", withExtension: "png"),
           let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: DialogMetrics.iconSize, height: DialogMetrics.iconSize)
            shell.addIcon(icon)
        }
        shell.addTitle(success ? (isExisting ? "账号已存在" : "添加账号成功") : "添加账号失败")
        shell.addInfo(msg)
        shell.addButton("好", keyEquivalent: "\r")
        _ = keepPanelAliveDuring { shell.present() }

        if success {
            Task { onRefresh() }
        }
    }

    /// ZCode 昵称输入框（平台无昵称 API，由用户自定义用于多账号区分）
    private func promptForZcodeNickname(prefill: String = "") -> String? {
        let icon: NSImage? = {
            guard let url = Bundle.main.url(forResource: "zcode", withExtension: "png"),
                  let img = NSImage(contentsOf: url) else { return nil }
            img.isTemplate = false
            img.size = NSSize(width: DialogMetrics.iconSize, height: DialogMetrics.iconSize)
            return img
        }()
        let dialog = InputDialog(title: "设置 ZCode 账号昵称",
                                 info: "为该账号设置昵称，用于多账号区分。留空则显示账号尾号。",
                                 linkText: "", linkURL: URL(string: "about:blank")!,
                                 prefill: prefill, icon: icon)
        return dialog.present()
    }

    /// 切换 TRAE 账号：后台执行杀进程 → 写 storage.json → 重启 TRAE。
    /// 不立即关闭面板：让用户看到「切换中」脉冲反馈，切换完成后再关闭。
    func switchTraeAccount(uid: String) {
        guard let account = config.traeAccounts.first(where: { $0.uid == uid }) else {
            notify("TRAE 切号失败", "账号记录不存在（uid=\(uid)）")
            finishSwitchAttempt()
            return
        }
        let storagePath = config.traeStoragePath
        performAccountSwitch(serviceName: "TRAE",
                             itemId: MenuBarPrefix.trae + account.uid) {
            TraeService.switchAccount(account: TraeAccountInfo(
                uid: account.uid,
                username: account.username,
                avatarUrl: "",
                encryptedAuthInfo: account.encryptedAuthInfo,
                token: TraeService.getTokenFromEncrypted(account.encryptedAuthInfo) ?? ""
            ), storagePath: storagePath)
            ? .ok
            : .failed("写入 storage.json 未成功，已重启恢复原账号")
        }
    }

    /// 统一编排各平台切号流程：后台执行平台特定的凭据写入/重启，回主线程刷新面板并关闭。
    /// 各平台只提供 action，避免重复实现相同的线程切换、失败提示和收尾逻辑。
    private func performAccountSwitch(serviceName: String,
                                      itemId: String,
                                      action: @escaping () -> AccountSwitchOutcome) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard self != nil else { return }
            let outcome = action()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                switch outcome {
                case .failed(let reason):
                    // 未切换：认证文件未改动、已重启回原账号 → 不做「当前账号」相关的重排。
                    // 用**弹窗**而不是系统通知：通知常被忽略/未授权，用户只会看到「点了没反应」。
                    self.presentSwitchFailure(title: "\(serviceName) 切号失败", message: reason)
                    self.finishSwitchAttempt(rebuildPanel: false)
                case .partial(let reason):
                    // 账号已切换但共享同步没做完（对话列表可能不全）：照常刷新，但必须说清
                    self.notify("\(serviceName) 切号未完全成功", reason)
                    self.afterSwitchRefresh(itemId: itemId)
                    self.finishSwitchAttempt(rebuildPanel: false)
                case .ok:
                    self.afterSwitchRefresh(itemId: itemId)
                    self.finishSwitchAttempt(rebuildPanel: false)
                }
            }
        }
    }

    /// 切号失败/中止的可见反馈：清脉冲 → 重建面板 → **弹窗**（系统通知容易漏看，2026-12-14）。
    /// 弹窗期间必须 `keepPanelAliveDuring`：否则 .transient popover 会把「与弹窗交互」判成点面板外。
    private func presentSwitchFailure(title: String, message: String) {
        clearSwitchPulse()
        syncPanel()
        keepPanelAliveDuring {
            let shell = DialogShell()
            shell.addTitle(title)
            shell.addInfo(message)
            shell.addButton("好", keyEquivalent: "\r")
            _ = shell.present()
        }
    }

    /// 切号尝试收尾：**任何出口都必须走这里**。
    /// 卡片上的「切换中」脉冲是点小卡片时直接加进 CALayer 的动画（`switchingPulse`），
    /// 只有面板重建（`syncPanel()`）才会随旧卡一起销毁 —— 提前 return 就会让它永远闪下去
    /// （2026-12-14 实测：凭据失效中止后卡片一直闪、也没有任何反馈）。
    /// `rebuildPanel: false` 用于「调用方刚刚已经 syncPanel 过」的分支，避免重复重建。
    private func finishSwitchAttempt(rebuildPanel: Bool = true) {
        clearSwitchPulse()
        if rebuildPanel { syncPanel() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.popoverController?.close()
        }
    }

    /// 显式摘掉卡片上的「切换中」脉冲动画。
    /// 它是点小卡片时直接加进 CALayer 的（key = `switchingPulse`，无限重复），
    /// **只有显式移除或视图销毁才会停**；不能只靠 syncPanel 重建 —— 当前账号没变时
    /// 那一行视图会复用，动画就跟着活着（2026-12-14「点了切号一直闪」）。
    private func clearSwitchPulse() {
        guard let root = popoverController?.contentViewController?.view.layer else { return }
        func walk(_ layer: CALayer) {
            if layer.animation(forKey: "switchingPulse") != nil {
                layer.removeAnimation(forKey: "switchingPulse")
                layer.opacity = 1
            }
            layer.sublayers?.forEach(walk)
        }
        walk(root)
    }

    /// 切号成功后的收尾：清菜单栏显隐记录 → 立即重排菜单栏（凭据已落盘，当前账号判定即时生效，
    /// 数值沿用缓存）→ 刷新面板 → 拉一轮网络数据。
    private func afterSwitchRefresh(itemId: String) {
        // 清除新当前账号的菜单栏显隐记录：历史右键留下的隐藏记录会压过
        // 「当前账号默认显示」规则，导致切换后菜单栏仍显示旧账号条目
        if config.menuBarVisible.removeValue(forKey: itemId) != nil {
            ConfigStore.save(config)
        }
        // 不等网络刷新回填（onRefresh 完成后再修正数值）
        updateTitle(immediate: true, tag: "account-switch")
        syncPanel()
        onRefresh()
    }

    /// 切换 WorkBuddy 账号：杀进程 → 写 auth 文件 → 重启 WorkBuddy Desktop。
    /// 在后台线程执行（含 Thread.sleep），避免阻塞 UI。
    /// 不立即关闭面板：让用户看到「切换中」反馈 + 卡片重排动画，切换完成后再关闭。
    func switchWbAccount(uid: String) {
        Logger.log(.switchAccount, "[iBalance] switchWbAccount called: uid=\(uid)")
        guard let account = config.workbuddyAccounts.first(where: { $0.uid == uid }) else {
            Logger.log(.switchAccount, "[iBalance] account not found for uid=\(uid)")
            notify("WorkBuddy 切号失败", "账号记录不存在（uid=\(uid)）")
            finishSwitchAttempt()
            return
        }
        Logger.log(.switchAccount, "[iBalance] found account: \(account.nickname)")
        // 已被服务端撤销、还没重登的账号：**先试 cockpit 兜底**（它可能拿到了更新的票），
        // 救不回来再给结论。别再直接弹「已撤销」——那会让人以为兜底没实现。
        if UserDefaults.standard.bool(forKey: UDKey.wbNeedsLogin(uid)) {
            Logger.log(.switchAccount, "[iBalance] needs-login 账号被点击，先试 cockpit 兜底: uid=\(uid.prefix(8))")
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let adopted = await WorkBuddyService.adoptFromCockpit(account) else {
                    let detail = "账号「\(account.nickname)」的登录凭据已被服务端撤销：本地 refreshToken 与 cockpit 里的副本都换不出新票，需要在 WorkBuddy 里重新登录该账号后再导入。"
                    Logger.log(.switchAccount, "[iBalance] abort switch (needs login): uid=\(uid.prefix(8))")
                    self.presentSwitchFailure(title: "WorkBuddy 切号失败", message: detail)
                    self.finishSwitchAttempt(rebuildPanel: false)
                    return
                }
                // 兜底生效：清标记 → 落盘 → 照常切号（含交接）
                UserDefaults.standard.removeObject(forKey: UDKey.wbNeedsLogin(uid))
                UserDefaults.standard.set(Date().timeIntervalSince1970,
                                          forKey: UDKey.wbNeedsLogin(uid) + "_checked")
                if let idx = self.config.workbuddyAccounts.firstIndex(where: { $0.uid == uid }) {
                    self.config.workbuddyAccounts[idx] = adopted
                    ConfigStore.save(self.config)
                }
                Logger.log(.switchAccount, "[iBalance] cockpit 兜底生效，继续切号 uid=\(uid.prefix(8))")
                self.persistCurrentWbAccountIfNeeded()   // 交接：离开当前账号前存它最新凭据
                self.performAccountSwitch(serviceName: "WorkBuddy",
                                          itemId: MenuBarPrefix.wb + adopted.uid) {
                    WorkBuddyService.switchAccount(adopted)
                }
            }
            return
        }
        // 先续期 + 验活再切：本地 expiresAt 只是导入时的快照，token 真实状态只有服务端知道。
        // 把过期/被吊销的凭据写进 auth，客户端会 confirmed_expiry → 直接登出（表现为「切号后凭据不正常」）。
        Task { @MainActor [weak self] in
            guard let self else { return }
            let (verified, err) = await WorkBuddyService.verifiedForSwitch(account)
            guard let target = verified else {
                let detail = err ?? "账号凭据校验失败"
                Logger.log(.switchAccount, "[iBalance] abort switch: \(detail)")
                self.presentSwitchFailure(title: "WorkBuddy 切号失败", message: detail)
                self.finishSwitchAttempt(rebuildPanel: false)   // 必须收尾：否则「切换中」脉冲永远不停
                return
            }
            if target.token != account.token || target.refreshToken != account.refreshToken {
                if let idx = self.config.workbuddyAccounts.firstIndex(where: { $0.uid == target.uid }) {
                    self.config.workbuddyAccounts[idx] = target
                    ConfigStore.save(self.config)
                }
                Logger.log(.switchAccount, "[iBalance] wb token refreshed before switch: uid=\(target.uid) exp=\(Int(WorkBuddyService.effectiveExpiry(target)))")
            }
            // 交接：离开当前账号前，把它在 auth 文件里的**最新**凭据（客户端刚刷新过的那份）存回账号记录。
            // 不做这步，我们手里永远是导入时的旧票 —— 下次切回来就是 401（12-14 实测的 64a12970 就是这状态）。
            self.persistCurrentWbAccountIfNeeded()   // 交接：离开当前账号前存它最新凭据
            self.performAccountSwitch(serviceName: "WorkBuddy",
                                      itemId: MenuBarPrefix.wb + target.uid) {
                WorkBuddyService.switchAccount(target)
            }
        }
    }

    /// 切换 ZCode 账号：杀进程 → 写 credentials/config → 重启 ZCode。
    /// 在后台线程执行（含等待进程退出），切换完成后再关闭面板（同 WB 流程）。
    func switchZcodeAccount(uid: String) {
        Logger.log(.switchAccount, "[iBalance] switchZcodeAccount called: uid=\(uid)")
        guard let account = config.zcodeAccounts.first(where: { $0.uid == uid }) else {
            Logger.log(.switchAccount, "[iBalance] zcode account not found for uid=\(uid)")
            notify("ZCode 切号失败", "账号记录不存在（uid=\(uid)）")
            finishSwitchAttempt()
            return
        }
        performAccountSwitch(serviceName: "ZCode",
                             itemId: MenuBarPrefix.zcode + account.uid) {
            ZcodeService.switchAccount(account)
                ? .ok
                : .failed("写入凭据文件未成功，已重启恢复原账号")
        }
    }

    /// 切换 Codex 账号：退出 Codex → 写 ~/.codex/auth.json → 重启 Codex。
    /// 不立即关闭面板，让用户看到卡片上的切换中反馈。
    func switchCodexAccount(uid: String) {
        Logger.log(.switchAccount, "[iBalance] switchCodexAccount called: uid=\(uid)")
        guard let account = config.codexAccounts.first(where: { $0.uid == uid }) else {
            Logger.log(.switchAccount, "[iBalance] Codex account not found for uid=\(uid)")
            notify("Codex 切号失败", "账号记录不存在（uid=\(uid)）")
            finishSwitchAttempt()
            return
        }
        performAccountSwitch(serviceName: "Codex",
                             itemId: MenuBarPrefix.codex + account.uid) {
            CodexService.switchAccount(account)
                ? .ok
                : .failed("写入 ~/.codex/auth.json 未成功，已重启恢复原账号")
        }
    }

}
