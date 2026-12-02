// 首次启动强制阅读确认的「发帖、回复与私信功能免责声明」：
// - 首次打开 App 弹出不可跳过、不可下拉关闭的全屏说明页；
// - 用户必须手动输入完整确认语句「我已阅读并同意该免责声明」（禁用粘贴）后，
//   底部「同意并继续使用」按钮才解锁；
// - 同意记录落盘于 TiebaKvStore（清除全部数据时一并重置），后续启动不再打扰；
// - 同时提供只读查看入口，供「设置 → 关于」及发帖/回复/私信页面随时回看。
import UIKit

@MainActor
enum TiebaInteractionDisclaimer {
  static let requiredPhrase = "我已阅读并同意该免责声明"
  private static let storageKey = "@tiebalite:interaction_disclaimer_accepted_v1"
  private static let defaultsKey = "tiebalite.interaction_disclaimer_accepted_v1"

  static var isAccepted: Bool {
    if TiebaKvStore.shared.get(key: storageKey) == "1" {
      return true
    }
    return UserDefaults.standard.bool(forKey: defaultsKey)
  }

  static func markAccepted() {
    UserDefaults.standard.set(true, forKey: defaultsKey)
    try? TiebaKvStore.shared.set(key: storageKey, value: "1")
  }

  /// 冷启动 / 回前台检测：未同意且当前未弹出免责声明时，强制弹出全屏确认页。
  static func presentOnLaunchIfNeeded(
    in window: UIWindow?,
    onAccepted: (() -> Void)? = nil
  ) {
    guard !isAccepted else { return }
    guard let root = window?.rootViewController, root.viewIfLoaded?.window != nil else { return }
    let presenter = topPresenter(from: root)
    if presenter is TiebaDisclaimerViewController { return }
    if presenter.isBeingPresented || presenter.isBeingDismissed || presenter.presentedViewController != nil {
      return
    }
    let controller = TiebaDisclaimerViewController(mode: .mandatory(onAccepted: onAccepted))
    presenter.present(controller, animated: true)
  }

  /// 兜底守卫：若未同意声明就触达发帖/回复/私信动作，先弹出强制确认页，同意后继续执行。
  static func ensureAccepted(from presenter: UIViewController, onProceed: @escaping () -> Void) {
    if isAccepted {
      onProceed()
      return
    }
    let host = topPresenter(from: presenter)
    if host is TiebaDisclaimerViewController { return }
    let controller = TiebaDisclaimerViewController(mode: .mandatory(onAccepted: onProceed))
    host.present(controller, animated: true)
  }

  /// 只读回看入口（「设置 → 关于」及发帖/回复/私信栏内入口）。
  static func presentReadOnly(from presenter: UIViewController) {
    let host = topPresenter(from: presenter)
    if host is TiebaDisclaimerViewController { return }
    let controller = TiebaDisclaimerViewController(mode: .readOnly)
    host.present(controller, animated: true)
  }

  private static func topPresenter(from root: UIViewController) -> UIViewController {
    var current = root
    while let presented = current.presentedViewController, !presented.isBeingDismissed {
      current = presented
    }
    return current
  }
}

// MARK: - 禁粘贴输入框（保证确认语句由用户手动输入，不影响中文拼音候选词上屏）

private final class TiebaNoPasteTextField: UITextField {
  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    if action == #selector(UIResponderStandardEditActions.paste(_:)) {
      return false
    }
    if #available(iOS 15.0, *) {
      if action == #selector(UIResponderStandardEditActions.pasteAndGo(_:))
        || action == #selector(UIResponderStandardEditActions.pasteAndMatchStyle(_:))
        || action == #selector(UIResponderStandardEditActions.pasteAndSearch(_:))
      {
        return false
      }
    }
    return super.canPerformAction(action, withSender: sender)
  }
}

// MARK: - 免责声明页面

final class TiebaDisclaimerViewController: UIViewController, UITextFieldDelegate {
  enum Mode {
    case mandatory(onAccepted: (() -> Void)?)
    case readOnly
  }

  private struct Clause {
    let title: String
    let body: String
  }

  private static let clauses: [Clause] = [
    Clause(
      title: "1. 第三方客户端与账号风控风险",
      body: "Tieba Plus 为非官方开源第三方客户端，发帖、回复（含楼中楼）及私信功能均基于公开社区协议实现，与百度贴吧官方无任何关联。使用第三方客户端进行高频发帖、回复、私信，或在异常网络/账号环境下操作，可能触发百度官方安全风控策略，存在弹出验证码、系统吞贴、发言或私信受限、禁言乃至账号封禁等风险。"
    ),
    Clause(
      title: "2. 内容合规与法律责任自负",
      body: "使用发帖、回复及私信功能时，请严格遵守国家法律法规及百度贴吧社区规范，文明发言、理性交流，严禁发布违法违规、色情低俗、侵权诽谤、广告刷屏或骚扰信息。您通过本应用发布或发送的全部文字、图片及私信内容，均由您本人独立承担全部法律责任与平台处罚后果。"
    ),
    Clause(
      title: "3. 免责说明与使用建议",
      body: "本应用按「现状」免费开源提供，开发者不对其可用性、稳定性及第三方接口兼容性作任何明示或默示担保，亦不对使用发帖、回复、私信等功能所引发的账号异常、内容丢失、封禁或任何直接/间接损失承担责任。如您对账号安全有顾虑，请优先使用官方百度贴吧客户端执行上述操作。"
    ),
  ]

  private let mode: Mode
  private let scrollView = UIScrollView()
  private let contentStack = UIStackView()
  private let inputField = TiebaNoPasteTextField()
  private let validationLabel = UILabel()
  private let footerContainer = UIView()
  private let footerHairline = UIView()
  private let actionButton = UIButton(type: .system)
  private var footerBottomConstraint: NSLayoutConstraint?
  nonisolated(unsafe) private var keyboardObserver: NSObjectProtocol?

  private var isMandatory: Bool {
    if case .mandatory = mode { return true }
    return false
  }

  init(mode: Mode) {
    self.mode = mode
    super.init(nibName: nil, bundle: nil)
    if isMandatory {
      modalPresentationStyle = .fullScreen
      modalTransitionStyle = .coverVertical
      isModalInPresentation = true
    } else {
      modalPresentationStyle = .pageSheet
      tiebaConfigureSheet(
        detents: [.large],
        prefersGrabberVisible: true,
        preferredCornerRadius: 28
      )
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    if let keyboardObserver {
      NotificationCenter.default.removeObserver(keyboardObserver)
    }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    buildUI()
    observeKeyboard()
    if isMandatory {
      updateConfirmState()
    }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    scrollView.flashScrollIndicators()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    if isMandatory {
      updateInputBorderColor()
    }
  }

  // MARK: - 界面搭建

  private func buildUI() {
    let tint = TiebaChromeTheme.current.tint
    let pixel = 1 / max(traitCollection.displayScale, 1)
    view.backgroundColor = .systemGroupedBackground

    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.alwaysBounceVertical = true
    scrollView.keyboardDismissMode = .interactive
    view.addSubview(scrollView)

    let tapDismiss = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
    tapDismiss.cancelsTouchesInView = false
    scrollView.addGestureRecognizer(tapDismiss)

    contentStack.translatesAutoresizingMaskIntoConstraints = false
    contentStack.axis = .vertical
    contentStack.spacing = 16
    contentStack.alignment = .fill
    scrollView.addSubview(contentStack)

    // 顶部图标 + 标题区
    contentStack.addArrangedSubview(makeHeaderSection())

    // 三条核心声明卡片
    contentStack.addArrangedSubview(makeClausesCard())

    // 底部确认区（首次启动需手打验证 / 只读模式显示已同意状态）
    if isMandatory {
      contentStack.addArrangedSubview(makeInputCard(tint: tint))
    } else if TiebaInteractionDisclaimer.isAccepted {
      contentStack.addArrangedSubview(makeAcceptedBadge())
    }

    // 底部固定操作栏
    footerContainer.translatesAutoresizingMaskIntoConstraints = false
    footerContainer.backgroundColor = .systemGroupedBackground
    view.addSubview(footerContainer)

    footerHairline.translatesAutoresizingMaskIntoConstraints = false
    footerHairline.backgroundColor = .separator
    footerContainer.addSubview(footerHairline)

    let buttonTitle = isMandatory ? "同意并继续使用" : "我知道了"
    if #available(iOS 15.0, *) {
      var buttonConfig = UIButton.Configuration.filled()
      buttonConfig.title = buttonTitle
      buttonConfig.cornerStyle = .capsule
      buttonConfig.baseBackgroundColor = tint
      buttonConfig.baseForegroundColor = .white
      buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 20, bottom: 14, trailing: 20)
      buttonConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var outgoing = incoming
        outgoing.font = .systemFont(ofSize: 16, weight: .semibold)
        return outgoing
      }
      actionButton.configuration = buttonConfig
    } else {
      actionButton.tiebaApplyLegacyStyle(
        title: buttonTitle,
        font: .systemFont(ofSize: 16, weight: .semibold),
        foregroundColor: .white,
        backgroundColor: tint,
        cornerRadius: 25,
        insets: UIEdgeInsets(top: 14, left: 20, bottom: 14, right: 20)
      )
    }
    actionButton.translatesAutoresizingMaskIntoConstraints = false
    actionButton.addTarget(self, action: #selector(handlePrimaryAction), for: .touchUpInside)
    footerContainer.addSubview(actionButton)

    let bottomConstraint = footerContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    footerBottomConstraint = bottomConstraint

    let widthCap = contentStack.widthAnchor.constraint(lessThanOrEqualToConstant: 560)
    let fillWidth = contentStack.widthAnchor.constraint(
      equalTo: scrollView.frameLayoutGuide.widthAnchor,
      constant: -32
    )
    fillWidth.priority = UILayoutPriority(999)

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      scrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),

      scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

      contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 20),
      contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -20),
      contentStack.centerXAnchor.constraint(equalTo: scrollView.contentLayoutGuide.centerXAnchor),
      contentStack.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 16),
      contentStack.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -16),
      widthCap,
      fillWidth,

      footerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      footerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      bottomConstraint,

      footerHairline.topAnchor.constraint(equalTo: footerContainer.topAnchor),
      footerHairline.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor),
      footerHairline.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor),
      footerHairline.heightAnchor.constraint(equalToConstant: pixel),

      actionButton.topAnchor.constraint(equalTo: footerHairline.bottomAnchor, constant: 12),
      actionButton.centerXAnchor.constraint(equalTo: footerContainer.centerXAnchor),
      actionButton.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
      actionButton.leadingAnchor.constraint(greaterThanOrEqualTo: footerContainer.safeAreaLayoutGuide.leadingAnchor, constant: 16),
      actionButton.trailingAnchor.constraint(lessThanOrEqualTo: footerContainer.safeAreaLayoutGuide.trailingAnchor, constant: -16),
      actionButton.bottomAnchor.constraint(equalTo: footerContainer.safeAreaLayoutGuide.bottomAnchor, constant: -12),
      actionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
    ])

    let preferredButtonWidth = actionButton.widthAnchor.constraint(
      equalTo: footerContainer.safeAreaLayoutGuide.widthAnchor,
      constant: -32
    )
    preferredButtonWidth.priority = .defaultHigh
    preferredButtonWidth.isActive = true
  }

  private func makeHeaderSection() -> UIView {
    let iconBadge = UIView()
    iconBadge.translatesAutoresizingMaskIntoConstraints = false
    iconBadge.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.14)
    iconBadge.layer.cornerRadius = 28
    iconBadge.layer.cornerCurve = .continuous

    let iconView = UIImageView(
      image: UIImage(
        systemName: "exclamationmark.shield.fill",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
      )
    )
    iconView.tintColor = .systemOrange
    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconBadge.addSubview(iconView)

    let titleLabel = UILabel()
    titleLabel.text = "发帖、回复与私信免责声明"
    titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
    titleLabel.textColor = .label
    titleLabel.textAlignment = .center
    titleLabel.numberOfLines = 0

    let subtitleLabel = UILabel()
    subtitleLabel.text = isMandatory
      ? "首次使用 Tieba Plus 前，请完整阅读以下条款并手动输入确认语句"
      : "发帖、回复（含楼中楼）与私信功能使用须知"
    subtitleLabel.font = .systemFont(ofSize: 14, weight: .regular)
    subtitleLabel.textColor = .secondaryLabel
    subtitleLabel.textAlignment = .center
    subtitleLabel.numberOfLines = 0

    let stack = UIStackView(arrangedSubviews: [iconBadge, titleLabel, subtitleLabel])
    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 10
    stack.setCustomSpacing(6, after: titleLabel)

    NSLayoutConstraint.activate([
      iconBadge.widthAnchor.constraint(equalToConstant: 56),
      iconBadge.heightAnchor.constraint(equalToConstant: 56),
      iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
      iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
    ])
    return stack
  }

  private func makeClausesCard() -> UIView {
    let card = UIView()
    card.backgroundColor = .secondarySystemGroupedBackground
    card.layer.cornerRadius = 16
    card.layer.cornerCurve = .continuous

    let stack = UIStackView()
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.axis = .vertical
    stack.spacing = 14
    card.addSubview(stack)

    let pixel = 1 / max(traitCollection.displayScale, 1)
    for (index, clause) in Self.clauses.enumerated() {
      if index > 0 {
        let divider = UIView()
        divider.backgroundColor = .separator
        divider.heightAnchor.constraint(equalToConstant: pixel).isActive = true
        stack.addArrangedSubview(divider)
      }

      let titleLabel = UILabel()
      titleLabel.text = clause.title
      titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
      titleLabel.textColor = .label
      titleLabel.numberOfLines = 0

      let bodyLabel = UILabel()
      bodyLabel.text = clause.body
      bodyLabel.font = .systemFont(ofSize: 14, weight: .regular)
      bodyLabel.textColor = .secondaryLabel
      bodyLabel.numberOfLines = 0

      let clauseStack = UIStackView(arrangedSubviews: [titleLabel, bodyLabel])
      clauseStack.axis = .vertical
      clauseStack.spacing = 5
      stack.addArrangedSubview(clauseStack)
    }

    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
      stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
      stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
    ])
    return card
  }

  private func makeInputCard(tint: UIColor) -> UIView {
    let card = UIView()
    card.backgroundColor = .secondarySystemGroupedBackground
    card.layer.cornerRadius = 16
    card.layer.cornerCurve = .continuous

    let promptLabel = UILabel()
    promptLabel.text = "请手动输入以下确认语句后继续使用："
    promptLabel.font = .systemFont(ofSize: 14, weight: .medium)
    promptLabel.textColor = .label
    promptLabel.numberOfLines = 0

    let phrasePill = UIView()
    phrasePill.backgroundColor = tint.withAlphaComponent(0.10)
    phrasePill.layer.cornerRadius = 10
    phrasePill.layer.cornerCurve = .continuous

    let phraseLabel = UILabel()
    phraseLabel.translatesAutoresizingMaskIntoConstraints = false
    phraseLabel.text = TiebaInteractionDisclaimer.requiredPhrase
    phraseLabel.font = .systemFont(ofSize: 16, weight: .semibold)
    phraseLabel.textColor = tint
    phraseLabel.textAlignment = .center
    phraseLabel.numberOfLines = 0
    phrasePill.addSubview(phraseLabel)
    NSLayoutConstraint.activate([
      phraseLabel.topAnchor.constraint(equalTo: phrasePill.topAnchor, constant: 10),
      phraseLabel.bottomAnchor.constraint(equalTo: phrasePill.bottomAnchor, constant: -10),
      phraseLabel.leadingAnchor.constraint(equalTo: phrasePill.leadingAnchor, constant: 12),
      phraseLabel.trailingAnchor.constraint(equalTo: phrasePill.trailingAnchor, constant: -12),
    ])

    inputField.placeholder = "请输入：\(TiebaInteractionDisclaimer.requiredPhrase)"
    inputField.font = .systemFont(ofSize: 15, weight: .regular)
    inputField.textColor = .label
    inputField.backgroundColor = .tertiarySystemGroupedBackground
    inputField.layer.cornerRadius = 12
    inputField.layer.cornerCurve = .continuous
    inputField.layer.borderWidth = 1
    inputField.layer.borderColor = UIColor.separator.cgColor
    inputField.autocorrectionType = .no
    inputField.autocapitalizationType = .none
    inputField.clearButtonMode = .whileEditing
    inputField.returnKeyType = .done
    inputField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 1))
    inputField.leftViewMode = .always
    inputField.delegate = self
    inputField.addTarget(self, action: #selector(handleInputChanged), for: .editingChanged)
    inputField.heightAnchor.constraint(equalToConstant: 46).isActive = true

    validationLabel.font = .systemFont(ofSize: 12, weight: .medium)
    validationLabel.textColor = .secondaryLabel
    validationLabel.numberOfLines = 0

    let stack = UIStackView(arrangedSubviews: [promptLabel, phrasePill, inputField, validationLabel])
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.axis = .vertical
    stack.spacing = 10
    card.addSubview(stack)

    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
      stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
      stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
    ])
    return card
  }

  private func makeAcceptedBadge() -> UIView {
    let label = UILabel()
    label.text = "✓ 您已阅读并输入同意本免责声明"
    label.font = .systemFont(ofSize: 13, weight: .medium)
    label.textColor = .systemGreen
    label.textAlignment = .center
    label.numberOfLines = 0
    return label
  }

  // MARK: - 键盘适配

  private func observeKeyboard() {
    keyboardObserver = NotificationCenter.default.addObserver(
      forName: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard let info = notification.userInfo,
        let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
      else { return }
      let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
      let curveRaw = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
      onMain {
        self?.handleKeyboardFrame(endFrame: endFrame, duration: duration, curveRaw: curveRaw)
      }
    }
  }

  private func handleKeyboardFrame(endFrame: CGRect, duration: Double, curveRaw: UInt) {
    let localEnd = view.convert(endFrame, from: nil)
    let overlap = max(0, view.bounds.maxY - localEnd.minY)
    footerBottomConstraint?.constant = -overlap
    UIView.animate(
      withDuration: duration,
      delay: 0,
      options: UIView.AnimationOptions(rawValue: curveRaw << 16)
    ) {
      self.view.layoutIfNeeded()
      if overlap > 0, self.isMandatory {
        let bottomOffset = CGPoint(
          x: 0,
          y: max(0, self.scrollView.contentSize.height - self.scrollView.bounds.height + 12)
        )
        self.scrollView.setContentOffset(bottomOffset, animated: false)
      }
    }
  }

  // MARK: - 输入校验与动作

  @objc private func dismissKeyboard() {
    view.endEditing(true)
  }

  @objc private func handleInputChanged() {
    updateConfirmState()
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    if isPhraseMatched {
      handlePrimaryAction()
    } else {
      textField.resignFirstResponder()
    }
    return true
  }

  private var isPhraseMatched: Bool {
    guard inputField.markedTextRange == nil else { return false }
    let trimmed = (inputField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed == TiebaInteractionDisclaimer.requiredPhrase
  }

  private func updateConfirmState() {
    let raw = inputField.text ?? ""
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let matched = isPhraseMatched
    actionButton.isEnabled = matched
    actionButton.alpha = 1
    if #available(iOS 15.0, *) {
      var config = actionButton.configuration ?? .filled()
      config.baseBackgroundColor = matched ? TiebaChromeTheme.current.tint : .tertiarySystemFill
      config.baseForegroundColor = matched ? .white : .secondaryLabel
      actionButton.configuration = config
    } else {
      actionButton.tiebaApplyLegacyStyle(
        title: isMandatory ? "同意并继续使用" : "我知道了",
        font: .systemFont(ofSize: 16, weight: .semibold),
        foregroundColor: matched ? .white : .secondaryLabel,
        backgroundColor: matched ? TiebaChromeTheme.current.tint : .tertiarySystemFill,
        cornerRadius: 25,
        insets: UIEdgeInsets(top: 14, left: 20, bottom: 14, right: 20)
      )
    }

    if matched {
      validationLabel.text = "✓ 已核对一致，点击下方「同意并继续使用」即可进入应用"
      validationLabel.textColor = .systemGreen
    } else if trimmed.isEmpty {
      validationLabel.text = "需完整手动输入上方 12 字确认语句后方可解锁继续按钮"
      validationLabel.textColor = .secondaryLabel
    } else {
      validationLabel.text = "输入内容与确认语句尚未完全一致，请核对后继续输入"
      validationLabel.textColor = .systemOrange
    }
    updateInputBorderColor()
  }

  private func updateInputBorderColor() {
    let trimmed = (inputField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let color: UIColor
    if isPhraseMatched {
      color = .systemGreen
    } else if trimmed.isEmpty {
      color = .separator
    } else {
      color = .systemOrange
    }
    inputField.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
  }

  @objc private func handlePrimaryAction() {
    switch mode {
    case .readOnly:
      TiebaSceneHaptics.fire("press")
      dismiss(animated: true)
    case .mandatory(let onAccepted):
      guard isPhraseMatched else {
        TiebaSceneHaptics.fire("action-fail")
        return
      }
      TiebaInteractionDisclaimer.markAccepted()
      TiebaSceneHaptics.fire("action-success")
      view.endEditing(true)
      dismiss(animated: true) {
        onAccepted?()
      }
    }
  }
}
