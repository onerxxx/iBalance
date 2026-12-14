// Config.swift — 配置结构（Codable）+ 加载/保存（凭据走钥匙串，见 KeychainStore.swift）
import Foundation
import SettingsUI

// MARK: - 主题预设（设置窗口「主题外观」页顶部）

/// 「主题预设」的落盘：UserDefaults **单键存 JSON 串**（键名 `UDKey.themePresets`），
/// 结构体本身（`ThemePreset`）在 SettingsUI —— 宿主只管读写，与
/// `ThemePresetStore` 之外那些「值放 SettingsUI、读写留宿主」的参数同一条分工。
///
/// 为什么放 UserDefaults 不放 config.json：① 一组预设里的**用量色**本来就存在
/// UserDefaults（`heat_dot_*`），放同域读写一次到位；② 备份（BackupService）导出的
/// 是「config + UserDefaults 持久域整包」，放这里预设自动跟着备份走，config 不用加字段。
///
/// 存两种东西（2026-09-22 起）：① **用户自建**那些；② 出厂那六枚（`ThemePreset.builtIns`）
/// 被改过之后的**覆盖条目**（同一个 id，存的是改后的值）。
/// ⚠️ 覆盖条目是「改动的自动保存」落到内置那几枚上时的唯一去处 —— 内置常量写死在代码里，
/// 不改常量就只能另存一份；视图显示的列表 = 「内置（覆盖条目优先）+ 用户自建」
///（拼接点在 `main.swift` 装配快照那一行）。
///
/// 只存一份列表（不限条数）：整表紧凑 JSON，几十条也就几 KB。
enum ThemePresetStore {
    /// 读：缺键 / 结构异常一律返回空列表（不静默留半份）；单条结构异常由
    /// `ThemePreset.init(from:)` 的逐项兜底吸收，不会连坐整份列表。
    ///
    /// **顺带做一次归一**：与内置常量**逐字段完全相同**的条目没有信息量（老版本把内置那几枚
    /// 整份抄在存储里留下的副本、或「重置」后本该删掉的覆盖条目），丢掉并写回 ——
    /// 于是「同 id 的两份」不会一直留着，常量也不会被一份陈旧副本挡住。
    /// ⚠️ 判定用**精确相等**（`==`，无容差）：有差异的才真是「改过的内置」，必须留着。
    static func load() -> [ThemePreset] {
        guard let raw = UserDefaults.standard.string(forKey: UDKey.themePresets),
              let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([ThemePreset].self, from: data) else { return [] }
        let normalized = list.filter { stored in
            guard let builtin = ThemePreset.builtIns.first(where: { $0.id == stored.id }) else {
                return true
            }
            return stored != builtin
        }
        if normalized.count != list.count { save(normalized) }
        return normalized
    }

    static func save(_ presets: [ThemePreset]) {
        guard let data = try? JSONEncoder().encode(presets),
              let raw = String(data: data, encoding: .utf8) else { return }
        UserDefaults.standard.set(raw, forKey: UDKey.themePresets)
    }
}

/// 「主题预设」的**编辑状态**（2026-09-22 起）：① 哪几枚处于「已修改」；② 每枚的**本值**。
///
/// 为什么需要它：外观参数改动会**自动写回**当前那枚自建预设（不用再点「更新」），于是
/// `theme_presets` 里那枚的值 = 你改后的值 ——「重置」要恢复成「改之前」，那份值只能另存一份，
/// 就是这里的 `origins`。标记本身也落盘：改完关窗 / 重启回来仍亮着，只有点「重置」才摘
///（改回原值、点别的预设卡都不摘），与「已修改状态要自动保存」这条要求一一对应。
///
/// 单键 JSON（键名 `UDKey.themePresetEditState`）；条目随预设删除一并清（宿主 `deleteThemePreset`）。
enum ThemePresetEditStore {
    struct State: Codable {
        /// 处于「已修改」的预设 id（**粘性**：只由「重置」或「恢复初始」摘）
        var modified: Set<String> = []
        /// 每枚预设的**本值** = 应用 / 新建它那一刻的值（「重置」恢复的目标）。
        /// ⚠️ 它会随「认下」**前移**（认下 = 把这枚预设的当前值认作新本值）⇒ 光靠它拿不到出厂那套
        var origins: [String: ThemePreset] = [:]
        /// 每枚预设的**初始值**（2026-09-22 新增，「恢复初始」的目标）：新建那一刻的快照，
        /// **只在新建时记一次、「认下」动不了它** —— 用户要求「把参数保存为默认值之后，
        /// 依然可以重置为 app 的初始默认参数」。
        /// ⚠️ 只记**自建**那些：内置六枚的初始值就是代码里那枚常量（`ThemePreset.builtIns`），
        /// 再在存储里存一份只会与常量漂移
        var initials: [String: ThemePreset] = [:]

        init() {}

        /// 逐项兜底：缺键 / 某条坏值都不该让整份状态崩掉（与 `ThemePreset.init(from:)` 同口径）
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            modified = try c.decodeIfPresent(Set<String>.self, forKey: .modified) ?? []
            origins = try c.decodeIfPresent([String: ThemePreset].self, forKey: .origins) ?? [:]
            initials = try c.decodeIfPresent([String: ThemePreset].self, forKey: .initials) ?? [:]
        }

        enum CodingKeys: String, CodingKey { case modified, origins, initials }
    }

    static func load() -> State {
        guard let raw = UserDefaults.standard.string(forKey: UDKey.themePresetEditState),
              let data = raw.data(using: .utf8),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return state
    }

    static func save(_ state: State) {
        guard let data = try? JSONEncoder().encode(state),
              let raw = String(data: data, encoding: .utf8) else { return }
        UserDefaults.standard.set(raw, forKey: UDKey.themePresetEditState)
    }

    /// 忘掉一枚（删预设时一并清）：标记、本值、初始值都摘掉，别在存储里留孤儿条目
    static func forget(id: String) {
        var state = load()
        state.modified.remove(id)
        state.origins[id] = nil
        state.initials[id] = nil
        save(state)
    }
}

// MARK: - WorkBuddy 多号签到账号

/// 导入得到的 token/refreshToken/uid/domain/nickname（来源：本机 WorkBuddy Desktop 登录信息）。
/// refreshToken 用于在 access_token 过期前自动刷新，token 永不过期。
/// 同一时刻 WorkBuddy Desktop 只能登录一个账号，多号签到需预存各账号凭据（钥匙串）。
struct WBAccount: Codable, Equatable {
    var token: String
    var uid: String
    var domain: String = "www.codebuddy.cn"
    var nickname: String = ""
    var refreshToken: String = ""   // refresh_token
    var expiresAt: TimeInterval = 0 // access_token 过期时间戳（秒），0 表示未知

    enum CodingKeys: String, CodingKey {
        case token, uid, domain, nickname
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
    }

    // 自定义解码：补全默认值（domain/nickname/refreshToken/expiresAt 缺失时给默认）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        uid = try c.decodeIfPresent(String.self, forKey: .uid) ?? ""
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? "www.codebuddy.cn"
        let nick = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        nickname = nick.isEmpty ? uid : nick
        refreshToken = try c.decodeIfPresent(String.self, forKey: .refreshToken) ?? ""
        expiresAt = try c.decodeIfPresent(TimeInterval.self, forKey: .expiresAt) ?? 0
    }

    init(token: String, uid: String, domain: String, nickname: String, refreshToken: String, expiresAt: TimeInterval) {
        self.token = token
        self.uid = uid
        self.domain = domain
        self.nickname = nickname.isEmpty ? uid : nickname
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }
}

// MARK: - TRAE 多号账号

/// TRAE 多号账号：采集自 storage.json 的加密块 + uid/username。
/// 切换时把 encryptedAuthInfo 写回 storage.json + 重启 TRAE。
struct TraeAccount: Codable, Equatable {
    var uid: String
    var username: String
    var encryptedAuthInfo: String   // 原始 base64 加密块（iCubeAuthInfo://icube.cloudide）

    enum CodingKeys: String, CodingKey {
        case uid, username
        case encryptedAuthInfo = "auth_info"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decodeIfPresent(String.self, forKey: .uid) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        encryptedAuthInfo = try c.decodeIfPresent(String.self, forKey: .encryptedAuthInfo) ?? ""
    }

    init(uid: String, username: String, encryptedAuthInfo: String) {
        self.uid = uid
        self.username = username.isEmpty ? uid : username
        self.encryptedAuthInfo = encryptedAuthInfo
    }
}

// MARK: - ZCode 多号账号

/// ZCode（智谱 Coding Plan）账号：导入自 ~/.zcode/v2/config.json 的明文 apiKey（JWT）。
/// uid 为 JWT payload 中的 user_id；token 用于 billing/balance 余额查询。
/// nickname 为用户自定义昵称（导入时填写）；平台无昵称 API，留空时显示 uid 尾号。
struct ZCodeAccount: Codable, Equatable {
    var uid: String
    var token: String
    var nickname: String = ""

    init(uid: String, token: String, nickname: String = "") {
        self.uid = uid
        self.token = token
        self.nickname = nickname
    }

    /// 展示名：自定义昵称优先，未设置时用 uid 尾 4 位
    var displayName: String {
        nickname.isEmpty ? "…" + uid.suffix(4) : nickname
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decodeIfPresent(String.self, forKey: .uid) ?? ""
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
    }
}

// MARK: - Codex 多号账号

/// Codex Desktop 本机 auth.json 中的登录账号。
/// refreshToken/idToken 用于切号后恢复完整登录态；旧配置缺失时仍兼容只使用 access token。
struct CodexAccount: Codable, Equatable {
    var uid: String
    var token: String
    var email: String
    var refreshToken: String
    var idToken: String

    init(uid: String, token: String, email: String,
         refreshToken: String = "", idToken: String = "") {
        self.uid = uid
        self.token = token
        self.email = email
        self.refreshToken = refreshToken
        self.idToken = idToken
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decodeIfPresent(String.self, forKey: .uid) ?? ""
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        refreshToken = try c.decodeIfPresent(String.self, forKey: .refreshToken) ?? ""
        idToken = try c.decodeIfPresent(String.self, forKey: .idToken) ?? ""
    }
}

// MARK: - 应用配置

struct AppConfig: Codable {
    var deepseekApiKey: String = ""
    var deepseekCommonQuota: Double = 0  // DeepSeek 常用充值额度（0=未设置，不显示点阵）
    var refreshInterval: TimeInterval = 300
    var workbuddyDecimals: Int = 2
    var traeStoragePath: String = ""
    var traeDecimals: Int = 0
    /// 各平台独立刷新开关。WorkBuddy 沿用历史字段 workbuddyEnabled，保持旧配置兼容。
    var deepseekRefreshEnabled: Bool = true
    /// ZhiPu（智谱 BigModel）余额：各平台独立刷新开关 + 手填 token 覆盖（空 = 自动从浏览器 Cookies 解密）
    var bigmodelRefreshEnabled: Bool = true
    var bigmodelTokenOverride: String = ""
    /// Qwen（千问 Token Plan）周期额度：独立刷新开关 + 手填 ticket 覆盖（空 = 自动从浏览器 Cookies 解密）
    var qwenRefreshEnabled: Bool = true
    var qwenTicketOverride: String = ""
    var traeRefreshEnabled: Bool = true
    var zcodeRefreshEnabled: Bool = true
    var codexRefreshEnabled: Bool = true
    var workbuddyEnabled: Bool = true
    var traeAutoCheckin: Bool = true
    var hideWbNickname: Bool = false  // 已固化为默认显示（悬停时淡入），保留字段兼容旧配置
    /// 面板底色遮罩色（2026-09-14 由「高对比背景」强度改制）：整条遮罩就是这个颜色本身，
    /// alpha 由设置窗口系统色盘直接给（0 = 无遮罩，露出原生毛玻璃）；落盘 `#RRGGBBAA`。
    /// ⚠️ 2026-09-17 用户「把现在主题外观和 3D 硬币的参数，设定为 app 初启动默认参数」：
    /// 出厂默认改为 `PanelBackgroundColor.factoryPanelBackground`（当时那套蓝底）——
    /// 与 `SettingsUI.AppSettingsSnapshot` 的属性默认必须同源
    var panelBackgroundColor: PanelBackgroundColor = .factoryPanelBackground
    /// **次背景色**（面板内第二层背景的统一色：无用量底点 / 进度条轨道底 / 骨架行 /
    /// 卡片 hover 材质块 / Token 印章底，落盘 `hsv:H,S,V,A`）。
    /// 2026-09-15 由原「点阵背景色」(`heat_dot_empty_color`) + 「hover 背景色」
    /// (`card_hover_background_color`) 两个参数**合并**而来（用户要求：合并、改名「次背景色」、
    /// 归到设置窗口「面板」栏）；两个旧键仍可读（迁移取值见解码），不再写出。
    /// ⚠️ 2026-09-17 出厂默认改 `.factorySecondaryBackground`（当时那套蓝调次背景），
    /// 与 `SettingsUI.AppSettingsSnapshot` 同源。`.secondaryBackgroundDefault`（#292929）
    /// 退回「老配置迁移兜底」单一语义
    var secondaryBackgroundColor: PanelBackgroundColor = .factorySecondaryBackground
    /// **主前景色**（卡片文字色；2026-09-17 用户「设置里 面板里 开放主前景色参数」）：
    /// **可选** —— nil（键不存在）= 用内置两档（深色 #EBEBEB / 浅色 0.13 黑），
    /// 有值 = 用户自选色，**两档共用**（不再按外观分档）。落盘 `hsv:H,S,V,A` 同其他色。
    /// 运行镜像 = `Palette.foregroundActive`（启动载入 / 色盘落值 / 预设应用三处写）
    /// ⚠️ 2026-09-22 随「便签黄」出厂默认固化：默认不再是 nil，而是当时那支深灰
    /// hsv(0, 0, 0.173407)。**副作用**：有值时两档共用 ⇒ 深色主题正文也用它（要与 `SettingsUI`
    /// 的 `AppSettingsSnapshot.panelForegroundColor` 同源改，改回 nil 即可恢复内置两档）
    var panelForegroundColor: PanelBackgroundColor? = PanelBackgroundColor(hue: 0, saturation: 0,
                                                                          brightness: 0.173407, alpha: 1)
    /// 面板底色遮罩**底端**的不透明度（0…1，2026-09-14 用户要求上下两端各自可调）：
    /// 顶端用 `panelBackgroundColor` 自身的 alpha，底端用本键；两者同值 = 纯色遮罩。
    /// 取代原先「底端 = alpha × 0.65」的自动递减（该残留已删）
    var panelBackgroundBottomAlpha: Double = PanelBackgroundColor.factoryPanelBottomAlpha
    /// 浅色主题开关：true = 强制浅色外观（即使系统是深色主题）；优先级高于渐变开关
    /// （浅色生效时不用深色遮罩，走原生浅色玻璃 + Palette 浅色分支）
    /// ⚠️ 2026-09-22 随「便签黄」出厂默认固化为 **true**
    var lightThemeEnabled: Bool = true
    /// 数值滚动预览开关：true = 余额卡片数值周期随机变化，演示逐位滚动动画
    ///（替换原「调试用量样例数据」功能；关闭后恢复真实数值）
    var valueScrollPreviewEnabled: Bool = false
    /// 自动检查更新（GitHub Releases 启动静默检查；手动「检查更新…」不受此开关限制）
    var updateAutoCheck: Bool = true
    /// 长进度卡片（原「新卡片模式」，2026-09-06 改名）：true = 余额卡片进度条独占整行
    ///（左缘=主标题最左）+ 副标题下移一行（design/balance-card-mode.html 口径）；
    /// false = 现行副标题+窄进度条同行
    var longProgressCard: Bool = false
    /// 原生滚动数字开关（2026-09-20 用户要求）：true = 数值滚动交给 `NativeRollingEngine`
    ///（RN nitro-rolling-number 原生引擎的 Swift 移植，见 swift/NativeRollingEngine.swift）——
    /// 位图位置由引擎给（方向恒走「变化侧最短路径」、环绕/曲线都是它的），**节奏仍是面板固化的
    /// 每格 0.3s**（引擎一个轮一个，各按自己的行程跑）；false = 既有口径（各位独立 tween、
    /// 最近等价位方向）。默认关 = 不改现观感
    var nativeRollingNumber: Bool = false
    /// 图标深浅互换开关：true = 余额卡片品牌 icon 的 ClearDark/ClearLight 版本互换
    ///（深色外观取浅色版、浅色外观取深色版；仅影响卡片 icon，面板外观不动）。
    /// 2026-09-07 用户定稿默认开启；⚠️ 2026-09-17 随「出厂默认固化」改回 **false**
    ///（按当时面板的实际取值固化 —— 那台机器上是关闭的）
    var iconThemeSwap: Bool = false
    /// 无边框图标开关：true = 余额卡片品牌 icon **直接用同名 SVG 原图**（裸 logo、透明底、原色，
    /// 不套 Icon Composer 的 squircle 底板）；false = 用 ictool 导出的 PNG
    ///（macOS Default/Dark rendition，自带底板）——`cardBrandImage` 那条既有路径。
    /// 仅影响卡片 icon；缺 SVG 或解析失败时仍回退 PNG / 系统符号。
    /// 2026-09-15 用户要求新增；⚠️ 2026-09-17 随「出厂默认固化」改为 **true**
    ///（按当时面板的实际取值固化 —— 那台机器上开着 SVG 原图）
    var iconNoBorder: Bool = true
    /// 卡片主标题字号（pt，10…16、步进 0.5）：设置窗口「主题外观 → 卡片」开放
    ///（2026-09-13 开放；2026-09-15 用户把区间由 10…18 收到 10…16、步进细到 0.5）。
    /// ⚠️ 2026-09-17 随「出厂默认固化」由 13 改为 **13.5**
    var cardTitleFontSize: Double = 13.5
    /// 卡片主标题启用 Sharp Grotesk（用户本机 ~/Library/Fonts 安装的商业字体；
    /// 未装对应字重时 NSFont(name:) 落空，自动回落系统字体）。
    /// ⚠️ 2026-09-17 随「出厂默认固化」由 false 改为 **true**
    var cardTitleSharpGrotesk: Bool = true
    // 数值滚动的「滑移时长口径」与「时间曲线档位」2026-09-17 用户「动效的参数固化，移除参数开放」：
    // 两个 config 键（roll_slide_timing / roll_curve）、`RollSlideTiming` / `RollCurve` 两个枚举、
    // 设置窗口「主题外观 → 动效」整段、宿主两个 setter 与运行镜像一并移除 ——
    // 定稿值改由 `RollingNumberView.slideTime()`（跟随位移）与 `rollEase(_:)`（从快到慢）唯一提供，
    // 不再落盘（与「主副标题行距系数」固化成 `BalancePanelView` 常量同一条做法）
    var cockpitAppId: String = "com.jlcodes.cockpit-tools"
    var workbuddyAutoCheckin: Bool = true
    var workbuddyAccounts: [WBAccount] = []
    var traeAccounts: [TraeAccount] = []
    var zcodeAccounts: [ZCodeAccount] = []
    var codexAccounts: [CodexAccount] = []
    /// 菜单栏条目可见性：key 格式见 MenuBarItemId，value=true 显示、false 隐藏；
    /// 未显式记录的条目使用默认值（主账号默认显示，非主账号默认隐藏，ZCode 默认隐藏）。
    var menuBarVisible: [String: Bool] = [:]
    /// 面板余额卡片可见性：key = 平台 ID（"ds" / "zcode" / "codex" / "trae" / "wb"），
    /// value=true 显示、false 隐藏；未记录的平台默认显示（true）。
    /// 空账号组（如 ZCode 未导入）即使设为 true 也维持隐藏，不产生空白占位。
    var panelCardVisible: [String: Bool] = [:]
    /// 面板用量行可见性：key = 平台 ID（"ds" / "zcode" / "codex" / "trae" / "wb"），
    /// value=true 显示、false 隐藏；未记录的平台默认显示（true）。
    /// 无观测记录的平台即使设为 true 也自然不生成用量行（usageRow 返回 nil）。
    var panelUsageVisible: [String: Bool] = [:]
    /// 置顶浮窗尺寸（用户 resize 把手结果，跨 pin 会话/重启保留；
    /// 0 = 未记录，pin 时按面板当前尺寸）
    var floatingPanelWidth: Double = 0
    var floatingPanelHeight: Double = 0

    enum CodingKeys: String, CodingKey {
        case deepseekApiKey = "deepseek_api_key"
        case deepseekCommonQuota = "deepseek_common_quota"
        case refreshInterval = "refresh_interval"
        case workbuddyDecimals = "workbuddy_decimals"
        case traeStoragePath = "trae_storage_path"
        case traeDecimals = "trae_decimals"
        case deepseekRefreshEnabled = "deepseek_refresh_enabled"
        case bigmodelRefreshEnabled = "bigmodel_refresh_enabled"
        case bigmodelTokenOverride = "bigmodel_token_override"
        case qwenRefreshEnabled = "qwen_refresh_enabled"
        case qwenTicketOverride = "qwen_ticket_override"
        case traeRefreshEnabled = "trae_refresh_enabled"
        case zcodeRefreshEnabled = "zcode_refresh_enabled"
        case codexRefreshEnabled = "codex_refresh_enabled"
        case workbuddyEnabled = "workbuddy_enabled"
        case traeAutoCheckin = "trae_auto_checkin"
        case hideWbNickname = "hide_wb_nickname"
        case panelBackgroundColor = "panel_background_color"
        case secondaryBackgroundColor = "secondary_background_color"
        case panelForegroundColor = "panel_foreground_color"
        // 合并前的两个旧键（2026-09-15 合并为 secondary_background_color）：
        // 只用于**解码迁移**，不再写出（`heatDotEmptyColor` / `cardHoverBackgroundColor` 两个属性已删）
        case legacyHeatDotEmptyColor = "heat_dot_empty_color"
        case legacyCardHoverBackgroundColor = "card_hover_background_color"
        case panelBackgroundBottomAlpha = "panel_background_bottom_alpha"
        case lightThemeEnabled = "light_theme_enabled"
        case valueScrollPreviewEnabled = "value_scroll_preview_enabled"
        case longProgressCard = "long_progress_card"
        case nativeRollingNumber = "native_rolling_number"
        case iconThemeSwap = "icon_theme_swap"
        case iconNoBorder = "icon_no_border"
        case cardTitleFontSize = "card_title_font_size"
        case cardTitleSharpGrotesk = "card_title_sharp_grotesk"
        case updateAutoCheck = "update_auto_check"
        case cockpitAppId = "cockpit_app_id"
        case workbuddyAutoCheckin = "workbuddy_auto_checkin"
        case workbuddyAccounts = "workbuddy_accounts"
        case traeAccounts = "trae_accounts"
        case zcodeAccounts = "zcode_accounts"
        case codexAccounts = "codex_accounts"
        case menuBarVisible = "menubar_visible"
        case panelCardVisible = "panel_card_visible"
        case panelUsageVisible = "panel_usage_visible"
        case floatingPanelWidth = "floating_panel_width"
        case floatingPanelHeight = "floating_panel_height"
    }

    // 仅解码用的 legacy 字段（旧版统一 "decimals"，新版按服务拆分；读取兼容两者；
    // balanceCardNewMode = 长进度卡片改名前的旧键；panelMaskOpacity = 「面板背景色」前的强度滑杆旧键）
    private enum LegacyKeys: String, CodingKey {
        case decimals, balanceCardNewMode = "balance_card_new_mode"
        case panelGradientEnabled = "panel_gradient_enabled"
        case panelMaskOpacity = "panel_mask_opacity"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacyContainer = try decoder.container(keyedBy: LegacyKeys.self)
        let legacy = try legacyContainer.decodeIfPresent(Int.self, forKey: .decimals)

        deepseekApiKey = try c.decodeIfPresent(String.self, forKey: .deepseekApiKey) ?? ""
        deepseekCommonQuota = try c.decodeIfPresent(Double.self, forKey: .deepseekCommonQuota) ?? 0
        // refresh_interval 兼容 Double/Int（TimeInterval 解码数字字面量均 OK）
        refreshInterval = try c.decodeIfPresent(TimeInterval.self, forKey: .refreshInterval) ?? 300
        workbuddyDecimals = try c.decodeIfPresent(Int.self, forKey: .workbuddyDecimals) ?? legacy ?? 2
        traeStoragePath = try c.decodeIfPresent(String.self, forKey: .traeStoragePath) ?? ""
        traeDecimals = try c.decodeIfPresent(Int.self, forKey: .traeDecimals) ?? 0
        deepseekRefreshEnabled = try c.decodeIfPresent(Bool.self, forKey: .deepseekRefreshEnabled) ?? true
        bigmodelRefreshEnabled = try c.decodeIfPresent(Bool.self, forKey: .bigmodelRefreshEnabled) ?? true
        bigmodelTokenOverride = try c.decodeIfPresent(String.self, forKey: .bigmodelTokenOverride) ?? ""
        qwenRefreshEnabled = try c.decodeIfPresent(Bool.self, forKey: .qwenRefreshEnabled) ?? true
        qwenTicketOverride = try c.decodeIfPresent(String.self, forKey: .qwenTicketOverride) ?? ""
        traeRefreshEnabled = try c.decodeIfPresent(Bool.self, forKey: .traeRefreshEnabled) ?? true
        zcodeRefreshEnabled = try c.decodeIfPresent(Bool.self, forKey: .zcodeRefreshEnabled) ?? true
        codexRefreshEnabled = try c.decodeIfPresent(Bool.self, forKey: .codexRefreshEnabled) ?? true
        workbuddyEnabled = try c.decodeIfPresent(Bool.self, forKey: .workbuddyEnabled) ?? true
        traeAutoCheckin = try c.decodeIfPresent(Bool.self, forKey: .traeAutoCheckin) ?? true
        hideWbNickname = try c.decodeIfPresent(Bool.self, forKey: .hideWbNickname) ?? false
        // 新键 panel_background_color（`hsv:H,S,V,A`；旧 `#RRGGBBAA` 仍可读、一次性分解成 HSB）；
        // 更旧的键兼容读取：panel_mask_opacity（0…1 强度，0 = 关）→ 默认色按该强度缩放 alpha；
        // panel_gradient_enabled（布尔开关）→ 开 = 默认色 / 关 = 全透明
        if let raw = try c.decodeIfPresent(String.self, forKey: .panelBackgroundColor),
           let parsed = PanelBackgroundColor(configValue: raw) {
            panelBackgroundColor = parsed
        } else {
            let legacyOpacity: Double
            if let v = try legacyContainer.decodeIfPresent(Double.self, forKey: .panelMaskOpacity) {
                legacyOpacity = v
            } else {
                legacyOpacity = (try legacyContainer.decodeIfPresent(Bool.self, forKey: .panelGradientEnabled) ?? true) ? 1 : 0
            }
            var migrated = PanelBackgroundColor.default
            migrated.alpha *= min(max(legacyOpacity, 0), 1)
            panelBackgroundColor = migrated
        }
        // 次背景色（2026-09-15 由「点阵背景色」+「hover 背景色」合并而来）：`hsv:H,S,V,A`。
        // 新键直读；**新键缺失时按旧键迁移**（先 heat_dot_empty_color，再 card_hover_background_color）——
        // 合并前用户调过的值不会丢，老配置升上来观感不变；两者都无 = 内置默认
        if let raw = try c.decodeIfPresent(String.self, forKey: .secondaryBackgroundColor),
           let parsed = PanelBackgroundColor(configValue: raw) {
            secondaryBackgroundColor = parsed
        } else if let raw = try c.decodeIfPresent(String.self, forKey: .legacyHeatDotEmptyColor),
                  let parsed = PanelBackgroundColor(configValue: raw) {
            secondaryBackgroundColor = parsed
        } else if let raw = try c.decodeIfPresent(String.self, forKey: .legacyCardHoverBackgroundColor),
                  let parsed = PanelBackgroundColor(configValue: raw) {
            secondaryBackgroundColor = parsed
        }
        // 主前景色（2026-09-17 新增）：键不存在 = 用内置两档（参数开放前的老行为，保持 nil）
        if let raw = try c.decodeIfPresent(String.self, forKey: .panelForegroundColor),
           let parsed = PanelBackgroundColor(configValue: raw) {
            panelForegroundColor = parsed
        }
        // 底端不透明度（2026-09-14 新增，上下两端各自可调）：新键直读；无该键时初值取
        // **与顶端同值**（= 两端同值 ⇒ 纯色遮罩，正是用户反馈的「拉满就该纯色」）——
        // 想要上下层次把底部滑杆往下拉即可。（原先的「底端 = 顶端 × 0.65」自动递减已删）
        if let v = try c.decodeIfPresent(Double.self, forKey: .panelBackgroundBottomAlpha) {
            panelBackgroundBottomAlpha = min(max(v, 0), 1)
        } else {
            panelBackgroundBottomAlpha = min(max(panelBackgroundColor.alpha, 0), 1)
        }
        // ⚠️ 2026-09-22 随「便签黄」出厂默认固化：缺省由 false 改 true（与属性默认同源）
        lightThemeEnabled = try c.decodeIfPresent(Bool.self, forKey: .lightThemeEnabled) ?? true
        valueScrollPreviewEnabled = try c.decodeIfPresent(Bool.self, forKey: .valueScrollPreviewEnabled) ?? false
        updateAutoCheck = try c.decodeIfPresent(Bool.self, forKey: .updateAutoCheck) ?? true
        // 新键 long_progress_card；旧键 balance_card_new_mode 兼容读取（改名不丢已存开关值）
        longProgressCard = try c.decodeIfPresent(Bool.self, forKey: .longProgressCard)
            ?? decoder.container(keyedBy: LegacyKeys.self)
                .decodeIfPresent(Bool.self, forKey: .balanceCardNewMode)
            ?? false
        // 结构未变时数值滚动是否交给原生引擎（2026-09-20 新增）：老配置缺键 → 关（既有观感）
        nativeRollingNumber = try c.decodeIfPresent(Bool.self, forKey: .nativeRollingNumber) ?? false
        // ⚠️ 以下四项的**解码兜底**必须与属性默认值逐字一致（2026-09-17 出厂默认固化那次一并改的）——
        // 兜底写在 init 里、属性默认写在声明处，两处一旦漂移，「旧配置缺键」与「新装」就会长得不一样
        iconThemeSwap = try c.decodeIfPresent(Bool.self, forKey: .iconThemeSwap) ?? false
        iconNoBorder = try c.decodeIfPresent(Bool.self, forKey: .iconNoBorder) ?? true
        // 主标题字号：夹回取值域（滑杆同域 10…16），旧值/越界值不会顶歪滑杆
        cardTitleFontSize = min(max(try c.decodeIfPresent(Double.self, forKey: .cardTitleFontSize) ?? 13.5, 10), 16)
        cardTitleSharpGrotesk = try c.decodeIfPresent(Bool.self, forKey: .cardTitleSharpGrotesk) ?? true
        // 滑移时长口径 / 滚动时间曲线（2026-09-16 新增）2026-09-17 已固化：配置不再读写
        // 主副标题行距系数（SF/SG）已固化（2026-09-15）：真值在 BalancePanelView 的常量里，配置不再读写
        cockpitAppId = try c.decodeIfPresent(String.self, forKey: .cockpitAppId) ?? "com.jlcodes.cockpit-tools"
        cockpitAppId = cockpitAppId.isEmpty ? "com.jlcodes.cockpit-tools" : cockpitAppId
        workbuddyAutoCheckin = try c.decodeIfPresent(Bool.self, forKey: .workbuddyAutoCheckin) ?? true
        // 多号账号：过滤掉 token/uid 为空的占位项
        workbuddyAccounts = (try c.decodeIfPresent([WBAccount].self, forKey: .workbuddyAccounts) ?? [])
            .filter { !$0.token.isEmpty && !$0.uid.isEmpty }
        // TRAE 多号账号：过滤掉 uid/authInfo 为空的占位项
        traeAccounts = (try c.decodeIfPresent([TraeAccount].self, forKey: .traeAccounts) ?? [])
            .filter { !$0.uid.isEmpty && !$0.encryptedAuthInfo.isEmpty }
        // ZCode 多号账号：过滤掉 uid/token 为空的占位项
        zcodeAccounts = (try c.decodeIfPresent([ZCodeAccount].self, forKey: .zcodeAccounts) ?? [])
            .filter { !$0.uid.isEmpty && !$0.token.isEmpty }
        codexAccounts = (try c.decodeIfPresent([CodexAccount].self, forKey: .codexAccounts) ?? [])
            .filter { !$0.uid.isEmpty && !$0.token.isEmpty && !$0.email.isEmpty }
        // 菜单栏条目可见性（缺省为空字典，未记录的条目走默认值逻辑）
        menuBarVisible = try c.decodeIfPresent([String: Bool].self, forKey: .menuBarVisible) ?? [:]
        // 面板余额卡片可见性（缺省为空字典，未记录的平台默认显示）
        panelCardVisible = try c.decodeIfPresent([String: Bool].self, forKey: .panelCardVisible) ?? [:]
        // 面板用量行可见性（缺省为空字典，未记录的平台默认显示）
        panelUsageVisible = try c.decodeIfPresent([String: Bool].self, forKey: .panelUsageVisible) ?? [:]
        floatingPanelWidth = try c.decodeIfPresent(Double.self, forKey: .floatingPanelWidth) ?? 0
        floatingPanelHeight = try c.decodeIfPresent(Double.self, forKey: .floatingPanelHeight) ?? 0
    }

    /// Keychain 写失败时的兜底开关（ConfigStore.save 独家使用，仅主线程）：
    /// true = 本次编码把 7 个凭据字段一并写进 JSON，防止凭据仅存内存；
    /// 正常路径恒 false——凭据只进钥匙串（CredentialVault），config.json 不落明文。
    static var emergencyPlaintextFallback = false

    /// 自定义编码：凭据字段（deepseekApiKey / bigmodelTokenOverride / qwenTicketOverride /
    /// 四平台 accounts）默认不写入 JSON，由 CredentialVault 走钥匙串；
    /// init(from:) 仍照常解码这些键（legacy 明文配置升级兼容）。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deepseekCommonQuota, forKey: .deepseekCommonQuota)
        try c.encode(refreshInterval, forKey: .refreshInterval)
        try c.encode(workbuddyDecimals, forKey: .workbuddyDecimals)
        try c.encode(traeStoragePath, forKey: .traeStoragePath)
        try c.encode(traeDecimals, forKey: .traeDecimals)
        try c.encode(deepseekRefreshEnabled, forKey: .deepseekRefreshEnabled)
        try c.encode(bigmodelRefreshEnabled, forKey: .bigmodelRefreshEnabled)
        try c.encode(qwenRefreshEnabled, forKey: .qwenRefreshEnabled)
        try c.encode(traeRefreshEnabled, forKey: .traeRefreshEnabled)
        try c.encode(zcodeRefreshEnabled, forKey: .zcodeRefreshEnabled)
        try c.encode(codexRefreshEnabled, forKey: .codexRefreshEnabled)
        try c.encode(workbuddyEnabled, forKey: .workbuddyEnabled)
        try c.encode(traeAutoCheckin, forKey: .traeAutoCheckin)
        try c.encode(hideWbNickname, forKey: .hideWbNickname)
        try c.encode(panelBackgroundColor.configValue, forKey: .panelBackgroundColor)
        try c.encode(secondaryBackgroundColor.configValue, forKey: .secondaryBackgroundColor)
        // 主前景色：**只在用户设过时才写**（nil = 内置两档，键保持不存在 ⇒ 新装机器走内置）
        try c.encodeIfPresent(panelForegroundColor?.configValue, forKey: .panelForegroundColor)
        try c.encode(panelBackgroundBottomAlpha, forKey: .panelBackgroundBottomAlpha)
        try c.encode(lightThemeEnabled, forKey: .lightThemeEnabled)
        try c.encode(valueScrollPreviewEnabled, forKey: .valueScrollPreviewEnabled)
        try c.encode(updateAutoCheck, forKey: .updateAutoCheck)
        try c.encode(longProgressCard, forKey: .longProgressCard)
        try c.encode(nativeRollingNumber, forKey: .nativeRollingNumber)
        try c.encode(iconThemeSwap, forKey: .iconThemeSwap)
        try c.encode(iconNoBorder, forKey: .iconNoBorder)
        try c.encode(cardTitleFontSize, forKey: .cardTitleFontSize)
        try c.encode(cardTitleSharpGrotesk, forKey: .cardTitleSharpGrotesk)
        // 滑移时长 / 时间曲线已固化（2026-09-17）：不再落盘（与行距系数同款）
        try c.encode(cockpitAppId, forKey: .cockpitAppId)
        try c.encode(workbuddyAutoCheckin, forKey: .workbuddyAutoCheckin)
        try c.encode(menuBarVisible, forKey: .menuBarVisible)
        try c.encode(panelCardVisible, forKey: .panelCardVisible)
        try c.encode(panelUsageVisible, forKey: .panelUsageVisible)
        try c.encode(floatingPanelWidth, forKey: .floatingPanelWidth)
        try c.encode(floatingPanelHeight, forKey: .floatingPanelHeight)
        guard AppConfig.emergencyPlaintextFallback else { return }
        try c.encode(deepseekApiKey, forKey: .deepseekApiKey)
        try c.encode(bigmodelTokenOverride, forKey: .bigmodelTokenOverride)
        try c.encode(qwenTicketOverride, forKey: .qwenTicketOverride)
        try c.encode(workbuddyAccounts, forKey: .workbuddyAccounts)
        try c.encode(traeAccounts, forKey: .traeAccounts)
        try c.encode(zcodeAccounts, forKey: .zcodeAccounts)
        try c.encode(codexAccounts, forKey: .codexAccounts)
    }
}

// MARK: - 加载 / 保存

/// 应用在用户目录中的持久化数据位置。
/// 配置和缓存不放在 .app 旁边，避免移动或更新 App 时丢失用户数据。
enum AppDataStore {
    static let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.local.ibalance"

    static var applicationSupportURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                             in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        return base.appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    static var configURL: URL {
        applicationSupportURL.appendingPathComponent("config.json")
    }

    static var cacheURL: URL {
        applicationSupportURL.appendingPathComponent("cache.json")
    }

    static var usageURL: URL {
        applicationSupportURL.appendingPathComponent("usage.json")
    }

    /// 旧版本把文件放在 .app 同目录；只在新位置没有对应文件时复制一次。
    static func legacyURL(for filename: String) -> URL {
        URL(fileURLWithPath: Bundle.main.bundlePath)
            .deletingLastPathComponent()
            .appendingPathComponent(filename)
    }

    static func prepareDirectory() {
        let fm = FileManager.default
        try? fm.createDirectory(at: applicationSupportURL, withIntermediateDirectories: true)
        // 配置包含 API Key / token，目录只允许当前用户访问。
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: applicationSupportURL.path)
    }

    /// 将旧版同目录文件迁移到 Application Support，保留旧文件作为可恢复副本。
    @discardableResult
    static func migrateIfNeeded(filename: String) -> Bool {
        let destination: URL
        switch filename {
        case "config.json": destination = configURL
        case "cache.json": destination = cacheURL
        case "usage.json": destination = usageURL
        default: return false
        }
        let source = legacyURL(for: filename)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path),
              fm.fileExists(atPath: source.path) else { return false }
        prepareDirectory()
        do {
            try fm.copyItem(at: source, to: destination)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return true
        } catch {
            return false
        }
    }

    static func secureWrite(_ data: Data, to url: URL) {
        prepareDirectory()
        guard (try? data.write(to: url, options: [.atomic])) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

enum ConfigStore {
    /// 优先 Application Support 中的用户配置，其次迁移旧版同目录配置，最后使用 Resources 默认值。
    /// 凭据（7 个敏感字段）从钥匙串合并（命中优先），config.json 里的 legacy 明文自动迁入并清洗。
    static func load() -> AppConfig {
        AppDataStore.prepareDirectory()
        AppDataStore.migrateIfNeeded(filename: "config.json")
        let resConfig = Bundle.main.url(forResource: "config", withExtension: "json")
        let url = FileManager.default.fileExists(atPath: AppDataStore.configURL.path)
            ? AppDataStore.configURL
            : resConfig
        var cfg = AppConfig()
        var shouldPersist = false
        if let url,
           let data = try? Data(contentsOf: url),
           let cfg2 = try? JSONDecoder().decode(AppConfig.self, from: data) {
            cfg = cfg2
            // 首次使用 Resources 默认配置时也落到稳定路径，后续更新 App 不会覆盖用户设置。
            shouldPersist = url != AppDataStore.configURL
        }
        if cfg.traeStoragePath.isEmpty { cfg.traeStoragePath = detectTraeStoragePath() }
        // 凭据合并：keychain 命中优先；发现 legacy 明文 → 迁入钥匙串并立即 save 清洗 JSON
        let migrated = CredentialVault.merge(into: &cfg)
        if shouldPersist || migrated { save(cfg) }
        return cfg
    }

    /// 写回 Application Support 中的 config.json。
    /// 凭据先写钥匙串（CredentialVault.persist，空值=删项）；
    /// 钥匙串写失败或本会话读挂起 → 本次 JSON 保留明文兜底（emergencyPlaintextFallback），
    /// 错误日志可见，下次加载自动重试迁移——不静默丢数据。
    static func save(_ config: AppConfig) {
        let keychainOK = !CredentialVault.writeSuspended && CredentialVault.persist(config)
        AppConfig.emergencyPlaintextFallback = !keychainOK
        defer { AppConfig.emergencyPlaintextFallback = false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let out = try? encoder.encode(config) else { return }
        AppDataStore.secureWrite(out, to: AppDataStore.configURL)
    }
}

/// 自动探测 TRAE storage.json 路径。
/// 扫描 ~/Library/Application Support/ 下以 "TRAE" 开头的目录，
/// 检查是否存在 User/globalStorage/storage.json，返回第一个匹配。
func detectTraeStoragePath() -> String {
    let appSupport = NSHomeDirectory() + "/Library/Application Support"
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: appSupport) else {
        return ""
    }
    let candidates = entries.filter { $0.lowercased().hasPrefix("trae") }.sorted()
    for dir in candidates {
        let path = "\(appSupport)/\(dir)/User/globalStorage/storage.json"
        if FileManager.default.fileExists(atPath: path) {
            return path
        }
    }
    return ""
}

/// UserDefaults key 收口：签到相关 key 的拼接统一走这里，避免字符串字面量散落各处。
/// ⚠️ 字符串格式与历史版本必须完全一致，否则已落盘的签到日期/连签/历史数据会失联。
enum UDKey {
    // WorkBuddy 签到（per-uid）
    static func wbCheckinDate(_ uid: String) -> String { "wb_checkin_date_\(uid)" }
    static func wbCheckinStreak(_ uid: String) -> String { "wb_checkin_streak_\(uid)" }
    static func wbCheckinReward(_ uid: String) -> String { "wb_checkin_reward_\(uid)" }
    /// 该 WB 账号凭据已永久失效（refresh token 被服务端撤销/轮换掉），需要重新登录后再导入。
    /// 置位后刷新循环跳过它、且不把它计入「刷新失败」——否则面板会永久显示 WorkBuddy 失败。
    /// 清除时机：重新导入（`importWbFromAuthFile`）或该号重新成为当前账号并拿到新票。
    static func wbNeedsLogin(_ uid: String) -> String { "wb_needs_login_\(uid)" }
    /// claim 失败标记（Bool）
    static func wbCheckinFailed(_ uid: String) -> String { "wb_checkin_failed_\(uid)" }
    static func wbCheckinFailDate(_ uid: String) -> String { "wb_checkin_failed_date_\(uid)" }
    static func wbCheckinHistory(_ uid: String) -> String { "wb_checkin_history_\(uid)" }
    /// 错峰就绪时间戳（"日期|秒级时间戳"）
    static func wbCheckinReady(_ uid: String) -> String { "wb_checkin_ready_\(uid)" }
    static var wbLastCheckinTime: String { "wb_last_checkin_time" }
    static var wbStatusFillDate: String { "wb_status_fill_date" }

    // TRAE 签到（per-uid）
    static func traeCheckinDate(_ uid: String) -> String { "trae_checkin_date_\(uid)" }
    static func traeCheckinStreak(_ uid: String) -> String { "trae_checkin_streak_\(uid)" }
    static func traeCheckinReward(_ uid: String) -> String { "trae_checkin_reward_\(uid)" }
    static func traeCheckinFailDate(_ uid: String) -> String { "trae_checkin_failed_date_\(uid)" }
    static func traeCheckinHistory(_ uid: String) -> String { "trae_checkin_history_\(uid)" }
    static func traeLastCheckinTime(_ uid: String) -> String { "trae_last_checkin_time_\(uid)" }
    /// status 接口连续失败计数（递增退避用）
    static func traeStatusFailCount(_ uid: String) -> String { "trae_status_fail_count_\(uid)" }
    static func traeCheckinReady(_ uid: String) -> String { "trae_checkin_ready_\(uid)" }
    /// claim 失败标记（Bool）
    static func traeCheckinFailed(_ uid: String) -> String { "trae_checkin_failed_\(uid)" }
    /// 当日风控标记（claim 返回 9074/操作太频繁 → 角标橙黄、统计计「风控」不计「失败」）
    static func traeCheckinRiskDate(_ uid: String) -> String { "trae_checkin_risk_date_\(uid)" }
    /// 风控日手动重试计数（"日期|次数"；手动签到对风控账号放行 claim 的每日额度）
    static func traeManualRetryCount(_ uid: String) -> String { "trae_manual_retry_count_\(uid)" }
    /// claim 失败后的下次重试时间（Date）
    static func traeNextRetryTime(_ uid: String) -> String { "trae_next_retry_time_\(uid)" }
    /// status 查询失败后的退避截止时间（Date）
    static func traeStatusRetry(_ uid: String) -> String { "trae_status_retry_\(uid)" }
    static var traeStatusFillDate: String { "trae_status_fill_date" }

    // 面板区块折叠状态（Bool，用量标题胶囊点击切换）
    // ⚠️ 原 settingsSectionCollapsed 随面板「设置」板块 2026-09-12 移除、原 actionsSectionCollapsed
    // （"panel_actions_section_collapsed"）随「操作」板块 2026-09-13 移除 —— 两个键的定义与读写点都已删净，
    // 只余用量一块，故本组只剩它一个（UserDefaults 里的历史值留着无害）
    static var usageSectionCollapsed: String { "panel_usage_section_collapsed" }
    /// 余额平台卡片的显示顺序（[String]，由面板拖拽更新）
    static var balancePlatformOrder: String { "panel_balance_platform_order" }
    /// header 图标按钮顺序（[String] id，header 图标 ⌘+拖动换位落盘）
    static var headerButtonOrder: String { "panel_header_button_order" }
    /// 热力点阵峰值色相/饱和/明度（Double 0..1，设置窗口「主题外观」滑杆写入，Palette 读写）
    static var heatDotHue: String { "heat_dot_hue" }
    static var heatDotSaturation: String { "heat_dot_saturation" }
    static var heatDotBrightness: String { "heat_dot_brightness" }
    /// 「主题预设」列表（String = [ThemePreset] 的 JSON 串，设置窗口「主题外观」页顶部
    /// 「保存」写入；读写见 ThemePresetStore）
    static var themePresets: String { "theme_presets" }
    /// 最后一次「应用」的主题预设 id（2026-09-22 新增）：**自动保存**写回的目标 ——
    /// 改任何外观参数都会把当前外观写进这枚自建预设（内置六枚写不进，只记「已修改」）。
    /// 只记 id（值以 `theme_presets` / 内置常量为准），切号 / 换机不影响它
    static var appliedThemePresetID: String { "applied_theme_preset_id" }
    /// 「主题预设」的编辑状态（String = `ThemePresetEditStore.State` 的 JSON 串）：
    /// 「已修改」标记集合 + 每枚预设的本值，读写见 ThemePresetEditStore
    static var themePresetEditState: String { "theme_preset_edit_state" }

    // 3D 硬币（CoinDemo）：设置窗口「3D 硬币」pane 整页参数自动保存，下次打开还原（读写见 CoinSettings）
    /// Preset（Int = CoinPreset.rawValue：0 = GHO 无色场 / 1 = sGHO 启用色场）
    static var coinPreset: String { "coin_preset" }
    /// Appearance（Int = CoinAppearance.rawValue：0 = Default 材质渲染 / 1 = Outline 线稿）
    static var coinAppearance: String { "coin_appearance" }
    /// Coin color（"#RRGGBB"）
    static var coinMaterialColor: String { "coin_material_color" }
    /// lowerField 色场颜色（"#RRGGBB"）：硬币盖面下方那层渐变色场（sgho 默认紫）
    static var coinFieldColor: String { "coin_field_color" }
    /// Coin size（Double，px，CoinMetrics.sizeRange）
    static var coinSize: String { "coin_size" }
    /// Panel coin size（Double，pt，CoinMetrics.panelSizeRange）——主面板 Token 板块里
    /// 那枚内嵌硬币的直径，与弹窗的 Coin size 相互独立
    static var coinPanelSize: String { "coin_panel_size" }
    /// Thickness（Double，px，CoinMetrics.thicknessRange）
    static var coinThickness: String { "coin_thickness" }
    /// Logo size（Double，**百分数** 50…125）。键名带 percent 是刻意的：早期版本把
    /// 0.5…1.25 的倍率写进过 `coin_logo_scale`（双除 100），那批值落盘是 0.x、
    /// 读回来会被夹成 50%；换成新键即作废旧值，不用写迁移
    static var coinLogoScalePercent: String { "coin_logo_scale_percent" }
    /// Logo 厚度（Double，px/160 盒）：mark 沿盖面法线挤出的深度，0 = 平贴
    static var coinMarkDepth: String { "coin_mark_depth" }
    /// Shadow opacity（Double，**百分数** 0…100）：mark 边界阴影在轮廓处的可见峰值（N 遍合成后；
    /// 遍数随值自适应，渲染封顶 98.4375%，见 CoinMetrics.markRimShadowPasses(forPeak:)）
    static var coinMarkShadowOpacity: String { "coin_mark_shadow_opacity" }
    /// Shadow spread（Double，px/160 盒 0…16）：mark 边界阴影的视觉衰减距离，0 = 整圈关断
    static var coinMarkShadowSpread: String { "coin_mark_shadow_spread" }
    /// Edge finish（Int = CoinEdgeFinish.rawValue）
    static var coinEdgeFinish: String { "coin_edge_finish" }
    /// 静止俯仰（Double，度，-180…180）
    static var coinRestingTilt: String { "coin_resting_tilt" }
    /// 静止朝向（Double，度，-180…180）
    static var coinRestingRotation: String { "coin_resting_rotation" }
    /// 点按自旋圈数（Double，1…3）
    static var coinTurns: String { "coin_turns" }
    /// Outline 线稿内部结构层级（Double，1…4）
    static var coinOutlineLevel: String { "coin_outline_level" }
    /// Outline 线稿基准线宽（Double，1…10 px）
    static var coinOutlineWidth: String { "coin_outline_width" }
    /// Logo 反色（Bool）：把 logo 与硬币面互为负形显示（原为 false，未写过即关闭）
    static var coinLogoInverted: String { "coin_logo_inverted" }
    /// 硬币是否走 GPU 渲染（Bool）。**Phase 5 的临时总开关**：Phase 2/3 的离线判据尚未通过，
    /// 所以**默认关**（走 CG 自绘）。想开不用重编：
    /// `defaults write com.local.ibalance coin_render_metal -bool true` 后重启。
    static var coinRenderMetal: String { "coin_render_metal" }
    /// 上传的 logo SVG 原文（空 = 内置 GHO 预设）
    static var coinLogoSVG: String { "coin_logo_svg" }
    /// 上传的 logo 文件名（行内展示用，空 = 内置 GHO 预设）
    static var coinLogoSVGName: String { "coin_logo_svg_name" }

    // App 自更新（GitHub Releases）：静默检查节流与「暂不」提醒抑制
    static var updateLastCheckDate: String { "update_last_check_date" }
    static var updateSnoozeDate: String { "update_snooze_date" }

    // 菜单栏状态点「小球弹跳」的五个键（menubar_bounce_*）2026-09-17 随参数固化一并移除：
    // 真值改由常量 `MenuBarBounceSettings.fixed` 给出，不再读写 UserDefaults。
    // 老版本落盘的残留值留在 defaults 里不读也不再写，无害。
}

/// 余额数值快照的磁盘缓存（cache-then-refresh）：启动时先显示上次数值再等网络刷新。
/// 只存数值与更新时间，不含任何凭据/ token；文件位于 Application Support。
struct BalanceCache: Codable {
    struct DsAmount: Codable { let symbol: String, totalRaw: String, total: Double }
    struct WbAmount: Codable { let remain: Double, total: Double }
    /// TRAE 单账号额度快照：resetAt 为订阅包 next_billing_time（套餐重置戳，0=无订阅包）
    struct TraeAmount: Codable {
        let limit: Double
        let used: Double
        let resetAt: Double

        init(limit: Double, used: Double, resetAt: Double) {
            self.limit = limit
            self.used = used
            self.resetAt = resetAt
        }

        /// 旧缓存（无 resetAt 字段）解码为 0，维持「无订阅包」显示口径
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            limit = try c.decodeIfPresent(Double.self, forKey: .limit) ?? 0
            used = try c.decodeIfPresent(Double.self, forKey: .used) ?? 0
            resetAt = try c.decodeIfPresent(Double.self, forKey: .resetAt) ?? 0
        }

        enum CodingKeys: String, CodingKey { case limit, used, resetAt }
    }
    struct ZcodeAmount: Codable { let remain: Double, total: Double, planEndsAt: TimeInterval }
    struct CodexAmount: Codable { let usedPercent: Double, resetAt: TimeInterval }

    var ds: DsAmount?
    var wb: WbAmount?
    /// ZhiPu（智谱 BigModel）可用余额（元）
    var bigmodel: Double?
    /// ZhiPu 点阵已用比：本充值周期口径（-1 = 无数据/未初始化）
    var bigmodelUsedRatio: Double = -1
    /// 周期锚点（重启后延续同一周期）：上次见到的累计入账、周期开始时的（入账、余额）
    var bigmodelInflow: Double?
    var bigmodelCycleStartInflow: Double?
    var bigmodelCycleStartBalance: Double?
    /// Qwen（千问 Token Plan）周期额度快照（重启后秒显，随下一轮刷新覆盖）
    /// weekResetAt = 周期限额重置时间戳（秒）；可选兼容旧缓存（缺字段解码为 nil）
    /// ⚠️ week* 字段名是历史命名，2026-09-24 起口径为月（详见 Services/Qwen.swift 顶部）
    struct QwenAmount: Codable { let weekRem: Double; let weekLimit: Double; let remainingDays: Int; let expireAt: Double; let weekResetAt: Double? }
    var qwen: QwenAmount?
    var wbAccounts: [String: WbAmount] = [:]
    var traeAccounts: [String: TraeAmount] = [:]
    var zcodeAccounts: [String: ZcodeAmount] = [:]
    var codexAccounts: [String: CodexAmount] = [:]
    /// 面板 footer「更新于」时间（HH:mm:ss）
    var lastUpdatedAt: String = ""
    /// 上次刷新完成时刻（秒级时间戳）：恢复面板打开的 <1min 自动刷新节流
    var lastRefreshTime: TimeInterval = 0
}

enum BalanceCacheStore {
    /// 读取上次会话的数值缓存；无文件或解码失败返回 nil（维持首启行为）
    static func load() -> BalanceCache? {
        AppDataStore.prepareDirectory()
        AppDataStore.migrateIfNeeded(filename: "cache.json")
        let cacheURL = AppDataStore.cacheURL
        guard let data = try? Data(contentsOf: cacheURL),
              let cache = try? JSONDecoder().decode(BalanceCache.self, from: data) else { return nil }
        return cache
    }

    /// 原子写回（与 ConfigStore.save 同一套约定）
    static func save(_ cache: BalanceCache) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let out = try? encoder.encode(cache) else { return }
        AppDataStore.secureWrite(out, to: AppDataStore.cacheURL)
    }
}

// MARK: - 日/周用量基线（本地差值，不依赖平台用量 API）

/// 每平台+账号记录「当日首观 / 当周首观」基线值，用量 = 基线与当前余额的差值。
/// increasing=false：数值随消耗下降（余额/剩余，如 DeepSeek/WorkBuddy/ZCode）；
/// increasing=true：数值随消耗上升（已用，如 TRAE used / Codex usedPercent）。
struct UsageBaselines: Codable {
    struct Entry: Codable {
        /// 单次观测点（时间戳 + 数值）
        struct Sample: Codable {
            var ts: Double
            var value: Double
        }
        var dayKey: String
        var dayBase: Double
        var weekKey: String
        var weekBase: Double
        /// 当天累计用量快照：yyyy-MM-dd → 用量；保留最近 60 天用于趋势统计。
        var dailyUsage: [String: Double]
        /// 余额 24h 采样历史（副标题右侧 24h 变化 + 反向跳变检测的「上一观测点」用）：
        /// 窗口 24h，**跨空窗不清空**——App 休眠后变化量跨越空窗仍是真实余额变化。
        /// 裁剪保留窗口内全部点 + 窗口外最近 1 个锚点（供查询取 ≤24h 前的基准值）
        var balanceHistory: [Sample] = []

        private enum CodingKeys: String, CodingKey {
            case dayKey, dayBase, weekKey, weekBase, dailyUsage, balanceHistory
        }

        init(dayKey: String, dayBase: Double, weekKey: String, weekBase: Double) {
            self.dayKey = dayKey
            self.dayBase = dayBase
            self.weekKey = weekKey
            self.weekBase = weekBase
            self.dailyUsage = [:]
        }

        /// 兼容旧版 usage.json：历史字段不存在时从空记录开始累计。
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            dayKey = try c.decode(String.self, forKey: .dayKey)
            dayBase = try c.decode(Double.self, forKey: .dayBase)
            weekKey = try c.decode(String.self, forKey: .weekKey)
            weekBase = try c.decode(Double.self, forKey: .weekBase)
            dailyUsage = try c.decodeIfPresent([String: Double].self, forKey: .dailyUsage) ?? [:]
            balanceHistory = try c.decodeIfPresent([Sample].self, forKey: .balanceHistory) ?? []
        }
    }
    var entries: [String: Entry] = [:]
}

enum UsageStore {
    private static var memory: UsageBaselines = load()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// 周一起始的周 key（与国内习惯一致）
    private static func weekKey(for date: Date) -> String {
        var cal = Calendar.current
        cal.firstWeekday = 2
        let start = cal.dateInterval(of: .weekOfYear, for: date)?.start ?? date
        return dayFormatter.string(from: start)
    }

    private static func load() -> UsageBaselines {
        AppDataStore.prepareDirectory()
        AppDataStore.migrateIfNeeded(filename: "usage.json")
        guard let data = try? Data(contentsOf: AppDataStore.usageURL),
              let s = try? JSONDecoder().decode(UsageBaselines.self, from: data) else { return UsageBaselines() }
        return s
    }

    private static func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let out = try? encoder.encode(memory) else { return }
        AppDataStore.secureWrite(out, to: AppDataStore.usageURL)
    }

    /// 记录一次观测：跨天/跨周重置基线为当前值。
    /// 充值（余额型上升）或重置（已用型下降）时不重置用量：检测到与上一观测点相比
    /// 的反向跳变 J，将日/周基线同步平移 J，差值序列保持「仅反映消耗」
    /// （今日/本周累计不归零，趋势图快照连续）。
    static func observe(platform: String, uid: String, value: Double, increasing: Bool) {
        let key = "\(platform):\(uid)"
        let now = Date()
        let dk = dayFormatter.string(from: now)
        let wk = weekKey(for: now)
        var e = memory.entries[key] ?? UsageBaselines.Entry(dayKey: dk, dayBase: value, weekKey: wk, weekBase: value)
        var changed = memory.entries[key] == nil

        // 反向跳变检测：余额型（值升高）或已用型（值回落）超过阈值视为充值/重置事件。
        // 优先用上一观测点（balanceHistory 末点）对比（覆盖同一刷新周期内多次小额
        // 充值的合成）；无观测记录（旧数据迁移）退回与当日基线比。
        var carry: Double = 0
        if let lastVal = e.balanceHistory.last?.value {
            carry = increasing ? lastVal - value : value - lastVal
        } else if e.dayKey == dk {
            carry = increasing ? e.dayBase - value : value - e.dayBase
        }
        if carry <= 0.01 { carry = 0 }

        if e.dayKey != dk {
            e.dayKey = dk
            e.dayBase = value
            changed = true
        } else if carry > 0 {
            e.dayBase += carry
            changed = true
        }
        if e.weekKey != wk {
            e.weekKey = wk
            e.weekBase = value
            changed = true
        } else if carry > 0 {
            e.weekBase += carry
            changed = true
        }
        if carry > 0 {
            Logger.log(.refresh, "[Usage] \(key): 反向跳变 +\(String(format: "%.2f", carry))，基线同步平移（用量不清零）")
        }

        // 当日用量快照（趋势图）：基于平移后的基线计算，继续只计真实消耗
        let todayUsage = e.dayKey == dk
            ? (increasing ? max(0, value - e.dayBase) : max(0, e.dayBase - value))
            : 0
        if todayUsage > (e.dailyUsage[dk] ?? 0) {
            e.dailyUsage[dk] = todayUsage
            changed = true
        }
        let nowTs = now.timeIntervalSince1970
        // 余额 24h 采样历史（副标题 24h 变化 + 反向跳变检测用）：窗口 24h，跨空窗不清空——
        // 变化量跨空窗仍真实；全部点超窗时只留最后一个锚点
        e.balanceHistory.append(UsageBaselines.Entry.Sample(ts: nowTs, value: value))
        if let firstIn = e.balanceHistory.firstIndex(where: { $0.ts >= nowTs - 86400 }) {
            let keepFrom = max(0, firstIn - 1)
            if keepFrom > 0 { e.balanceHistory.removeFirst(keepFrom) }
        } else if e.balanceHistory.count > 1 {
            e.balanceHistory.removeFirst(e.balanceHistory.count - 1)
        }
        changed = true
        // 控制 usage.json 体积；保留最近 60 天的各平台/账号用量历史。
        let cutoff = Calendar.current.date(byAdding: .day, value: -60, to: now) ?? now
        let cutoffKey = dayFormatter.string(from: cutoff)
        let trimmed = e.dailyUsage.filter { $0.key >= cutoffKey }
        if trimmed.count != e.dailyUsage.count {
            e.dailyUsage = trimmed
            changed = true
        }
        memory.entries[key] = e
        if changed { save() }
    }

    /// 当前日/周用量；从未观测过的账号返回 nil（行不显示）。
    /// 跨天/跨周后尚未刷新时返回宽限值（今天 0 / 本周 0）而非 nil——
    /// 否则 0 点后到下次成功刷新前，所有用量行判定为无数据，整个板块会消失。
    static func usage(platform: String, uid: String, current: Double, increasing: Bool) -> (today: Double, week: Double)? {
        guard let e = memory.entries["\(platform):\(uid)"] else { return nil }
        let now = Date()
        let today = e.dayKey == dayFormatter.string(from: now)
            ? (increasing ? max(0, current - e.dayBase) : max(0, e.dayBase - current))
            : 0
        let week = e.weekKey == weekKey(for: now)
            ? (increasing ? max(0, current - e.weekBase) : max(0, e.weekBase - current))
            : 0
        return (today, week)
    }

    /// 返回指定周（0 = 本周，1 = 上周……）周一至周日的每日用量；无记录日期填 0。
    /// 历史周直接按日期读 dailyUsage 快照，不做 weekKey 校验——weekKey 只反映
    /// 「最近一次观测所在周」，历史周数据照样可读。
    static func weeklyUsage(platform: String, uid: String, weekOffset: Int) -> [Double] {
        var cal = Calendar.current
        cal.firstWeekday = 2
        let now = Date()
        let currentStart = cal.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        guard let start = cal.date(byAdding: .day, value: -7 * max(0, weekOffset), to: currentStart),
              let e = memory.entries["\(platform):\(uid)"] else {
            return Array(repeating: 0, count: 7)
        }
        return (0..<7).map { offset in
            guard let date = cal.date(byAdding: .day, value: offset, to: start) else { return 0 }
            return e.dailyUsage[dayFormatter.string(from: date)] ?? 0
        }
    }

    /// 指定平台/账号下最早有用量快照的日期（周历史浏览深度依据）；无记录返回 nil
    static func earliestUsageDate(platform: String, uids: [String]) -> Date? {
        var earliest: Date?
        for uid in uids where !uid.isEmpty {
            guard let e = memory.entries["\(platform):\(uid)"] else { continue }
            for key in e.dailyUsage.keys {
                guard let d = dayFormatter.date(from: key) else { continue }
                if earliest == nil || d < earliest! { earliest = d }
            }
        }
        return earliest
    }

    /// 平台级汇总：全部账号的今日/本周用量对应相加（差值按账号独立计算后求和，
    /// 余额型/已用型/百分比口径不受影响）。任一账号有观测记录即返回，全部无记录返回 nil。
    static func usage(platform: String, accounts: [(uid: String, current: Double)],
                      increasing: Bool) -> (today: Double, week: Double)? {
        var today: Double = 0
        var week: Double = 0
        var any = false
        for a in accounts where !a.uid.isEmpty {
            guard let u = usage(platform: platform, uid: a.uid, current: a.current, increasing: increasing) else { continue }
            any = true
            today += u.today
            week += u.week
        }
        return any ? (today, week) : nil
    }

    /// 过去 7 日（含今天）用量：今日取实时差值（进行中含在内），前 6 个自然日读
    /// 每日快照 dailyUsage（缺天 = 0）；与「当今天」重叠的 key 跳过防双计。
    /// 账号从未观测返回 nil（同日/周口径）
    static func last7DaysUsage(platform: String, uid: String, current: Double, increasing: Bool) -> Double? {
        guard let e = memory.entries["\(platform):\(uid)"],
              let u = usage(platform: platform, uid: uid, current: current, increasing: increasing) else { return nil }
        let cal = Calendar.current
        let now = Date()
        let todayKey = dayFormatter.string(from: now)
        var sum = u.today
        for back in 1...6 {
            guard let date = cal.date(byAdding: .day, value: -back, to: now) else { continue }
            let key = dayFormatter.string(from: date)
            guard key != todayKey else { continue }
            sum += e.dailyUsage[key] ?? 0
        }
        return sum
    }

    /// 平台级过去 7 日加总：逐账号计算后求和（同 usage(platform:accounts:) 日/周加总口径）；
    /// 任一账号有观测记录即返回，全部无记录 nil
    static func last7Days(platform: String, accounts: [(uid: String, current: Double)],
                          increasing: Bool) -> Double? {
        var sum: Double = 0
        var any = false
        for a in accounts where !a.uid.isEmpty {
            guard let v = last7DaysUsage(platform: platform, uid: a.uid,
                                         current: a.current, increasing: increasing) else { continue }
            any = true
            sum += v
        }
        return any ? sum : nil
    }

    /// 过去 24h 余额/积分**变化量**（观察值口径带符号：余额型负 = 消耗、已用型正 =
    /// 消耗；方向箭头由调用方按 increasing 翻成卡片显示值口径）。
    /// 锚点 = 时间上 ≤24h 前最近的余额采样（balanceHistory，真实值含充值/签到跳变）。
    /// 采样不足 24h（2026-09-13 启用首日）时用每日消耗快照推导（用户指路用量板块
    /// 的既有数据）：今日实时消耗 + 昨日全天消耗 ×(24−已过小时)/24（假设昨日速率均匀）。
    /// ⚠️ 快照是「仅消耗」口径（observe 反向跳变平移基线），充值/签到得分不在内——
    /// 此类账号在采样积累满 24h 前方向可能失真，满 24h 后自动切回真实采样锚点。
    /// 无任何记录/零消耗恒返回 0（2026-09-13 用户指定：无数据或无变化显示右箭头 + 0，
    /// 不再隐藏——nil 通道已删）
    static func balanceChange24h(platform: String, uid: String, current: Double,
                                 increasing: Bool) -> Double {
        guard let e = memory.entries["\(platform):\(uid)"] else { return 0 }
        let now = Date()
        let cutoff = now.timeIntervalSince1970 - 86400
        if let anchor = e.balanceHistory.last(where: { $0.ts <= cutoff }) {
            return current - anchor.value
        }
        guard let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) else { return 0 }
        let todayPart = e.dailyUsage[dayFormatter.string(from: now)] ?? 0
        let yesterPart = e.dailyUsage[dayFormatter.string(from: yesterday)] ?? 0
        let dayFraction = now.timeIntervalSince1970.truncatingRemainder(dividingBy: 86400) / 86400
        let consumed = todayPart + yesterPart * (1 - dayFraction)
        return increasing ? consumed : -consumed
    }

    /// 平台级过去 24h 变化加总（无记录账号贡献 0，恒有值）
    static func balanceChange24h(platform: String, accounts: [(uid: String, current: Double)],
                                 increasing: Bool) -> Double {
        var sum: Double = 0
        for a in accounts where !a.uid.isEmpty {
            sum += balanceChange24h(platform: platform, uid: a.uid,
                                    current: a.current, increasing: increasing)
        }
        return sum
    }

    /// 平台级汇总：全部账号指定周每日用量对应相加，无记录账号贡献 0
    static func weeklyUsage(platform: String, uids: [String], weekOffset: Int) -> [Double] {
        var sum = Array(repeating: Double.zero, count: 7)
        for uid in uids where !uid.isEmpty {
            let daily = weeklyUsage(platform: platform, uid: uid, weekOffset: weekOffset)
            for i in 0..<7 where i < daily.count { sum[i] += daily[i] }
        }
        return sum
    }
}
