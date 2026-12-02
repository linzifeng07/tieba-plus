// 登录页（原 src/app/login.tsx）：WKWebView 走百度通行证 → 跳回贴吧时从
// Cookie 双存储取 BDUSS/STOKEN → /c/s/login 换账号信息 → TiebaSession.activate。
// 遮罩/错误面/帮助/关闭与触觉逐项对齐旧页；信任域名见 TiebaWebViewController
// 的同一套 + 登录额外的 tb.himg.baidu.com。
import UIKit
import WebKit

final class TiebaLoginViewController: UIViewController, TiebaNativeScreen {
  private static let loginURL: URL = {
    // 字面量 URL 构造不了就是代码写错了：precondition 大声失败，不做静默降级。
    guard let url = URL(
      string: "https://wappass.baidu.com/passport?login&u=https%3A%2F%2Ftieba.baidu.com%2Findex%2Ftbwise%2Fmine"
    ) else {
      preconditionFailure("登录 URL 字面量非法")
    }
    return url
  }()
  private static let trustedHosts = [
    "tieba.baidu.com",
    "tiebac.baidu.com",
    "c.tieba.baidu.com",
    "static.tieba.baidu.com",
    "tb1.bdstatic.com",
    "passport.baidu.com",
    "wappass.baidu.com",
    "wapp.baidu.com",
    "verify.baidu.com",
    "captcha.baidu.com",
    "tb.himg.baidu.com",
  ]
  private static let timeoutSeconds: TimeInterval = 60

  private enum Phase: Equatable {
    case loading
    case extracting
    case success
    case error(String)
    case idle
  }

  var screenTitle: String? { "登录百度账号" }
  var screenLeftBarItems: [UIBarButtonItem]? { [closeItem] }
  var screenRightBarItems: [UIBarButtonItem]? { [helpItem] }

  private lazy var closeItem: UIBarButtonItem = {
    let item = UIBarButtonItem(image: UIImage(systemName: "xmark"), style: .plain, target: nil, action: nil)
    item.accessibilityLabel = "关闭登录"
    item.primaryAction = UIAction { [weak self] _ in self?.handleClose() }
    return item
  }()
  private lazy var helpItem: UIBarButtonItem = {
    let menu = UIMenu(children: [
      UIAction(title: "手动输入 BDUSS / Cookie", image: UIImage(systemName: "key.fill")) { [weak self] _ in
        self?.handleManualCookieLogin()
      },
      UIAction(title: "清空网页缓存并重试", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
        self?.handleRetry()
      },
      UIAction(title: "登录帮助", image: UIImage(systemName: "questionmark.circle")) { [weak self] _ in
        self?.handleHelp()
      },
    ])
    let item = UIBarButtonItem(
      image: UIImage(systemName: "ellipsis.circle"),
      menu: menu
    )
    item.accessibilityLabel = "更多登录选项"
    return item
  }()

  private let webView: WKWebView
  private let overlay = TiebaStateContentView()
  private let noticeDivider = UIView()
  private let noticeRow = UIStackView()
  private let noticeLabel = UILabel()

  private var phase: Phase = .loading {
    didSet {
      guard phase != oldValue else { return }
      applyPhase()
    }
  }
  private var loginProcessed = false
  private var hasVisitedPassport = false
  private var didFinishRedirectLoad = false
  private var didPerformInitialLoad = false
  nonisolated(unsafe) private var timeoutTask: Task<Void, Never>?
  /// 提取阶段任务（等 Cookie + 激活）：页面关闭时取消，避免挂起等待泄漏。
  nonisolated(unsafe) private var loginTask: Task<Void, Never>?
  /// CookieStore 变更观察者（提取阶段挂上，收尾/取消时摘除）。
  private var cookieObserver: TiebaLoginCookieObserver?
  /// 挂起等 cookiesDidChange 的等待者：线程安全容器，自身 deinit 自动放行，避免 continuation 泄漏或依赖 isolated deinit。
  private let cookieWaiters = TiebaLoginCookieWaiterBox()
  /// 未决 JS 弹窗（alert/confirm/prompt）的兜底注册表：页面关闭/释放前统一释放，
  /// 防止 WebKit 因 completionHandler 未调用抛出 NSInternalInconsistencyException 闪退。
  private let pendingJSPanels = TiebaWebJSPanelRegistry()

  init() {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.allowsInlineMediaPlayback = false
    configuration.mediaTypesRequiringUserActionForPlayback = .all
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    // iPadOS 上 defaultWebpagePreferences.preferredContentMode 默认为 .recommended（即桌面模式），
    // 会导致百度通行证/贴吧重定向和 Cookie 域行为偏离移动端；必须显式锁定 .mobile。
    configuration.defaultWebpagePreferences.preferredContentMode = .mobile
    webView = WKWebView(frame: .zero, configuration: configuration)
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    loginTask?.cancel()
    timeoutTask?.cancel()
    cookieWaiters.resumeAll()
    pendingJSPanels.cancelAll()
  }

  // MARK: - 生命周期

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    webView.navigationDelegate = self
    webView.uiDelegate = self
    // 旧页显式 UA（非默认 WKWebView 串）。
    webView.customUserAgent =
      "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"

    webView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(webView)
    overlay.translatesAutoresizingMaskIntoConstraints = false
    overlay.isDark = TiebaChromeTheme.current.dark
    overlay.onButtonPress = { [weak self] id in
      if id == "retry" { self?.handleRetry() } else if id == "close" { self?.handleClose() }
    }
    view.addSubview(overlay)
    buildNotice()
    NSLayoutConstraint.activate([
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      webView.topAnchor.constraint(equalTo: view.topAnchor),
      webView.bottomAnchor.constraint(equalTo: noticeDivider.topAnchor),
      overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      overlay.topAnchor.constraint(equalTo: view.topAnchor),
      overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      noticeRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      noticeRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      noticeRow.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
    ])
    applyPhase()
    startTimeout()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !didPerformInitialLoad else { return }
    didPerformInitialLoad = true
    loadFreshLoginPage()
  }

  /// 先清理 WebKit 中旧的百度登录 Cookie，再加载通行证页：
  /// 避免重新登录/换号时 WebKit 带着过期 BDUSS/STOKEN 直接被重定向回贴吧并提取到失效凭据。
  private func loadFreshLoginPage() {
    hasVisitedPassport = false
    didFinishRedirectLoad = false
    Task { @MainActor [weak self] in
      await Self.clearStaleAuthCookiesWithTimeout()
      guard let self else { return }
      var request = URLRequest(url: Self.loginURL)
      request.cachePolicy = .reloadIgnoringLocalCacheData
      self.webView.load(request)
    }
  }

  private static func clearStaleAuthCookiesWithTimeout() async {
    @MainActor
    final class ClearGate {
      private var continuation: CheckedContinuation<Void, Never>?
      init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
      }
      func finish() {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume()
      }
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let gate = ClearGate(continuation)
      var clearTask: Task<Void, Never>?
      let timeoutTask = Task { @MainActor in
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        clearTask?.cancel()
        gate.finish()
      }
      clearTask = Task { @MainActor in
        await TiebaCookieStore.clearBaiduAuthCookiesInWebKit()
        timeoutTask.cancel()
        gate.finish()
      }
    }
  }

  /// 页面被关闭（收起转场结束）：提取任务、超时安全网、未决 JS 弹窗回调与 WebView 代理
  /// 一起清理——避免回调落到已关闭页面上或触发 WebKit completionHandler 异常。
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    let dismissing = isBeingDismissed
      || (parent?.isBeingDismissed ?? false)
      || (navigationController?.isBeingDismissed ?? false)
      || presentingViewController == nil
    guard dismissing else { return }
    cancelLoginTask()
    timeoutTask?.cancel()
    pendingJSPanels.cancelAll()
    webView.navigationDelegate = nil
    webView.uiDelegate = nil
  }

  // MARK: - 底部安全说明

  private func buildNotice() {
    noticeDivider.backgroundColor = .separator
    noticeDivider.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(noticeDivider)
    let icon = UIImageView(image: UIImage(systemName: "lock.shield.fill"))
    icon.tintColor = .secondaryLabel
    icon.contentMode = .scaleAspectFit
    icon.translatesAutoresizingMaskIntoConstraints = false
    noticeLabel.text = "登录凭据仅保存在本机安全存储（Keychain）与 Cookie 存储中，仅用于请求百度接口。"
    noticeLabel.font = TiebaSimpleText.uiFont(style: .caption1)
    noticeLabel.textColor = .secondaryLabel
    noticeLabel.numberOfLines = 0
    noticeRow.axis = .horizontal
    noticeRow.alignment = .center
    noticeRow.spacing = 8
    noticeRow.addArrangedSubview(icon)
    noticeRow.addArrangedSubview(noticeLabel)
    noticeRow.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(noticeRow)
    NSLayoutConstraint.activate([
      noticeDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      noticeDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      noticeDivider.bottomAnchor.constraint(equalTo: noticeRow.topAnchor, constant: -12),
      // 1px 分隔线：displayScale 取本 VC 的 trait（UIScreen.main 自 iOS 26 废弃）。
      noticeDivider.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)),
      icon.widthAnchor.constraint(equalToConstant: 14),
      icon.heightAnchor.constraint(equalToConstant: 14),
    ])
  }

  // MARK: - 状态遮罩

  private func applyPhase() {
    // 只有终态（成功/失败）与 .idle 停表：提取阶段要留着 60s 安全网——Cookie 永不到
    // 时不能一直停在"正在获取用户信息"；而 .idle 是用户正在通行证页填表（输验证码、
    // 等短信、调密码管理器），没有任何机器驱动的进展可等，超时只会把表单连同已输入
    // 内容一起盖掉（走查 D14-1）——所以这里就停表，不靠调用点记得别开。
    switch phase {
    case .success, .error, .idle:
      timeoutTask?.cancel()
    default:
      break
    }
    let tint = TiebaChromeTheme.current.tint
    overlay.spinnerColor = tint
    overlay.showsSpinner = false
    overlay.imageName = nil
    overlay.imageSize = nil
    overlay.imageColor = nil
    overlay.text = nil
    overlay.secondaryText = nil
    overlay.secondaryStyle = "subheadline"
    overlay.buttons = []
    overlay.backgroundColor = .clear

    switch phase {
    case .loading:
      overlay.showsSpinner = true
      overlay.secondaryText = "正在加载登录页面..."
    case .extracting:
      overlay.showsSpinner = true
      overlay.secondaryText = "正在获取用户信息..."
    case .success:
      overlay.imageName = "checkmark.circle.fill"
      overlay.imageColor = .systemGreen
      overlay.imageSize = 56
      overlay.text = "登录成功"
      overlay.textStyle = "title3"
      overlay.textWeight = "semibold"
    case .error(let message):
      overlay.imageName = "exclamationmark.triangle"
      overlay.text = "登录失败"
      overlay.textStyle = "headline"
      overlay.secondaryText = message
      overlay.buttons = [
        TiebaStateButton(raw: [
          "id": "retry", "title": "重新加载", "icon": "arrow.clockwise",
          "style": "borderedProminent", "color": TiebaFormListView.hexString(from: tint),
          "large": true, "fullWidth": true,
        ]),
        TiebaStateButton(raw: ["id": "close", "title": "返回", "style": "bordered", "large": true, "fullWidth": true]),
      ]
      overlay.backgroundColor = .systemBackground
    case .idle:
      break
    }
    let hidesWebView = phase == .loading || phase == .extracting || phase == .success
    webView.alpha = hidesWebView ? 0 : 1
    overlay.isHidden = phase == .idle
  }

  // MARK: - 超时

  private func startTimeout() {
    timeoutTask?.cancel()
    timeoutTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(Self.timeoutSeconds * 1_000_000_000))
      guard !Task.isCancelled, let self else { return }
      // 终态不覆盖；提取阶段（loginProcessed 已置位）同样要有安全网；.idle = 用户填表，
      // 这一拍已经不该再报超时（applyPhase 已停表，这里是兜底：任务可能在相位切换前
      // 就已排上队）。走查 D14-1。
      switch self.phase {
      case .success, .error, .idle: return
      default: break
      }
      self.phase = .error("登录超时，请在页面中完成百度账号登录后重试")
      TiebaSceneHaptics.fire("action-fail")
      // 超时是终态：把还在等 Cookie 的提取任务一并停掉（先放行等待者再取消）。
      self.cancelLoginTask()
    }
  }

  // MARK: - 登录检测

  private func isLoginRedirect(_ url: String) -> Bool {
    if url.hasPrefix("https://tieba.baidu.com/index/tbwise/")
      || url.hasPrefix("https://tiebac.baidu.com/index/tbwise/")
    {
      return true
    }
    // iPadOS 或百度改版时通行证登录后可能直接跳回 tieba.baidu.com 首页或其他子路径；
    // 只要已进入过通行证页，跳回贴吧主域（排除验证码页）同样视为登录完成回调。
    guard hasVisitedPassport,
      let components = URLComponents(string: url),
      let host = components.host?.lowercased(),
      host == "tieba.baidu.com" || host == "tiebac.baidu.com"
    else {
      return false
    }
    let path = components.path.lowercased()
    return !path.contains("captcha") && !path.contains("vcode") && !path.contains("passport")
  }

  private static func isPassportOrVerificationURL(_ url: String) -> Bool {
    url.contains("passport.baidu.com")
      || url.contains("wappass.baidu.com")
      || url.contains("verify.baidu.com")
      || url.contains("captcha.baidu.com")
  }

  private func handleNavigation(_ rawURL: String, didFinish: Bool = false) {
    let url = rawURL
    if Self.isPassportOrVerificationURL(url) {
      hasVisitedPassport = true
    }
    if isLoginRedirect(url) {
      if didFinish {
        didFinishRedirectLoad = true
        resumeCookieWaiters()
      }
      if !loginProcessed {
        loginProcessed = true
        // 提取阶段重启 60s 安全网（不再在进入提取时取消：等 Cookie 必须可被兜住）。
        startTimeout()
        phase = .extracting
        TiebaSceneHaptics.fire("press")
        cancelLoginTask()
        loginTask = Task { @MainActor in await processLogin() }
      }
    } else if phase == .loading, Self.isPassportOrVerificationURL(url) {
      // 进入用户填表相位：applyPhase 停掉 .loading 那次计时且不再开新表（走查 D14-1）。
      phase = .idle
    }
  }

  /// 用 WKHTTPCookieStoreObserver + 定时兜底轮询等待「新 BDUSS + 贴吧域 STOKEN」齐备：
  /// 1) 避免在 decidePolicyFor（tieba.baidu.com 响应尚未到达前）抢先拿到泛域 .baidu.com 的旧 STOKEN；
  /// 2) 兼容 iPadOS WebKit ITP 下偶发只写 BDUSS_BFESS 或 cookiesDidChange 漏通知的情况。
  private func processLogin() async {
    let store = webView.configuration.websiteDataStore.httpCookieStore
    let observer = TiebaLoginCookieObserver { [weak self] in
      self?.resumeCookieWaiters()
    }
    cookieObserver = observer
    store.add(observer)
    let pollTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 400_000_000)
        self?.resumeCookieWaiters()
      }
    }
    defer {
      pollTask.cancel()
      store.remove(observer)
      if cookieObserver === observer { cookieObserver = nil }
      resumeCookieWaiters()
    }

    var extracted = await Self.extractLoginCookies()
    var redirectFinishedAt: Date?
    while !Task.isCancelled {
      if didFinishRedirectLoad, redirectFinishedAt == nil {
        redirectFinishedAt = Date()
      }
      let hasBduss = !extracted.bduss.isEmpty
      let hasTiebaStoken = !extracted.tiebaStoken.isEmpty
      let hasAnyStoken = !extracted.stoken.isEmpty
      let waitedLongEnoughAfterFinish = redirectFinishedAt.map { Date().timeIntervalSince($0) >= 2.5 } ?? false

      if hasBduss && (hasTiebaStoken || (hasAnyStoken && waitedLongEnoughAfterFinish)) {
        break
      }
      await waitForCookieChange()
      extracted = await Self.extractLoginCookies()
    }
    guard !Task.isCancelled else { return }
    let bduss = extracted.bduss
    let stoken = extracted.tiebaStoken.isEmpty ? extracted.stoken : extracted.tiebaStoken
    guard !bduss.isEmpty else {
      fail("无法读取登录凭据（BDUSS）。\n\n请点击右上角「清空网页缓存并重试」，或尝试「手动输入 BDUSS / Cookie」。")
      return
    }
    guard !stoken.isEmpty else {
      fail("登录凭据不完整（已取得 BDUSS，STOKEN 未下发）。\n\n请点击右上角「清空网页缓存并重试」，或尝试「手动输入 BDUSS / Cookie」。")
      return
    }
    guard !Task.isCancelled else { return }
    await completeLogin(bduss: bduss, stoken: stoken, cookies: extracted.allCookies)
  }

  private func completeLogin(bduss: String, stoken: String, cookies: [String: String]) async {
    do {
      var account = try await TiebaSession.fetchLoginAccount(bduss: bduss)
      account.sToken = stoken
      var normalizedCookies = cookies
      normalizedCookies["BDUSS"] = bduss
      if !stoken.isEmpty { normalizedCookies["STOKEN"] = stoken }
      account.cookie = normalizedCookies.sorted { $0.key < $1.key }
        .map { "\($0.key)=\($0.value)" }
        .joined(separator: "; ")
      account.zid = normalizedCookies["BAIDUZID"] ?? normalizedCookies["ZID"] ?? ""
      if account.tbs.isEmpty {
        account.tbs = (try? await TiebaSession.fetchWebTbs(bduss: bduss, stoken: stoken)) ?? ""
      }
      let activated = try await TiebaSession.activate(account)
      TiebaSceneHaptics.fire("action-success")
      phase = .success
      _ = await TiebaSession.refreshProfile(uid: activated.uid)
      guard !Task.isCancelled else { return }
      handleClose()
    } catch {
      fail("登录信息提取失败：\(error.localizedDescription)")
    }
  }

  /// 等下一次 CookieStore 变更（唤醒只来自 cookiesDidChange / 轮询 / cancelLoginTask）。
  private func waitForCookieChange() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      cookieWaiters.append(continuation)
    }
  }

  private func resumeCookieWaiters() {
    cookieWaiters.resumeAll()
  }

  /// 取消提取任务前必须先放行等待者：continuation 悬着则任务与页面互相持有，
  /// 页面关闭后也永远不释放（所有取消点都走这里，不依赖 Task 自身的取消传播）。
  private func cancelLoginTask() {
    loginTask?.cancel()
    resumeCookieWaiters()
  }

  private func fail(_ message: String) {
    phase = .error(message)
    TiebaSceneHaptics.fire("action-fail")
    loginProcessed = false
  }

  private struct ExtractedCookies {
    var bduss = ""
    var stoken = ""
    var tiebaStoken = ""
    var allCookies: [String: String] = [:]
  }

  /// 优先从 WebKit 提取最新未过期 Cookie，精确区分 `tieba.baidu.com` 专属 `STOKEN`
  /// 与 `.baidu.com` 泛域 `STOKEN`，并支持 `BDUSS_BFESS` 回退。
  private static func extractLoginCookies() async -> ExtractedCookies {
    let wkList = await TiebaCookieStore.getWebKitCookies(matchingHost: "tieba.baidu.com")
    var result = ExtractedCookies()
    var merged: [String: String] = [:]
    for entry in wkList {
      let key = entry.name.uppercased()
      let val = sanitizeCookieValue(entry.value)
      guard !val.isEmpty else { continue }
      merged[key] = val
      if key == "BDUSS" {
        result.bduss = val
      } else if key == "BDUSS_BFESS", result.bduss.isEmpty {
        result.bduss = val
      } else if key == "STOKEN" {
        result.stoken = val
        if entry.domain == "tieba.baidu.com" || entry.domain == "tiebac.baidu.com" {
          result.tiebaStoken = val
        }
      }
    }
    // 若 WebKit 尚未同步完毕，补充读取 Foundation 存储（不覆盖 WebKit 已有值）。
    let foundationRaw = await TiebaCookieStore.get(urlString: "https://tieba.baidu.com", webKit: false)
    for (name, value) in foundationRaw {
      let key = name.uppercased()
      let val = sanitizeCookieValue(value)
      guard !val.isEmpty else { continue }
      if merged[key] == nil { merged[key] = val }
      if key == "BDUSS", result.bduss.isEmpty { result.bduss = val }
      if key == "BDUSS_BFESS", result.bduss.isEmpty { result.bduss = val }
      if key == "STOKEN", result.stoken.isEmpty { result.stoken = val }
    }
    result.allCookies = merged
    return result
  }

  private static func sanitizeCookieValue(_ raw: String) -> String {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
      value = String(value.dropFirst().dropLast())
    }
    return value
  }

  // MARK: - 动作

  private func handleRetry() {
    cancelLoginTask()
    loginProcessed = false
    phase = .loading
    startTimeout()
    loadFreshLoginPage()
  }

  private func handleManualCookieLogin() {
    let alert = UIAlertController(
      title: "手动导入 BDUSS / Cookie",
      message: "可直接粘贴 BDUSS 值，或包含 BDUSS=...; STOKEN=... 的完整 Cookie 串。",
      preferredStyle: .alert
    )
    alert.addTextField { field in
      field.placeholder = "粘贴 BDUSS 或完整 Cookie"
      field.autocorrectionType = .no
      field.autocapitalizationType = .none
      field.clearButtonMode = .whileEditing
    }
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "登录", style: .default) { [weak self] _ in
      guard let self, let raw = alert.textFields?.first?.text else { return }
      self.submitManualCookie(raw)
    })
    present(alert, animated: true)
  }

  private func submitManualCookie(_ rawInput: String) {
    let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    var parsed: [String: String] = [:]
    if trimmed.contains("=") {
      for part in trimmed.split(separator: ";") {
        guard let eq = part.firstIndex(of: "=") else { continue }
        let key = part[..<eq].trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let val = Self.sanitizeCookieValue(String(part[part.index(after: eq)...]))
        if !key.isEmpty, !val.isEmpty { parsed[key] = val }
      }
    }
    let bduss = parsed["BDUSS"] ?? parsed["BDUSS_BFESS"] ?? Self.sanitizeCookieValue(trimmed)
    let stoken = parsed["STOKEN"] ?? ""
    guard !bduss.isEmpty else {
      fail("未识别到有效的 BDUSS，请检查输入后重试。")
      return
    }
    cancelLoginTask()
    loginProcessed = true
    phase = .extracting
    startTimeout()
    loginTask = Task { @MainActor [weak self] in
      await self?.completeLogin(bduss: bduss, stoken: stoken, cookies: parsed)
    }
  }

  private func handleClose() {
    pendingJSPanels.cancelAll()
    // router.back()：登录页是上推表单，dismiss 即回原页面；栈底兜底切「我的」。
    if !TiebaNavigator.shared.goBack() {
      TiebaNavigator.shared.selectTab(3)
    }
  }

  private func handleHelp() {
    let alert = UIAlertController(
      title: "登录帮助",
      message: "1. 在页面中输入你的百度账号和密码\n"
        + "2. 如需验证，请按页面提示完成\n"
        + "3. 登录成功后会自动跳转至贴吧\n"
        + "4. 应用将自动获取用户信息\n\n"
        + "如自动获取失败，可能是百度安全策略所致。\n"
        + "建议重新尝试或检查网络连接。",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
    present(alert, animated: true)
  }

  static func isTrustedLoginURL(_ rawURL: String) -> Bool {
    guard let host = URLComponents(string: rawURL)?.host?.lowercased(), !host.isEmpty else {
      return false
    }
    return trustedHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
  }
}

// MARK: - WKNavigationDelegate

extension TiebaLoginViewController: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    preferences: WKWebpagePreferences,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
  ) {
    // iPadOS 强制每次导航保持移动端模式，防止通行证跳转切回桌面版。
    preferences.preferredContentMode = .mobile
    let request = navigationAction.request
    guard request.url == request.mainDocumentURL else {
      decisionHandler(.allow, preferences)  // 子资源一律放行
      return
    }
    let url = request.url?.absoluteString ?? ""
    // 旧页 onShouldStartLoadWithRequest=false：不可信顶层导航直接拦下（不外开）。
    guard Self.isTrustedLoginURL(url) else {
      decisionHandler(.cancel, preferences)
      return
    }
    if let targetFrame = navigationAction.targetFrame, !targetFrame.isMainFrame {
      decisionHandler(.allow, preferences)
      return
    }
    decisionHandler(.allow, preferences)
    handleNavigation(url)
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    handleNavigation(webView.url?.absoluteString ?? "")
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    handleNavigation(webView.url?.absoluteString ?? "", didFinish: true)
    if phase == .loading { phase = .idle }
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
    if nsError.domain == "WebKitErrorDomain", nsError.code == 101 || nsError.code == 102 { return }
    guard !loginProcessed else { return }
    phase = .error("页面加载失败，请检查网络连接后重试")
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
    if nsError.domain == "WebKitErrorDomain", nsError.code == 101 || nsError.code == 102 { return }
    guard !loginProcessed else { return }
    phase = .error("页面加载失败，请检查网络连接后重试")
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard !loginProcessed else { return }
    phase = .loading
    startTimeout()
    webView.reload()
  }
}

// MARK: - WKUIDelegate（通行证页的弹窗/alert/confirm/prompt；文案与旧包一致）

extension TiebaLoginViewController: WKUIDelegate {
  /// 百度通行证短信验证/安全验证偶发通过 target="_blank" / window.open 打开验证页，
  /// 在可信域名内就地加载，防止弹窗白屏或卡死。
  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if navigationAction.targetFrame == nil,
      let url = navigationAction.request.url?.absoluteString,
      Self.isTrustedLoginURL(url)
    {
      webView.load(navigationAction.request)
    }
    return nil
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor () -> Void
  ) {
    let token = UUID()
    let registry = pendingJSPanels
    let completion = TiebaDeinitTransfer(completionHandler)
    let guardBox = TiebaWebJSPanelGuard(
      onFinish: { registry.remove(token) },
      fallback: { completion.value() }
    )
    presentJavaScriptPanel(token: token, message: message, cancel: { guardBox.cancel() }) { alert in
      alert.addAction(UIAlertAction(title: "Ok", style: .default) { _ in
        guardBox.finish { completion.value() }
      })
    }
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
  ) {
    let token = UUID()
    let registry = pendingJSPanels
    let guardBox = TiebaWebJSPanelGuard(
      onFinish: { registry.remove(token) },
      fallback: { completionHandler(false) }
    )
    presentJavaScriptPanel(token: token, message: message, cancel: { guardBox.cancel() }) { alert in
      alert.addAction(UIAlertAction(title: "Ok", style: .default) { _ in
        guardBox.finish { completionHandler(true) }
      })
      alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
        guardBox.finish { completionHandler(false) }
      })
    }
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptTextInputPanelWithPrompt prompt: String,
    defaultText: String?,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (String?) -> Void
  ) {
    let token = UUID()
    let registry = pendingJSPanels
    let completion = TiebaDeinitTransfer(completionHandler)
    let guardBox = TiebaWebJSPanelGuard(
      onFinish: { registry.remove(token) },
      fallback: { completion.value(nil) }
    )
    presentJavaScriptPanel(token: token, message: prompt, cancel: { guardBox.cancel() }) { alert in
      alert.addTextField { textField in textField.text = defaultText }
      alert.addAction(UIAlertAction(title: "Ok", style: .default) { _ in
        let value = alert.textFields?.last?.text
        guardBox.finish { completion.value(value) }
      })
      alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
        guardBox.finish { completion.value(nil) }
      })
    }
  }

  private func presentJavaScriptPanel(
    token: UUID,
    message: String,
    cancel: @escaping @Sendable () -> Void,
    actions: (UIAlertController) -> Void
  ) {
    guard !isBeingDismissed, viewIfLoaded?.window != nil else {
      cancel()
      return
    }
    let presenter = TiebaTopViewController.find() ?? self
    guard presenter.viewIfLoaded?.window != nil,
      !presenter.isBeingDismissed,
      !presenter.isBeingPresented,
      presenter.presentedViewController == nil
    else {
      cancel()
      return
    }
    pendingJSPanels.register(token, cancel: cancel)
    let alert = UIAlertController(title: "", message: message, preferredStyle: .alert)
    actions(alert)
    presenter.present(alert, animated: true)
  }
}

// MARK: - Cookie 等待者容器

private final class TiebaLoginCookieWaiterBox: @unchecked Sendable {
  private let lock = NSLock()
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func append(_ continuation: CheckedContinuation<Void, Never>) {
    lock.withLock {
      waiters.append(continuation)
    }
  }

  func resumeAll() {
    let current: [CheckedContinuation<Void, Never>] = lock.withLock {
      let items = waiters
      waiters.removeAll()
      return items
    }
    for waiter in current {
      waiter.resume()
    }
  }

  deinit {
    resumeAll()
  }
}

// MARK: - WKHTTPCookieStore 变更观察者

/// CookieStore 变更驱动：防御性标注 nonisolated 并经 `onMain` 切回主线程，
/// 避免个别 iOS 版本 WebKit 在非主线程回调时触发 Swift 6 主线程隔离陷阱。
/// ⚠️ 协议文档明确"观察者不被 store 持有"，宿主必须强持有（见 cookieObserver）。
private final class TiebaLoginCookieObserver: NSObject, WKHTTPCookieStoreObserver, @unchecked Sendable {
  private let onChange: @MainActor @Sendable () -> Void

  init(onChange: @escaping @MainActor @Sendable () -> Void) {
    self.onChange = onChange
    super.init()
  }

  nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
    let callback = onChange
    onMain { callback() }
  }
}
