// 发现 tab 根屏：紧凑 iOS 26 玻璃分段（推荐 | 关注 | 热榜）+ 三个常驻子页。
// 分段指示器跟手、切页淡入 + 轻微位移/弹簧收势；子页滚动只在跨阈值时收缩 chrome。
import UIKit

final class TiebaExploreViewController: UIViewController, TiebaTabReselectable, TiebaNativeScreen {
  private let segmented = TiebaExploreSegmentedControl(titles: ["推荐", "关注", "热榜"])
  private let titleLabel = UILabel()
  /// 宽屏布局切换胶囊（自动双列新版 ↔ 点击单列旧版）；窄屏隐藏且在 UIStackView 中自动零宽折叠。
  private let splitModeButton = UIButton(type: .system)
  private let headerLeftStack = UIStackView()
  private var splitModePointer: TiebaPointerInteraction?
  private var splitModeVisible = false
  private var splitModeEnabled = true
  private var splitModeCompact = false
  private let container = UIView()
  private let personalized = TiebaExploreFeedViewController(segment: .personalized)
  private let concern = TiebaExploreFeedViewController(segment: .concern)
  private let hot = TiebaHotListViewController()
  private var segments: [UIViewController] { [personalized, concern, hot] }
  private var activeIndex = 0
  private var current: UIViewController?
  private var chromeIsCompact = false
  private var compactHeaderConstraints: [NSLayoutConstraint] = []
  private var accessibilityHeaderConstraints: [NSLayoutConstraint] = []
  private var headerTraitRegistration: AnyObject?
  /// 宽屏左右分栏（TiebaExploreSplitViewController）回调：推荐 / 关注 / 热榜三段统一经此透传。
  var onOpenThread: ((_ threadId: String, _ postId: String?, _ forumName: String?, _ forumId: String?) -> Bool)?
  /// 点击顶栏「双列 / 单列」布局切换按钮时回调给外层分栏容器。
  var onToggleSplitMode: (() -> Void)?

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TiebaListAppearance.pageBackground
    configureChromeReporting()
    titleLabel.text = "动态"
    titleLabel.font = TiebaSimpleText.font(size: 28, weight: .semibold)
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.numberOfLines = 1
    titleLabel.textColor = TiebaExploreSurface.readablePrimary
    titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    titleLabel.accessibilityTraits = .header
    segmented.addTarget(self, action: #selector(handleSegmentChange), for: .valueChanged)
    segmented.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    configureSplitModeButton()
    headerLeftStack.axis = .horizontal
    headerLeftStack.alignment = .center
    headerLeftStack.spacing = 10
    headerLeftStack.addArrangedSubview(titleLabel)
    headerLeftStack.addArrangedSubview(splitModeButton)
    for subview in [headerLeftStack, segmented, container] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    let safe = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      headerLeftStack.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20),
      splitModeButton.heightAnchor.constraint(equalToConstant: 32),
      segmented.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
      container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      container.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 8),
      container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    compactHeaderConstraints = [
      headerLeftStack.centerYAnchor.constraint(equalTo: segmented.centerYAnchor),
      segmented.topAnchor.constraint(equalTo: safe.topAnchor, constant: 2),
      segmented.leadingAnchor.constraint(
        greaterThanOrEqualTo: headerLeftStack.trailingAnchor,
        constant: 8
      ),
    ]
    accessibilityHeaderConstraints = [
      headerLeftStack.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
      headerLeftStack.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -16),
      segmented.topAnchor.constraint(equalTo: headerLeftStack.bottomAnchor, constant: 10),
      segmented.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
    ]
    updateHeaderLayout(animated: false)
    if #available(iOS 17.0, *) {
      headerTraitRegistration = registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
        (controller: TiebaExploreViewController, _: UITraitCollection) in
        controller.handleContentSizeCategoryDidChange()
      }
    }
    show(0, animated: false)
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    if #available(iOS 17.0, *) { return }
    guard let previousTraitCollection else { return }
    if previousTraitCollection.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
      handleContentSizeCategoryDidChange()
    }
  }

  private func handleContentSizeCategoryDidChange() {
    updateHeaderLayout(animated: true)
    personalized.contentSizeDidChange()
    concern.contentSizeDidChange()
    hot.contentSizeDidChange()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // 只让当前可见段做零网络的本地回推（不可见段会白发一次）。
    (segments[activeIndex] as? TiebaExploreFeedViewController)?.handleFocus()
    updateChrome(for: activeIndex, animated: false)
    #if DEBUG
    // 无头 UI 冒烟：用 simctl launch 的 env 自动触发一次「底栏重按刷新」，
    // 用于对刷新后的 top anchor 做截图/日志验收。Release 不存在此路径。
    if ProcessInfo.processInfo.environment["TIEBA_UI_AUTO_REFRESH"] == "1" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
        self?.tabReselected()
      }
    }
    #endif
  }

  /// 底栏重复点击（tab 根屏）：只有当前可见段响应。
  func tabReselected() {
    (segments[activeIndex] as? TiebaTabReselectable)?.tabReselected()
  }

  func screenThemeDidChange() {
    view.backgroundColor = TiebaListAppearance.pageBackground
    applySplitModeButtonStyle()
  }

  /// 由外层 TiebaExploreSplitViewController 同步顶栏「双列 / 单列」切换胶囊的可见性与样式。
  func setSplitTogglePresentation(visible: Bool, splitEnabled: Bool, compact: Bool) {
    splitModeVisible = visible
    splitModeEnabled = splitEnabled
    splitModeCompact = compact
    splitModeButton.isHidden = !visible
    headerLeftStack.spacing = compact ? 6 : 10
    applySplitModeButtonStyle()
  }

  private func configureSplitModeButton() {
    splitModeButton.isHidden = true
    splitModeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    splitModeButton.setContentHuggingPriority(.required, for: .horizontal)
    splitModeButton.addAction(UIAction { [weak self] _ in
      self?.onToggleSplitMode?()
    }, for: .touchUpInside)
    splitModePointer = TiebaPointerInteraction(view: splitModeButton)
    applySplitModeButtonStyle()
  }

  private func applySplitModeButtonStyle() {
    let image = UIImage(
      systemName: splitModeEnabled ? "rectangle.split.2x1" : "rectangle",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    )
    let foregroundColor = splitModeEnabled
      ? TiebaChromeTheme.current.tint
      : TiebaExploreSurface.readablePrimary.withAlphaComponent(0.72)
    if #available(iOS 15.0, *) {
      var config: UIButton.Configuration = if #available(iOS 26.0, *) { .glass() } else { .gray() }
      config.cornerStyle = .capsule
      config.image = image
      if splitModeCompact {
        config.title = nil
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
      } else {
        config.title = splitModeEnabled ? "自动双列" : "点击单列"
        config.imagePadding = 5
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 12)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
          var out = incoming
          out.font = TiebaSimpleText.font(size: 12, weight: .semibold)
          return out
        }
      }
      config.baseForegroundColor = foregroundColor
      splitModeButton.configuration = config
    } else {
      splitModeButton.tiebaApplyLegacyStyle(
        title: splitModeCompact ? nil : (splitModeEnabled ? "自动双列" : "点击单列"),
        image: image,
        font: TiebaSimpleText.font(size: 12, weight: .semibold),
        foregroundColor: foregroundColor,
        backgroundColor: .secondarySystemFill,
        cornerRadius: 16,
        insets: splitModeCompact
          ? UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
          : UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 12),
        imagePadding: splitModeCompact ? 0 : 5
      )
    }
    splitModeButton.accessibilityLabel = splitModeEnabled
      ? "当前为自动双列分栏（新版），点击切换为点击单列（旧版）"
      : "当前为点击单列（旧版），点击切换为自动双列分栏（新版）"
  }

  /// AX 下标题与分段改为纵向，分段占满宽度；标准字号保留标题在左、分段在右。
  private func updateHeaderLayout(animated: Bool) {
    let accessibilityLayout = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
    NSLayoutConstraint.deactivate(compactHeaderConstraints)
    NSLayoutConstraint.deactivate(accessibilityHeaderConstraints)
    NSLayoutConstraint.activate(
      accessibilityLayout ? accessibilityHeaderConstraints : compactHeaderConstraints
    )
    titleLabel.font = TiebaSimpleText.font(size: 28, weight: .semibold)
    segmented.invalidateIntrinsicContentSize()
    guard animated, UIAccessibility.isReduceMotionEnabled == false else {
      view.setNeedsLayout()
      return
    }
    TiebaAnimation.animate(
      curve: .easeOut,
      duration: TiebaAnimationDuration.stateChange,
      options: [.beginFromCurrentState, .allowUserInteraction],
      animations: {
        self.view.layoutIfNeeded()
      }
    )
  }

  @objc private func handleSegmentChange() {
    let index = segmented.selectedSegmentIndex
    guard index >= 0, index < segments.count else { return }
    TiebaSceneHaptics.fire("segment")
    show(index, animated: true)
  }

  /// 单实例挂载：切换只换视图，子 VC 与其滚动位置/数据都常驻。
  private func show(_ index: Int, animated: Bool) {
    guard index >= 0, index < segments.count else { return }
    let next = segments[index]
    guard next !== current else { return }
    let old = current
    let direction: CGFloat = index > activeIndex ? 1 : -1
    let shouldAnimate = animated
      && old != nil
      && UIAccessibility.isReduceMotionEnabled == false
      && view.window != nil

    // 快速连点：把上一轮仍在退场的子页清干净，保证容器里最多 old + next 两层。
    for child in children where child !== old {
      detach(child)
    }
    if shouldAnimate == false, let old {
      detach(old)
    }

    attach(next)
    current = next
    activeIndex = index
    if shouldAnimate {
      next.view.alpha = 0
      next.view.transform = CGAffineTransform(translationX: direction * 14, y: 0)
        .scaledBy(x: 0.994, y: 0.994)
    }
    (next as? TiebaExploreFeedViewController)?.handleBecameVisible()
    updateChrome(for: index, animated: false)
    container.layoutIfNeeded()

    guard shouldAnimate, let old else {
      next.view.alpha = 1
      next.view.transform = .identity
      return
    }

    old.view.isUserInteractionEnabled = false
    next.view.isUserInteractionEnabled = false
    UIView.animate(
      withDuration: TiebaAnimationDuration.overlayAppear,
      delay: 0,
      usingSpringWithDamping: Self.pageDampingRatio,
      initialSpringVelocity: 0.12,
      options: [.beginFromCurrentState, .allowUserInteraction],
      animations: {
        next.view.alpha = 1
        next.view.transform = .identity
        old.view.alpha = 0
        old.view.transform = CGAffineTransform(translationX: -direction * 9, y: 0)
      },
      completion: { [weak self] _ in
        guard let self else { return }
        if self.current === next {
          next.view.alpha = 1
          next.view.transform = .identity
          next.view.isUserInteractionEnabled = true
        }
        if self.current !== old {
          self.detach(old)
        }
      }
    )
  }

  // MARK: - 子页装配 / chrome

  private func attach(_ child: UIViewController) {
    addChild(child)
    child.view.translatesAutoresizingMaskIntoConstraints = false
    child.view.isUserInteractionEnabled = true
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
    guard child.parent === self else { return }
    child.willMove(toParent: nil)
    child.view.layer.removeAllAnimations()
    child.view.removeFromSuperview()
    child.removeFromParent()
  }

  private func configureChromeReporting() {
    let forwardOpenThread: (String, String?, String?, String?) -> Bool = { [weak self] tid, pid, forumName, forumId in
      self?.onOpenThread?(tid, pid, forumName, forumId) ?? false
    }
    personalized.onOpenThread = forwardOpenThread
    concern.onOpenThread = forwardOpenThread
    hot.onOpenThread = forwardOpenThread
    personalized.onChromeScrollChange = { [weak self] offsetY in
      self?.handleChildScroll(offsetY)
    }
    concern.onChromeScrollChange = { [weak self] offsetY in
      self?.handleChildScroll(offsetY)
    }
    hot.onChromeScrollChange = { [weak self] offsetY in
      self?.handleChildScroll(offsetY)
    }
  }

  /// 只跨阈值时改一次 transform / alpha；不在滚动回调里 setNeedsLayout/layoutIfNeeded。
  private func handleChildScroll(_ offsetY: CGFloat) {
    let shouldCompact = chromeIsCompact ? offsetY > 4 : offsetY > 22
    guard shouldCompact != chromeIsCompact else { return }
    chromeIsCompact = shouldCompact
    segmented.setChromeCompact(shouldCompact, animated: true)
  }

  /// 切到新子页时同步它的既有滚动位置：新页若停留在下方，chrome 不会先展开再收。
  private func updateChrome(for index: Int, animated: Bool) {
    let offsetY: CGFloat
    switch index {
    case 0: offsetY = personalized.chromeScrollOffsetY
    case 1: offsetY = concern.chromeScrollOffsetY
    default: offsetY = hot.chromeScrollOffsetY
    }
    let shouldCompact = chromeIsCompact ? offsetY > 4 : offsetY > 22
    guard shouldCompact != chromeIsCompact else { return }
    chromeIsCompact = shouldCompact
    segmented.setChromeCompact(shouldCompact, animated: animated)
  }

  private static var pageDampingRatio: CGFloat {
    let critical = 2 * sqrt(TiebaMotionSpec.Spring.closeStiffness * TiebaMotionSpec.Spring.closeMass)
    return TiebaMotionSpec.Spring.closeDamping / critical
  }
}
