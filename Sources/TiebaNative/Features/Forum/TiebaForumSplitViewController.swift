// 贴吧详情左右分栏容器（参考 IT 之家 iPad / 折叠屏布局）：
// - 宽屏（iPhone Duo 展开内屏 / iPad，画布宽 >= 660pt）：
//   进吧初始为单栏完整吧页；点开任意帖子后自动平滑展开左右分栏——左侧保留贴吧帖子列表与滚动进度，
//   右侧展示所点帖子正文，再点左侧其他帖子直接无感切换右侧正文；顶部提供「全屏阅读 / 恢复分栏」与「关闭帖子」按钮。
// - 窄屏（直板 iPhone / iPhone Duo 折叠外屏 / iPad 窄分屏，宽 < 660pt）：
//   点帖子仍走标准全屏 push；若分栏阅读中途折叠成外屏，自动聚焦显示当前帖子并提供关闭按钮回到贴吧列表，
//   再次展开时自动恢复左右分栏。
import UIKit

final class TiebaForumSplitViewController: UIViewController, TiebaNativeScreen {
  static let splitPreferenceKey = "wideScreenSplitEnabled"
  /// 启用左右分栏的最小画布宽度（iPhone Duo 7.6" 展开态约 740–840pt，iPad 竖/横屏 768–1366pt）。
  private static let splitMinWidth: CGFloat = 660

  private let forumVC: TiebaForumViewController
  private var detailVC: TiebaThreadViewController?
  private var activeThreadId: String?
  private var isDetailExpanded = false
  private var lastCanShowSplit = false
  /// 宽屏布局模式偏好：true = 自动双列分栏（新版）；false = 点击保持单列全屏推入（旧版）。
  private var isSplitModeEnabled = TiebaPreferences.bool(splitPreferenceKey, default: true)
  private nonisolated(unsafe) var prefToken: NSObjectProtocol?

  private let forumContainer = UIView()
  private let dividerView = UIView()
  private let detailContainer = UIView()
  private let pill = TiebaPhotoBrowserPillView()

  private var traitRegistration: AnyObject?

  private lazy var splitModeItem: UIBarButtonItem = {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "rectangle.split.2x1"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.primaryAction = UIAction { [weak self] _ in self?.toggleSplitModePreference() }
    return item
  }()

  private lazy var expandDetailItem: UIBarButtonItem = {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.accessibilityLabel = "全屏阅读"
    item.primaryAction = UIAction { [weak self] _ in self?.toggleDetailExpanded() }
    return item
  }()

  private lazy var closeDetailItem: UIBarButtonItem = {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "xmark"),
      style: .plain,
      target: nil,
      action: nil
    )
    item.accessibilityLabel = "关闭帖子"
    item.primaryAction = UIAction { [weak self] _ in self?.closeDetail(animated: true) }
    return item
  }()

  private var canShowSplit: Bool {
    viewIfLoaded.map { $0.bounds.width >= Self.splitMinWidth } ?? false
  }

  private var hasDetail: Bool { detailVC != nil }

  // MARK: - TiebaNativeScreen

  var screenTitle: String? {
    if hasDetail {
      return "\(forumVC.forumName)吧"
    }
    return forumVC.screenTitle
  }

  var screenRightBarItems: [UIBarButtonItem]? {
    updateSplitModeItemAppearance()
    guard hasDetail else {
      let base = forumVC.screenRightBarItems ?? []
      return canShowSplit ? base + [splitModeItem] : base
    }
    updateExpandItemIcon()
    if canShowSplit {
      if isDetailExpanded {
        return [closeDetailItem, expandDetailItem, splitModeItem]
      }
      return [closeDetailItem, expandDetailItem, splitModeItem] + (forumVC.screenRightBarItems ?? [])
    }
    // 折叠外屏/窄分屏态下仍停留在当前帖子时，提供一键关闭回到吧列表。
    return [closeDetailItem]
  }

  func screenThemeDidChange() {
    view.backgroundColor = TiebaListAppearance.pageBackground
    dividerView.backgroundColor = .separator
    let tint = TiebaChromeTheme.current.navTint
    expandDetailItem.tintColor = tint
    closeDetailItem.tintColor = tint
    updateSplitModeItemAppearance()
  }

  deinit {
    if let prefToken { NotificationCenter.default.removeObserver(prefToken) }
  }

  // MARK: - 初始化

  init(name: String, forumId: String) {
    self.forumVC = TiebaForumViewController(name: name, forumId: forumId)
    super.init(nibName: nil, bundle: nil)
    self.forumVC.onOpenThread = { [weak self] threadId in
      self?.openDetailThread(id: threadId) ?? false
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  // MARK: - 生命周期

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TiebaListAppearance.pageBackground

    forumContainer.clipsToBounds = true
    detailContainer.clipsToBounds = true
    detailContainer.isHidden = true
    dividerView.backgroundColor = .separator
    dividerView.isHidden = true

    view.addSubview(forumContainer)
    view.addSubview(detailContainer)
    view.addSubview(dividerView)

    pill.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(pill)
    NSLayoutConstraint.activate([
      pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      pill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
      pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.82),
      pill.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
    ])

    prefToken = TiebaPreferenceChange.observe(key: Self.splitPreferenceKey) { [weak self] in
      MainActor.assumeIsolated { self?.syncSplitModePreference() }
    }

    embed(forumVC, in: forumContainer)
    lastCanShowSplit = canShowSplit
    updateSplitModeItemAppearance()

    if #available(iOS 17.0, *) {
      traitRegistration = registerForTraitChanges([
        UITraitHorizontalSizeClass.self,
        UITraitVerticalSizeClass.self,
      ]) { (controller: TiebaForumSplitViewController, _: UITraitCollection) in
        controller.view.setNeedsLayout()
      }
    }
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    if #available(iOS 17.0, *) { return }
    guard let previousTraitCollection else { return }
    if previousTraitCollection.horizontalSizeClass != traitCollection.horizontalSizeClass
      || previousTraitCollection.verticalSizeClass != traitCollection.verticalSizeClass
    {
      view.setNeedsLayout()
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let nowCanSplit = canShowSplit
    layoutPanes()
    if nowCanSplit != lastCanShowSplit {
      lastCanShowSplit = nowCanSplit
      tiebaRouteHost?.syncNativeScreenChrome()
      TiebaChrome.markChromeDirty()
    }
  }

  // MARK: - 布局

  private func layoutPanes() {
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0 else { return }

    guard hasDetail else {
      forumContainer.isHidden = false
      forumContainer.frame = bounds
      dividerView.isHidden = true
      detailContainer.isHidden = true
      detailContainer.frame = CGRect(x: bounds.width, y: 0, width: 0, height: bounds.height)
      return
    }

    if canShowSplit, !isDetailExpanded {
      // 参考 IT 之家宽屏排布：左侧约 42%（限制在 310–420pt）放贴吧列表，右侧剩余约 58%–69% 放帖子正文。
      let leftWidth = round(min(max(bounds.width * 0.42, 310), 420))
      let dividerWidth = 1 / max(traitCollection.displayScale, 1)
      let rightX = leftWidth + dividerWidth
      forumContainer.isHidden = false
      forumContainer.frame = CGRect(x: 0, y: 0, width: leftWidth, height: bounds.height)
      dividerView.isHidden = false
      dividerView.frame = CGRect(x: leftWidth, y: 0, width: dividerWidth, height: bounds.height)
      detailContainer.isHidden = false
      detailContainer.frame = CGRect(
        x: rightX,
        y: 0,
        width: max(bounds.width - rightX, 0),
        height: bounds.height
      )
    } else {
      // 全屏阅读或中途折叠到窄外屏：聚焦显示帖子正文，左栏隐藏但保持存活与滚动位置。
      forumContainer.isHidden = true
      forumContainer.frame = bounds
      dividerView.isHidden = true
      detailContainer.isHidden = false
      detailContainer.frame = bounds
    }
  }

  // MARK: - 分栏控制

  private func toggleSplitModePreference() {
    TiebaSceneHaptics.fire("toggle")
    let next = !isSplitModeEnabled
    isSplitModeEnabled = next
    _ = TiebaPreferences.set(Self.splitPreferenceKey, bool: next)
    if !next, hasDetail {
      closeDetail(animated: true)
    }
    updateSplitModeItemAppearance()
    tiebaRouteHost?.syncNativeScreenChrome()
    view.bringSubviewToFront(pill)
    pill.showResult(
      success: true,
      text: next ? "已切换：自动双列（新版）" : "已切换：点击单列（旧版）"
    )
  }

  private func syncSplitModePreference() {
    let latest = TiebaPreferences.bool(Self.splitPreferenceKey, default: true)
    guard latest != isSplitModeEnabled else { return }
    isSplitModeEnabled = latest
    if !latest, hasDetail {
      closeDetail(animated: true)
    }
    updateSplitModeItemAppearance()
    tiebaRouteHost?.syncNativeScreenChrome()
  }

  private func updateSplitModeItemAppearance() {
    splitModeItem.image = UIImage(
      systemName: isSplitModeEnabled ? "rectangle.split.2x1" : "rectangle"
    )
    splitModeItem.tintColor = isSplitModeEnabled
      ? TiebaChromeTheme.current.tint
      : TiebaChromeTheme.current.navTint
    splitModeItem.accessibilityLabel = isSplitModeEnabled
      ? "当前为自动双列分栏（新版），点击切换为点击单列（旧版）"
      : "当前为点击单列（旧版），点击切换为自动双列分栏（新版）"
  }

  private func openDetailThread(id: String) -> Bool {
    guard canShowSplit, isSplitModeEnabled else { return false }
    if activeThreadId == id, let existing = detailVC {
      existing.scrollToTop(animated: true)
      return true
    }

    let wasEmpty = detailVC == nil
    let next = TiebaThreadViewController(
      threadId: id,
      postId: nil,
      seeLz: false,
      fromFavorites: false
    )
    next.onCloseEmbedded = { [weak self] in
      self?.closeDetail(animated: true, refreshForum: true)
    }

    let previous = detailVC
    activeThreadId = id
    detailVC = next
    isDetailExpanded = false

    if wasEmpty {
      embed(next, in: detailContainer)
      let bounds = view.bounds
      let leftWidth = round(min(max(bounds.width * 0.42, 310), 420))
      let detailWidth = max(bounds.width - leftWidth, 0)
      detailContainer.frame = CGRect(x: bounds.width, y: 0, width: detailWidth, height: bounds.height)
      detailContainer.alpha = 0
      detailContainer.isHidden = false
      dividerView.frame = CGRect(
        x: bounds.width,
        y: 0,
        width: 1 / max(traitCollection.displayScale, 1),
        height: bounds.height
      )
      dividerView.alpha = 0
      dividerView.isHidden = false
      detailContainer.layoutIfNeeded()

      let apply = {
        self.layoutPanes()
        self.detailContainer.alpha = 1
        self.dividerView.alpha = 1
        self.forumContainer.layoutIfNeeded()
        self.detailContainer.layoutIfNeeded()
      }
      if UIAccessibility.isReduceMotionEnabled {
        apply()
      } else {
        UIView.animate(
          withDuration: 0.30,
          delay: 0,
          usingSpringWithDamping: 0.92,
          initialSpringVelocity: 0,
          options: [.allowUserInteraction, .beginFromCurrentState],
          animations: apply,
          completion: { _ in
            self.forumContainer.setNeedsLayout()
            self.forumContainer.layoutIfNeeded()
          }
        )
      }
    } else {
      if let previous {
        detach(previous)
      }
      embed(next, in: detailContainer)
      layoutPanes()
      if !UIAccessibility.isReduceMotionEnabled {
        next.view.alpha = 0
        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
          next.view.alpha = 1
        }
      }
    }

    tiebaRouteHost?.syncNativeScreenChrome()
    TiebaChrome.markChromeDirty()
    return true
  }

  private func toggleDetailExpanded() {
    guard hasDetail, canShowSplit else { return }
    TiebaSceneHaptics.fire("toggle")
    isDetailExpanded.toggle()
    updateExpandItemIcon()
    tiebaRouteHost?.syncNativeScreenChrome()

    let apply = {
      self.layoutPanes()
      self.forumContainer.layoutIfNeeded()
      self.detailContainer.layoutIfNeeded()
    }
    if UIAccessibility.isReduceMotionEnabled {
      apply()
    } else {
      UIView.animate(
        withDuration: 0.28,
        delay: 0,
        usingSpringWithDamping: 0.92,
        initialSpringVelocity: 0,
        options: [.allowUserInteraction, .beginFromCurrentState],
        animations: apply,
        completion: { _ in
          self.forumContainer.setNeedsLayout()
          self.forumContainer.layoutIfNeeded()
          self.detailContainer.setNeedsLayout()
          self.detailContainer.layoutIfNeeded()
        }
      )
    }
  }

  private func closeDetail(animated: Bool, refreshForum: Bool = false) {
    guard let current = detailVC else { return }
    TiebaSceneHaptics.fire("press")
    activeThreadId = nil
    detailVC = nil
    isDetailExpanded = false

    let finish = {
      self.detach(current)
      guard self.detailVC == nil else { return }
      self.detailContainer.alpha = 1
      self.dividerView.alpha = 1
      self.layoutPanes()
      self.forumContainer.layoutIfNeeded()
      self.tiebaRouteHost?.syncNativeScreenChrome()
      TiebaChrome.markChromeDirty()
      if refreshForum {
        self.forumVC.refreshAfterExternalDelete()
      }
    }

    if animated, !UIAccessibility.isReduceMotionEnabled, canShowSplit {
      let bounds = view.bounds
      UIView.animate(
        withDuration: 0.25,
        delay: 0,
        usingSpringWithDamping: 0.94,
        initialSpringVelocity: 0,
        options: [.allowUserInteraction, .beginFromCurrentState],
        animations: {
          self.forumContainer.isHidden = false
          self.forumContainer.frame = bounds
          self.dividerView.alpha = 0
          self.detailContainer.frame = CGRect(
            x: bounds.width,
            y: 0,
            width: self.detailContainer.bounds.width,
            height: bounds.height
          )
          self.detailContainer.alpha = 0
          self.forumContainer.layoutIfNeeded()
        },
        completion: { _ in finish() }
      )
    } else {
      finish()
    }
  }

  override var keyCommands: [UIKeyCommand]? {
    guard hasDetail else { return nil }
    return [
      UIKeyCommand(
        title: "关闭右侧帖子",
        action: #selector(handleEscapeKey),
        input: UIKeyCommand.inputEscape
      )
    ]
  }

  @objc private func handleEscapeKey() {
    closeDetail(animated: true)
  }

  private func updateExpandItemIcon() {
    expandDetailItem.image = UIImage(
      systemName: isDetailExpanded
        ? "rectangle.split.2x1"
        : "arrow.up.left.and.arrow.down.right"
    )
    expandDetailItem.accessibilityLabel = isDetailExpanded ? "恢复左右分栏" : "全屏阅读"
  }

  // MARK: - 子控制器挂载

  private func embed(_ child: UIViewController, in container: UIView) {
    addChild(child)
    child.view.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(child.view)
    NSLayoutConstraint.activate([
      child.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      child.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      child.view.topAnchor.constraint(equalTo: container.topAnchor),
      child.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
    child.didMove(toParent: self)
  }

  private func detach(_ child: UIViewController) {
    child.willMove(toParent: nil)
    child.view.removeFromSuperview()
    child.removeFromParent()
  }
}
