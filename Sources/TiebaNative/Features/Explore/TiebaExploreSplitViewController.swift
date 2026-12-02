// 「动态」Tab 根屏左右分栏容器（参考 IT 之家 iPad / 折叠屏布局）：
// - 宽屏（iPhone Duo 展开内屏 / iPad，画布宽 >= 660pt）：
//   初始展示完整「动态」流（推荐 / 关注 / 热榜）；点开任意帖子后自动平滑展开左右分栏——
//   左侧保留动态列表（含分段与滚动位置），右侧直接展示所点帖子正文，顶部悬浮液态玻璃操作条
//   （左侧进吧胶囊，右侧全屏阅读 / 恢复分栏 + 关闭按钮）。
// - 窄屏（竖屏 iPhone / iPhone Duo 折叠外屏 / iPad 窄分屏，宽 < 660pt）：
//   点帖子走标准全屏 push；分栏阅读途中折叠回外屏时自动聚焦当前帖子不丢阅读进度，
//   再次展开时自动恢复左右分栏。
import UIKit

final class TiebaExploreSplitViewController: UIViewController, TiebaTabReselectable, TiebaNativeScreen {
  static let splitPreferenceKey = "wideScreenSplitEnabled"
  private static let splitMinWidth: CGFloat = 660
  /// 右侧顶部玻璃工具条占用的额外安全区高度（与左侧「动态 + 分段」顶栏齐平）。
  private static let detailHeaderHeight: CGFloat = 46

  private let exploreVC = TiebaExploreViewController()
  private var detailVC: TiebaThreadViewController?
  private var activeThreadKey: String?
  private var activeForumName: String = ""
  private var activeForumId: String = ""
  private var isDetailExpanded = false
  /// 宽屏布局模式偏好：true = 自动双列分栏（新版）；false = 点击保持单列全屏推入（旧版）。
  private var isSplitModeEnabled = TiebaPreferences.bool(splitPreferenceKey, default: true)
  private nonisolated(unsafe) var prefToken: NSObjectProtocol?

  private let leftContainer = UIView()
  private let dividerView = UIView()
  private let detailContainer = UIView()
  private let detailContentHost = UIView()
  private let pill = TiebaPhotoBrowserPillView()

  // 右侧顶部液态玻璃栏（因动态为 Tab 根屏无 UINavigationBar；空白区穿透触摸不挡正文滑动）
  private final class PassthroughHeaderView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      let hit = super.hitTest(point, with: event)
      return hit === self ? nil : hit
    }
  }
  private let detailHeaderBar = PassthroughHeaderView()
  private let forumButton = UIButton(type: .system)
  private let actionGlassHost = TiebaGlassContainerView()
  private let expandButton = UIButton(type: .system)
  private let closeButton = UIButton(type: .system)
  private var headerPointers: [TiebaPointerInteraction] = []
  private var traitRegistration: AnyObject?

  private var canShowSplit: Bool {
    viewIfLoaded.map { $0.bounds.width >= Self.splitMinWidth } ?? false
  }

  private var hasDetail: Bool { detailVC != nil }

  deinit {
    if let prefToken { NotificationCenter.default.removeObserver(prefToken) }
  }

  // MARK: - 生命周期

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TiebaListAppearance.pageBackground

    exploreVC.onOpenThread = { [weak self] threadId, postId, forumName, forumId in
      self?.openDetailThread(id: threadId, postId: postId, forumName: forumName, forumId: forumId) ?? false
    }
    exploreVC.onToggleSplitMode = { [weak self] in
      self?.toggleSplitModePreference()
    }

    prefToken = TiebaPreferenceChange.observe(key: Self.splitPreferenceKey) { [weak self] in
      MainActor.assumeIsolated { self?.syncSplitModePreference() }
    }

    leftContainer.clipsToBounds = true
    detailContainer.clipsToBounds = true
    detailContainer.isHidden = true
    detailContentHost.clipsToBounds = true
    dividerView.backgroundColor = .separator
    dividerView.isHidden = true

    view.addSubview(leftContainer)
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

    detailContentHost.translatesAutoresizingMaskIntoConstraints = false
    detailContainer.addSubview(detailContentHost)
    NSLayoutConstraint.activate([
      detailContentHost.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
      detailContentHost.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
      detailContentHost.topAnchor.constraint(equalTo: detailContainer.topAnchor),
      detailContentHost.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor),
    ])

    buildDetailHeaderBar()
    embed(exploreVC, in: leftContainer)
    syncSplitToggleButton()

    if #available(iOS 17.0, *) {
      traitRegistration = registerForTraitChanges([
        UITraitHorizontalSizeClass.self,
        UITraitVerticalSizeClass.self,
      ]) { (controller: TiebaExploreSplitViewController, _: UITraitCollection) in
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
    layoutPanes()
    updateExpandButtonState()
    syncSplitToggleButton()
  }

  // MARK: - TiebaTabReselectable / TiebaNativeScreen

  func tabReselected() {
    if hasDetail, !canShowSplit || isDetailExpanded {
      closeDetail(animated: true)
      return
    }
    exploreVC.tabReselected()
  }

  func tabDoubleTapped() {
    exploreVC.tabDoubleTapped()
  }

  func screenThemeDidChange() {
    view.backgroundColor = TiebaListAppearance.pageBackground
    dividerView.backgroundColor = .separator
    applyHeaderPalette()
    exploreVC.screenThemeDidChange()
  }

  private func toggleSplitModePreference() {
    TiebaSceneHaptics.fire("toggle")
    let next = !isSplitModeEnabled
    isSplitModeEnabled = next
    _ = TiebaPreferences.set(Self.splitPreferenceKey, bool: next)
    if !next, hasDetail {
      closeDetail(animated: true)
    }
    syncSplitToggleButton()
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
    syncSplitToggleButton()
  }

  private func syncSplitToggleButton() {
    let showSplitActive = hasDetail && canShowSplit && !isDetailExpanded
    exploreVC.setSplitTogglePresentation(
      visible: canShowSplit,
      splitEnabled: isSplitModeEnabled,
      compact: showSplitActive
    )
  }

  // MARK: - 右侧顶部玻璃工具条

  private static let glassSurfaceTint = UIColor { trait in
    if trait.accessibilityContrast == .high {
      return trait.userInterfaceStyle == .dark
        ? UIColor.white.withAlphaComponent(0.14)
        : UIColor.black.withAlphaComponent(0.08)
    }
    return trait.userInterfaceStyle == .dark
      ? UIColor.white.withAlphaComponent(0.08)
      : UIColor.black.withAlphaComponent(0.04)
  }

  private func buildDetailHeaderBar() {
    detailHeaderBar.translatesAutoresizingMaskIntoConstraints = false
    detailHeaderBar.backgroundColor = .clear
    detailContainer.addSubview(detailHeaderBar)

    if #available(iOS 15.0, *) {
      var forumConfig: UIButton.Configuration = if #available(iOS 26.0, *) { .glass() } else { .gray() }
      forumConfig.cornerStyle = .capsule
      forumConfig.background.backgroundColor = Self.glassSurfaceTint
      forumConfig.image = UIImage(
        systemName: "chevron.right",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
      )
      forumConfig.imagePlacement = .trailing
      forumConfig.imagePadding = 5
      forumConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 10)
      forumConfig.titleLineBreakMode = .byTruncatingTail
      forumConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var out = incoming
        out.font = TiebaSimpleText.font(size: 13, weight: .semibold)
        return out
      }
      forumButton.configuration = forumConfig
    } else {
      applyLegacyForumButtonStyle()
    }
    forumButton.translatesAutoresizingMaskIntoConstraints = false
    forumButton.isHidden = true
    forumButton.addAction(UIAction { [weak self] _ in self?.openActiveForum() }, for: .touchUpInside)

    for button in [expandButton, closeButton] {
      if #available(iOS 15.0, *) {
        var config: UIButton.Configuration = if #available(iOS 26.0, *) { .glass() } else { .gray() }
        config.cornerStyle = .capsule
        config.background.backgroundColor = Self.glassSurfaceTint
        button.configuration = config
      } else {
        button.tiebaApplyLegacyStyle(
          backgroundColor: Self.glassSurfaceTint,
          cornerRadius: 18
        )
      }
      button.translatesAutoresizingMaskIntoConstraints = false
      button.layer.cornerRadius = 18
      button.layer.cornerCurve = .continuous
      NSLayoutConstraint.activate([
        button.widthAnchor.constraint(equalToConstant: 36),
        button.heightAnchor.constraint(equalToConstant: 36),
      ])
    }
    expandButton.addAction(UIAction { [weak self] _ in self?.toggleDetailExpanded() }, for: .touchUpInside)
    closeButton.addAction(UIAction { [weak self] _ in self?.closeDetail(animated: true) }, for: .touchUpInside)

    let actionsStack = UIStackView(arrangedSubviews: [expandButton, closeButton])
    actionsStack.axis = .horizontal
    actionsStack.alignment = .center
    actionsStack.spacing = 8
    actionsStack.translatesAutoresizingMaskIntoConstraints = false

    actionGlassHost.translatesAutoresizingMaskIntoConstraints = false
    actionGlassHost.contentView.addSubview(actionsStack)
    detailHeaderBar.addSubview(forumButton)
    detailHeaderBar.addSubview(actionGlassHost)

    let safe = detailContainer.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      detailHeaderBar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 14),
      detailHeaderBar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -14),
      detailHeaderBar.topAnchor.constraint(equalTo: safe.topAnchor, constant: 2),
      detailHeaderBar.heightAnchor.constraint(equalToConstant: 40),

      forumButton.leadingAnchor.constraint(equalTo: detailHeaderBar.leadingAnchor),
      forumButton.centerYAnchor.constraint(equalTo: detailHeaderBar.centerYAnchor),
      forumButton.heightAnchor.constraint(equalToConstant: 34),
      forumButton.trailingAnchor.constraint(lessThanOrEqualTo: actionGlassHost.leadingAnchor, constant: -10),

      actionGlassHost.trailingAnchor.constraint(equalTo: detailHeaderBar.trailingAnchor),
      actionGlassHost.centerYAnchor.constraint(equalTo: detailHeaderBar.centerYAnchor),
      actionsStack.leadingAnchor.constraint(equalTo: actionGlassHost.leadingAnchor),
      actionsStack.trailingAnchor.constraint(equalTo: actionGlassHost.trailingAnchor),
      actionsStack.topAnchor.constraint(equalTo: actionGlassHost.topAnchor),
      actionsStack.bottomAnchor.constraint(equalTo: actionGlassHost.bottomAnchor),
    ])

    headerPointers = [
      TiebaPointerInteraction(view: forumButton),
      TiebaPointerInteraction(view: expandButton, style: .circle(nil)),
      TiebaPointerInteraction(view: closeButton, style: .circle(nil)),
    ]
    applyHeaderPalette()
    updateExpandButtonState()
  }

  private func applyHeaderPalette() {
    let tint = TiebaChromeTheme.current.navTint
    let closeImage = UIImage(
      systemName: "xmark",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
    )
    if #available(iOS 15.0, *) {
      var forumCfg = forumButton.configuration ?? .gray()
      forumCfg.baseForegroundColor = tint
      forumButton.configuration = forumCfg

      var closeCfg = closeButton.configuration ?? .gray()
      closeCfg.image = closeImage
      closeCfg.baseForegroundColor = tint
      closeButton.configuration = closeCfg
    } else {
      applyLegacyForumButtonStyle()
      closeButton.tiebaApplyLegacyStyle(
        image: closeImage,
        foregroundColor: tint,
        backgroundColor: Self.glassSurfaceTint,
        cornerRadius: 18
      )
    }
    closeButton.accessibilityLabel = "关闭帖子"

    updateExpandButtonState()
  }

  private func updateExpandButtonState() {
    expandButton.isHidden = !canShowSplit
    let image = UIImage(
      systemName: isDetailExpanded
        ? "rectangle.split.2x1"
        : "arrow.up.left.and.arrow.down.right",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    )
    let tint = TiebaChromeTheme.current.navTint
    if #available(iOS 15.0, *) {
      var cfg = expandButton.configuration ?? .gray()
      cfg.image = image
      cfg.baseForegroundColor = tint
      expandButton.configuration = cfg
    } else {
      expandButton.tiebaApplyLegacyStyle(
        image: image,
        foregroundColor: tint,
        backgroundColor: Self.glassSurfaceTint,
        cornerRadius: 18
      )
    }
    expandButton.accessibilityLabel = isDetailExpanded ? "恢复左右分栏" : "全屏阅读"
  }

  private func updateForumChip(name: String?, forumId: String?) {
    let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = trimmed.hasSuffix("吧") ? String(trimmed.dropLast()) : trimmed
    activeForumName = normalized
    activeForumId = forumId ?? ""
    guard !normalized.isEmpty else {
      forumButton.isHidden = true
      return
    }
    if #available(iOS 15.0, *) {
      var cfg = forumButton.configuration ?? .gray()
      cfg.title = "\(normalized)吧"
      forumButton.configuration = cfg
    } else {
      applyLegacyForumButtonStyle()
    }
    forumButton.accessibilityLabel = "进入\(normalized)吧"
    forumButton.isHidden = false
  }

  private func applyLegacyForumButtonStyle() {
    let title = activeForumName.isEmpty ? nil : "\(activeForumName)吧"
    forumButton.tiebaApplyLegacyStyle(
      title: title,
      image: UIImage(
        systemName: "chevron.right",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
      ),
      font: TiebaSimpleText.font(size: 13, weight: .semibold),
      foregroundColor: TiebaChromeTheme.current.navTint,
      backgroundColor: Self.glassSurfaceTint,
      cornerRadius: 17,
      insets: UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 10),
      imagePadding: 5,
      imageTrailing: true,
      lineBreakMode: .byTruncatingTail
    )
  }

  private func openActiveForum() {
    guard !activeForumName.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.forum(name: activeForumName, forumId: activeForumId))
  }

  // MARK: - 布局

  private func layoutPanes() {
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0 else { return }

    guard hasDetail else {
      leftContainer.isHidden = false
      leftContainer.frame = bounds
      dividerView.isHidden = true
      detailContainer.isHidden = true
      detailContainer.frame = CGRect(x: bounds.width, y: 0, width: 0, height: bounds.height)
      return
    }

    if canShowSplit, !isDetailExpanded {
      // 参考 IT 之家宽屏排布：左侧约 42%（310–420pt）放动态流，右侧剩余 58%–69% 放帖子正文。
      let leftWidth = round(min(max(bounds.width * 0.42, 310), 420))
      let dividerWidth = 1 / max(traitCollection.displayScale, 1)
      let rightX = leftWidth + dividerWidth
      leftContainer.isHidden = false
      leftContainer.frame = CGRect(x: 0, y: 0, width: leftWidth, height: bounds.height)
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
      leftContainer.isHidden = true
      leftContainer.frame = bounds
      dividerView.isHidden = true
      detailContainer.isHidden = false
      detailContainer.frame = bounds
    }
  }

  // MARK: - 分栏控制

  private func openDetailThread(
    id: String,
    postId: String?,
    forumName: String?,
    forumId: String?
  ) -> Bool {
    guard canShowSplit, isSplitModeEnabled else { return false }
    let key = "\(id)|\(postId ?? "")"
    if activeThreadKey == key, let existing = detailVC {
      existing.scrollToTop(animated: true)
      return true
    }

    let wasEmpty = detailVC == nil
    let next = TiebaThreadViewController(
      threadId: id,
      postId: postId,
      seeLz: false,
      fromFavorites: false
    )
    next.additionalSafeAreaInsets = UIEdgeInsets(top: Self.detailHeaderHeight, left: 0, bottom: 0, right: 0)
    next.onCloseEmbedded = { [weak self] in
      self?.closeDetail(animated: true)
    }
    next.onForumInfoResolved = { [weak self] resolvedName, resolvedId in
      guard let self, self.detailVC === next else { return }
      self.updateForumChip(name: resolvedName, forumId: resolvedId)
    }

    let previous = detailVC
    activeThreadKey = key
    detailVC = next
    isDetailExpanded = false
    updateForumChip(name: forumName, forumId: forumId)
    updateExpandButtonState()
    syncSplitToggleButton()

    if wasEmpty {
      embed(next, in: detailContentHost)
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
        self.leftContainer.layoutIfNeeded()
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
            self.leftContainer.setNeedsLayout()
            self.leftContainer.layoutIfNeeded()
          }
        )
      }
    } else {
      if let previous {
        detach(previous)
      }
      embed(next, in: detailContentHost)
      layoutPanes()
      if !UIAccessibility.isReduceMotionEnabled {
        next.view.alpha = 0
        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
          next.view.alpha = 1
        }
      }
    }

    detailContainer.bringSubviewToFront(detailHeaderBar)
    TiebaChrome.markChromeDirty()
    return true
  }

  private func toggleDetailExpanded() {
    guard hasDetail, canShowSplit else { return }
    TiebaSceneHaptics.fire("toggle")
    isDetailExpanded.toggle()
    updateExpandButtonState()
    syncSplitToggleButton()

    let apply = {
      self.layoutPanes()
      self.leftContainer.layoutIfNeeded()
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
          self.leftContainer.setNeedsLayout()
          self.leftContainer.layoutIfNeeded()
          self.detailContainer.setNeedsLayout()
          self.detailContainer.layoutIfNeeded()
        }
      )
    }
  }

  private func closeDetail(animated: Bool) {
    guard let current = detailVC else { return }
    TiebaSceneHaptics.fire("press")
    activeThreadKey = nil
    activeForumName = ""
    activeForumId = ""
    detailVC = nil
    isDetailExpanded = false
    syncSplitToggleButton()

    let finish = {
      self.detach(current)
      guard self.detailVC == nil else { return }
      self.detailContainer.alpha = 1
      self.dividerView.alpha = 1
      self.forumButton.isHidden = true
      self.layoutPanes()
      self.leftContainer.layoutIfNeeded()
      TiebaChrome.markChromeDirty()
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
          self.leftContainer.isHidden = false
          self.leftContainer.frame = bounds
          self.dividerView.alpha = 0
          self.detailContainer.frame = CGRect(
            x: bounds.width,
            y: 0,
            width: self.detailContainer.bounds.width,
            height: bounds.height
          )
          self.detailContainer.alpha = 0
          self.leftContainer.layoutIfNeeded()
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
