// 原生私信聊天页（TiebaNativeScreen）：
// - 左右聊天气泡（文本 + 贴吧表情内联渲染 + 图片缩略图点击全屏看大图）
// - 实时接收推送消息、已读回执（显示「已读」）、发送中菊花与失败红叹号点击重试
// - 底部输入栏：选图发送（PHPicker 多图，自动上传图床并以 msgType=2 发送）、
//   贴吧经典表情条（复用 TiebaComposerEmoticonStripView）、自适应多行输入框与发送按钮。
import NukeExtensions
import UIKit

final class TiebaChatViewController: UIViewController, TiebaNativeScreen {
  var screenTitle: String? { peerDisplayName }
  var screenRightBarItems: [UIBarButtonItem]? { rightBarItems() }

  private let peerUid: Int64
  private var peerName: String
  private var peerPortrait: String
  private var myPortrait: String = ""

  private var peerDisplayName: String {
    let trimmed = peerName.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "用户 \(peerUid)" : trimmed
  }

  private let tableView = UITableView(frame: .zero, style: .plain)
  private let emptyLabel = UILabel()
  private let pill = TiebaPhotoBrowserPillView()

  // 底部输入区
  private let composerContainer = UIView()
  private let composerHairline = UIView()
  private let emoticonStrip = TiebaComposerEmoticonStripView()
  private let inputBar = UIView()
  private let photoButton = UIButton(type: .system)
  private let emoticonButton = UIButton(type: .system)
  private let textView = UITextView()
  private let placeholderLabel = UILabel()
  private let sendButton = UIButton(type: .system)

  private var composerBottomConstraint: NSLayoutConstraint?
  private var emoticonHeightConstraint: NSLayoutConstraint?
  private var textViewHeightConstraint: NSLayoutConstraint?
  private var isEmoticonStripOpen = false
  private var isKeyboardVisible = false

  private var messages: [TiebaDMMessage] = []
  private var peerReadMsgId: Int64 = 0
  private var didInitialScroll = false

  init(uid: String, name: String, portrait: String) {
    self.peerUid = Int64(uid) ?? 0
    self.peerName = name
    self.peerPortrait = TiebaSimpleRowParser.cleanPortrait(portrait)
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    myPortrait = TiebaSession.currentAccount()?.portrait ?? ""
    if let existing = TiebaIMClient.shared.conversation(peerUid: peerUid) {
      if peerName.isEmpty { peerName = existing.peerName }
      if peerPortrait.isEmpty { peerPortrait = existing.peerPortrait }
      peerReadMsgId = existing.peerReadMsgId
    }
    buildSubviews()
    applyTheme()
    installObservers()
    reloadMessages(scrollToBottom: true, animated: false)
    fetchPeerProfileIfNeeded()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    TiebaIMClient.shared.activeChatPeerUid = peerUid
    TiebaIMClient.shared.ensureConversationMetadata(
      peerUid: peerUid,
      peerName: peerName,
      peerPortrait: peerPortrait
    )
    TiebaIMClient.shared.markConversationRead(peerUid: peerUid)
    TiebaIMClient.shared.connectAndSyncIfNeeded(forceSync: true)
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if TiebaIMClient.shared.activeChatPeerUid == peerUid {
      TiebaIMClient.shared.activeChatPeerUid = nil
    }
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  func screenThemeDidChange() {
    applyTheme()
  }

  // MARK: - 导航栏按钮

  private func rightBarItems() -> [UIBarButtonItem] {
    let profileItem = UIBarButtonItem(
      image: UIImage(systemName: "person.circle"),
      style: .plain,
      target: nil,
      action: nil
    )
    profileItem.accessibilityLabel = "查看对方主页"
    profileItem.tintColor = TiebaChromeTheme.current.navTint
    profileItem.primaryAction = UIAction { [weak self] _ in
      guard let self, self.peerUid > 0 else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.user(uid: String(self.peerUid)))
    }

    let syncItem = UIBarButtonItem(
      image: UIImage(systemName: "arrow.clockwise"),
      style: .plain,
      target: nil,
      action: nil
    )
    syncItem.accessibilityLabel = "同步私信"
    syncItem.tintColor = TiebaChromeTheme.current.navTint
    syncItem.primaryAction = UIAction { [weak self] _ in
      self?.syncMessagesManually()
    }

    let disclaimerItem = UIBarButtonItem(
      image: UIImage(systemName: "exclamationmark.shield"),
      style: .plain,
      target: nil,
      action: nil
    )
    disclaimerItem.accessibilityLabel = "发帖、回复与私信免责声明"
    disclaimerItem.tintColor = TiebaChromeTheme.current.navTint
    disclaimerItem.primaryAction = UIAction { [weak self] _ in
      guard let self else { return }
      TiebaSceneHaptics.fire("press")
      self.handleDismissInput()
      TiebaInteractionDisclaimer.presentReadOnly(from: self)
    }

    return [profileItem, syncItem, disclaimerItem]
  }

  // MARK: - 界面搭建

  private func buildSubviews() {
    tableView.translatesAutoresizingMaskIntoConstraints = false
    tableView.backgroundColor = .clear
    tableView.separatorStyle = .none
    tableView.allowsSelection = false
    tableView.keyboardDismissMode = .interactive
    tableView.contentInset = UIEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
    tableView.rowHeight = UITableView.automaticDimension
    tableView.estimatedRowHeight = 68
    tableView.dataSource = self
    tableView.register(TiebaDMMessageCell.self, forCellReuseIdentifier: TiebaDMMessageCell.reuseId)
    let tapDismiss = UITapGestureRecognizer(target: self, action: #selector(handleDismissInput))
    tapDismiss.cancelsTouchesInView = false
    tableView.addGestureRecognizer(tapDismiss)
    view.addSubview(tableView)

    emptyLabel.translatesAutoresizingMaskIntoConstraints = false
    emptyLabel.text = "发条消息开始聊天吧"
    emptyLabel.font = .systemFont(ofSize: 14, weight: .regular)
    emptyLabel.textColor = .tertiaryLabel
    emptyLabel.textAlignment = .center
    view.addSubview(emptyLabel)

    composerContainer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(composerContainer)

    composerHairline.translatesAutoresizingMaskIntoConstraints = false
    composerContainer.addSubview(composerHairline)

    emoticonStrip.translatesAutoresizingMaskIntoConstraints = false
    emoticonStrip.isHidden = true
    emoticonStrip.onSelect = { [weak self] name in
      self?.insertEmoticon(name: name)
    }
    composerContainer.addSubview(emoticonStrip)

    inputBar.translatesAutoresizingMaskIntoConstraints = false
    composerContainer.addSubview(inputBar)

    let iconConfig = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
    photoButton.translatesAutoresizingMaskIntoConstraints = false
    photoButton.setImage(UIImage(systemName: "photo.on.rectangle.angled", withConfiguration: iconConfig), for: .normal)
    photoButton.accessibilityLabel = "发送图片"
    photoButton.addTarget(self, action: #selector(handlePickImages), for: .touchUpInside)
    inputBar.addSubview(photoButton)

    emoticonButton.translatesAutoresizingMaskIntoConstraints = false
    emoticonButton.setImage(UIImage(systemName: "face.smiling", withConfiguration: iconConfig), for: .normal)
    emoticonButton.accessibilityLabel = "贴吧表情"
    emoticonButton.addTarget(self, action: #selector(handleToggleEmoticons), for: .touchUpInside)
    inputBar.addSubview(emoticonButton)

    textView.translatesAutoresizingMaskIntoConstraints = false
    textView.font = .systemFont(ofSize: 15, weight: .regular)
    textView.layer.cornerRadius = 18
    textView.layer.cornerCurve = .continuous
    textView.textContainerInset = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
    textView.isScrollEnabled = false
    textView.delegate = self
    inputBar.addSubview(textView)

    placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
    placeholderLabel.text = "发私信…"
    placeholderLabel.font = .systemFont(ofSize: 15, weight: .regular)
    placeholderLabel.textColor = .placeholderText
    placeholderLabel.isUserInteractionEnabled = false
    textView.addSubview(placeholderLabel)

    let sendImage = UIImage(
      systemName: "arrow.up",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .bold)
    )
    if #available(iOS 15.0, *) {
      var sendCfg = UIButton.Configuration.filled()
      sendCfg.image = sendImage
      sendCfg.cornerStyle = .capsule
      sendCfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
      sendButton.configuration = sendCfg
    } else {
      sendButton.tiebaApplyLegacyStyle(
        image: sendImage,
        foregroundColor: .white,
        backgroundColor: TiebaChromeTheme.current.tint.withAlphaComponent(0.32),
        cornerRadius: 17,
        insets: UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
      )
    }
    sendButton.translatesAutoresizingMaskIntoConstraints = false
    sendButton.accessibilityLabel = "发送"
    sendButton.addTarget(self, action: #selector(handleSendText), for: .touchUpInside)
    inputBar.addSubview(sendButton)

    pill.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(pill)

    let emoHeight = emoticonStrip.heightAnchor.constraint(equalToConstant: 0)
    emoticonHeightConstraint = emoHeight
    let tvHeight = textView.heightAnchor.constraint(equalToConstant: 36)
    textViewHeightConstraint = tvHeight
    let bottomConstraint = composerContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    composerBottomConstraint = bottomConstraint

    NSLayoutConstraint.activate([
      tableView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      tableView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      tableView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      tableView.bottomAnchor.constraint(equalTo: composerContainer.topAnchor),

      emptyLabel.centerXAnchor.constraint(equalTo: tableView.centerXAnchor),
      emptyLabel.centerYAnchor.constraint(equalTo: tableView.centerYAnchor),

      composerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      composerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      bottomConstraint,

      composerHairline.topAnchor.constraint(equalTo: composerContainer.topAnchor),
      composerHairline.leadingAnchor.constraint(equalTo: composerContainer.leadingAnchor),
      composerHairline.trailingAnchor.constraint(equalTo: composerContainer.trailingAnchor),
      composerHairline.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)),

      emoticonStrip.topAnchor.constraint(equalTo: composerHairline.bottomAnchor),
      emoticonStrip.leadingAnchor.constraint(equalTo: composerContainer.safeAreaLayoutGuide.leadingAnchor),
      emoticonStrip.trailingAnchor.constraint(equalTo: composerContainer.safeAreaLayoutGuide.trailingAnchor),
      emoHeight,

      inputBar.topAnchor.constraint(equalTo: emoticonStrip.bottomAnchor),
      inputBar.leadingAnchor.constraint(equalTo: composerContainer.safeAreaLayoutGuide.leadingAnchor),
      inputBar.trailingAnchor.constraint(equalTo: composerContainer.safeAreaLayoutGuide.trailingAnchor),
      inputBar.bottomAnchor.constraint(equalTo: composerContainer.safeAreaLayoutGuide.bottomAnchor),

      photoButton.leadingAnchor.constraint(equalTo: inputBar.leadingAnchor, constant: 10),
      photoButton.bottomAnchor.constraint(equalTo: inputBar.bottomAnchor, constant: -10),
      photoButton.widthAnchor.constraint(equalToConstant: 34),
      photoButton.heightAnchor.constraint(equalToConstant: 34),

      emoticonButton.leadingAnchor.constraint(equalTo: photoButton.trailingAnchor, constant: 2),
      emoticonButton.bottomAnchor.constraint(equalTo: inputBar.bottomAnchor, constant: -10),
      emoticonButton.widthAnchor.constraint(equalToConstant: 34),
      emoticonButton.heightAnchor.constraint(equalToConstant: 34),

      sendButton.trailingAnchor.constraint(equalTo: inputBar.trailingAnchor, constant: -12),
      sendButton.bottomAnchor.constraint(equalTo: inputBar.bottomAnchor, constant: -10),
      sendButton.widthAnchor.constraint(equalToConstant: 34),
      sendButton.heightAnchor.constraint(equalToConstant: 34),

      textView.topAnchor.constraint(equalTo: inputBar.topAnchor, constant: 8),
      textView.bottomAnchor.constraint(equalTo: inputBar.bottomAnchor, constant: -8),
      textView.leadingAnchor.constraint(equalTo: emoticonButton.trailingAnchor, constant: 6),
      textView.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -8),
      tvHeight,

      placeholderLabel.topAnchor.constraint(equalTo: textView.topAnchor, constant: 8),
      placeholderLabel.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 15),

      pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      pill.bottomAnchor.constraint(equalTo: composerContainer.topAnchor, constant: -12),
      pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.85),
      pill.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
    ])

    updateSendButtonState()
  }

  private func applyTheme() {
    let theme = TiebaChromeTheme.current
    view.backgroundColor = theme.background
    composerContainer.backgroundColor = theme.dark
      ? UIColor(white: 0.11, alpha: 1)
      : UIColor.secondarySystemBackground
    composerHairline.backgroundColor = .separator
    textView.backgroundColor = theme.dark
      ? UIColor(white: 1, alpha: 0.08)
      : UIColor.systemBackground
    textView.textColor = .label
    photoButton.tintColor = theme.tint
    emoticonButton.tintColor = theme.tint
    updateSendButtonState()
    tableView.reloadData()
  }

  private func installObservers() {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleIMUpdate(_:)),
      name: TiebaIMClient.didUpdateNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleKeyboardNotification(_:)),
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil
    )
  }

  @objc private func handleIMUpdate(_ notification: Notification) {
    if let scopedPeer = notification.userInfo?["peerUid"] as? Int64, scopedPeer != peerUid {
      return
    }
    let wasNearBottom = isNearBottom()
    let oldCount = messages.count
    reloadMessages(scrollToBottom: wasNearBottom || messages.isEmpty, animated: oldCount > 0)
  }

  @objc private func handleKeyboardNotification(_ notification: Notification) {
    handleKeyboardFrameChange(notification)
  }

  private func handleKeyboardFrameChange(_ notification: Notification) {
    guard let userInfo = notification.userInfo,
      let endFrame = (userInfo[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
    else { return }
    let duration = (userInfo[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
    let curveRaw = (userInfo[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
    let endInView = view.convert(endFrame, from: nil)
    let overlap = max(0, view.bounds.maxY - endInView.minY)
    let wasNearBottom = isNearBottom()
    isKeyboardVisible = overlap > 20

    composerBottomConstraint?.constant = -overlap
    UIView.animate(
      withDuration: duration,
      delay: 0,
      options: UIView.AnimationOptions(rawValue: curveRaw << 16)
    ) {
      self.view.layoutIfNeeded()
      if wasNearBottom, overlap > 0 {
        self.scrollToBottom(animated: false)
      }
    }
  }

  // MARK: - 数据同步

  private func reloadMessages(scrollToBottom shouldScroll: Bool, animated: Bool) {
    if let conv = TiebaIMClient.shared.conversation(peerUid: peerUid) {
      if !conv.peerName.isEmpty && (peerName.isEmpty || peerName.hasPrefix("用户 ")) {
        peerName = conv.peerName
        (parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
      }
      if !conv.peerPortrait.isEmpty && peerPortrait.isEmpty {
        peerPortrait = conv.peerPortrait
      }
      peerReadMsgId = conv.peerReadMsgId
    }

    messages = TiebaIMClient.shared.messages(peerUid: peerUid)
    emptyLabel.isHidden = !messages.isEmpty
    tableView.reloadData()

    if shouldScroll && !messages.isEmpty {
      DispatchQueue.main.async { [weak self] in
        self?.scrollToBottom(animated: animated && (self?.didInitialScroll ?? false))
        self?.didInitialScroll = true
      }
    }
  }

  private func fetchPeerProfileIfNeeded() {
    guard peerUid > 0, (peerName.isEmpty || peerName.hasPrefix("用户 ") || peerPortrait.isEmpty) else {
      return
    }
    Task { @MainActor [weak self] in
      guard let self else { return }
      guard let detail = try? await TiebaProfileAPI.profile(uid: String(self.peerUid)) else { return }
      self.peerName = detail.displayName
      self.peerPortrait = TiebaSimpleRowParser.cleanPortrait(detail.portrait)
      TiebaIMClient.shared.ensureConversationMetadata(
        peerUid: self.peerUid,
        peerName: self.peerName,
        peerPortrait: self.peerPortrait
      )
      (self.parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
      self.tableView.reloadData()
    }
  }

  private func syncMessagesManually() {
    TiebaSceneHaptics.fire("press")
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        _ = try await TiebaIMClient.shared.syncNow()
        self.pill.showResult(success: true, text: "已同步最新私信")
      } catch {
        self.pill.showResult(success: false, text: error.localizedDescription)
      }
    }
  }

  // MARK: - 发送与交互

  @objc private func handleDismissInput() {
    if textView.isFirstResponder {
      textView.resignFirstResponder()
    }
    if isEmoticonStripOpen {
      setEmoticonStripOpen(false)
    }
  }

  @objc private func handleToggleEmoticons() {
    TiebaSceneHaptics.fire("toggle")
    setEmoticonStripOpen(!isEmoticonStripOpen)
  }

  private func setEmoticonStripOpen(_ open: Bool) {
    isEmoticonStripOpen = open
    emoticonStrip.isHidden = !open
    emoticonHeightConstraint?.constant = open ? 52 : 0
    UIView.animate(withDuration: 0.2) {
      self.view.layoutIfNeeded()
    }
  }

  private func insertEmoticon(name: String) {
    TiebaSceneHaptics.fire("toggle")
    let token = "#(\(name))"
    if let range = textView.selectedTextRange {
      textView.replace(range, withText: token)
    } else {
      textView.text.append(token)
    }
    textViewDidChange(textView)
  }

  @objc private func handleSendText() {
    let text = textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    guard TiebaUserAPI.isLoggedIn else {
      TiebaNavigator.shared.navigate(.login)
      return
    }
    TiebaInteractionDisclaimer.ensureAccepted(from: self) { [weak self] in
      self?.performSendText()
    }
  }

  private func performSendText() {
    let text = textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    textView.text = ""
    textViewDidChange(textView)

    let targetUid = peerUid
    let targetName = peerDisplayName
    let targetPortrait = peerPortrait
    Task { @MainActor [weak self] in
      do {
        try await TiebaIMClient.shared.sendText(
          toUid: targetUid,
          peerName: targetName,
          peerPortrait: targetPortrait,
          text: text
        )
        self?.scrollToBottom(animated: true)
      } catch {
        self?.pill.showResult(success: false, text: error.localizedDescription)
      }
    }
  }

  @objc private func handlePickImages() {
    guard TiebaUserAPI.isLoggedIn else {
      TiebaNavigator.shared.navigate(.login)
      return
    }
    TiebaInteractionDisclaimer.ensureAccepted(from: self) { [weak self] in
      self?.performPickImages()
    }
  }

  private func performPickImages() {
    TiebaSceneHaptics.fire("press")
    handleDismissInput()
    TiebaPhotoPicker.presentMultipleImages(maxCount: 6, from: self) { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let uris):
        guard !uris.isEmpty else { return }
        self.sendPickedImages(uris)
      case .failure(let error):
        self.pill.showResult(success: false, text: error.localizedDescription)
      }
    }
  }

  private func sendPickedImages(_ uris: [String]) {
    let targetUid = peerUid
    let targetName = peerDisplayName
    let targetPortrait = peerPortrait
    Task { @MainActor [weak self] in
      for uri in uris {
        do {
          try await TiebaIMClient.shared.sendImage(
            toUid: targetUid,
            peerName: targetName,
            peerPortrait: targetPortrait,
            fileUri: uri
          )
          self?.scrollToBottom(animated: true)
        } catch {
          self?.pill.showResult(success: false, text: error.localizedDescription)
        }
      }
    }
  }

  private func handleRetryTap(message: TiebaDMMessage) {
    let detail = message.errorMessage.isEmpty ? "消息发送失败，是否重新发送？" : message.errorMessage
    let alert = UIAlertController(title: "发送失败", message: detail, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "重新发送", style: .default) { [weak self] _ in
      Task { @MainActor [weak self] in
        do {
          try await TiebaIMClient.shared.retryFailedMessage(message)
        } catch {
          self?.pill.showResult(success: false, text: error.localizedDescription)
        }
      }
    })
    present(alert, animated: true)
  }

  private func openImageViewer(message: TiebaDMMessage, sourceView: UIView) {
    let allImageMessages = messages.filter { $0.isImage }
    var items: [TiebaPhotoItem] = []
    var initialIndex = 0
    for item in allImageMessages {
      guard let url = resolveImageURL(for: item, preferBig: true) else { continue }
      let thumb = resolveImageURL(for: item, preferBig: false) ?? url
      if item.localId == message.localId {
        initialIndex = items.count
      }
      items.append(
        TiebaPhotoItem(
          url: url,
          thumbUrl: thumb,
          isLong: false,
          width: Double(item.imageWidth),
          height: Double(item.imageHeight)
        )
      )
    }
    guard !items.isEmpty else { return }
    let frame = sourceView.convert(sourceView.bounds, to: nil)
    TiebaPhotoBrowser.present(
      items: items,
      initialIndex: initialIndex,
      transition: TiebaPhotoTransition(frame: frame, contextTitle: nil)
    )
  }

  private func resolveImageURL(for message: TiebaDMMessage, preferBig: Bool) -> URL? {
    let remote = preferBig
      ? (message.bigImageURL.isEmpty ? message.imageURL : message.bigImageURL)
      : (message.imageURL.isEmpty ? message.bigImageURL : message.imageURL)
    if !remote.isEmpty, let url = URL(string: remote) {
      return url
    }
    if !message.localImageUri.isEmpty {
      if message.localImageUri.hasPrefix("file://"), let url = URL(string: message.localImageUri) {
        return url
      }
      return URL(fileURLWithPath: message.localImageUri)
    }
    return nil
  }

  // MARK: - 滚动与输入尺寸辅助

  private func isNearBottom() -> Bool {
    let visibleHeight = tableView.bounds.height - tableView.adjustedContentInset.top - tableView.adjustedContentInset.bottom
    guard visibleHeight > 0 else { return true }
    let maxOffset = max(0, tableView.contentSize.height - visibleHeight)
    return tableView.contentOffset.y >= maxOffset - 80
  }

  private func scrollToBottom(animated: Bool) {
    guard !messages.isEmpty else { return }
    let lastIndex = IndexPath(row: messages.count - 1, section: 0)
    tableView.scrollToRow(at: lastIndex, at: .bottom, animated: animated)
  }

  private func updateSendButtonState() {
    let hasText = !textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    sendButton.isEnabled = hasText
    let tint = TiebaChromeTheme.current.tint
    let backgroundColor = hasText ? tint : tint.withAlphaComponent(0.32)
    if #available(iOS 15.0, *) {
      var config = sendButton.configuration ?? .filled()
      config.baseBackgroundColor = backgroundColor
      config.baseForegroundColor = .white
      sendButton.configuration = config
    } else {
      sendButton.backgroundColor = backgroundColor
      sendButton.tintColor = .white
    }
  }
}

// MARK: - UITextViewDelegate

extension TiebaChatViewController: UITextViewDelegate {
  func textViewDidChange(_ textView: UITextView) {
    placeholderLabel.isHidden = !textView.text.isEmpty
    updateSendButtonState()
    let width = max(textView.bounds.width, 160)
    let fitting = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
    let clamped = min(max(ceil(fitting), 36), 110)
    textView.isScrollEnabled = fitting > 110
    if textViewHeightConstraint?.constant != clamped {
      textViewHeightConstraint?.constant = clamped
      view.layoutIfNeeded()
    }
  }
}

// MARK: - UITableViewDataSource

extension TiebaChatViewController: UITableViewDataSource {
  func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    messages.count
  }

  func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    guard let cell = tableView.dequeueReusableCell(
      withIdentifier: TiebaDMMessageCell.reuseId,
      for: indexPath
    ) as? TiebaDMMessageCell else {
      return UITableViewCell()
    }
    let message = messages[indexPath.row]
    let showTimestamp: Bool
    if indexPath.row == 0 {
      showTimestamp = message.createTime > 0
    } else {
      let prev = messages[indexPath.row - 1]
      showTimestamp = message.createTime > 0 && (message.createTime - prev.createTime) >= 300
    }
    let isLastOutgoing = message.isOutgoing && indexPath.row == messages.lastIndex(where: { $0.isOutgoing })
    let showReadLabel = isLastOutgoing
      && message.sendState == .sent
      && message.msgId > 0
      && peerReadMsgId >= message.msgId

    cell.configure(
      message: message,
      peerName: peerDisplayName,
      peerPortrait: peerPortrait,
      myPortrait: myPortrait,
      showTimestamp: showTimestamp,
      showReadLabel: showReadLabel
    )
    cell.onAvatarTap = { [weak self] isOutgoing in
      guard let self else { return }
      let uid = isOutgoing ? TiebaIMClient.shared.activeOwnerUid : String(self.peerUid)
      guard !uid.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.user(uid: uid))
    }
    cell.onImageTap = { [weak self] sourceView in
      self?.openImageViewer(message: message, sourceView: sourceView)
    }
    cell.onRetryTap = { [weak self] in
      self?.handleRetryTap(message: message)
    }
    cell.onCopyText = { [weak self] text in
      TiebaClipboard.setString(text)
      TiebaSceneHaptics.fire("action-success")
      self?.pill.showResult(success: true, text: "已复制消息文本")
    }
    cell.onRequestEmoticonReload = { [weak self] in
      self?.tableView.reloadData()
    }
    return cell
  }
}

// MARK: - 聊天气泡单元格

private final class TiebaDMMessageCell: UITableViewCell {
  static let reuseId = "TiebaDMMessageCell"

  var onAvatarTap: ((Bool) -> Void)?
  var onImageTap: ((UIView) -> Void)?
  var onRetryTap: (() -> Void)?
  var onCopyText: ((String) -> Void)?
  var onRequestEmoticonReload: (() -> Void)?

  private let timestampLabel = UILabel()
  private let rowContainer = UIView()
  private let leftAvatar = UIImageView()
  private let rightAvatar = UIImageView()
  private let bubbleView = UIView()
  private let messageLabel = UILabel()
  private let photoImageView = UIImageView()
  private let sendingSpinner = UIActivityIndicatorView(style: .medium)
  private let retryButton = UIButton(type: .system)
  private let readReceiptLabel = UILabel()

  private var timestampTopConstraint: NSLayoutConstraint?
  private var bubbleLeadingToAvatar: NSLayoutConstraint?
  private var bubbleTrailingToAvatar: NSLayoutConstraint?
  private var bubbleLeadingMin: NSLayoutConstraint?
  private var bubbleTrailingMax: NSLayoutConstraint?
  private var photoWidthConstraint: NSLayoutConstraint?
  private var photoHeightConstraint: NSLayoutConstraint?
  private var textConstraints: [NSLayoutConstraint] = []
  private var photoConstraints: [NSLayoutConstraint] = []
  private var readLabelHeightConstraint: NSLayoutConstraint?

  private var currentMessage: TiebaDMMessage?

  override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
    super.init(style: style, reuseIdentifier: reuseIdentifier)
    selectionStyle = .none
    backgroundColor = .clear
    contentView.backgroundColor = .clear
    buildSubviews()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func prepareForReuse() {
    super.prepareForReuse()
    NukeExtensions.cancelRequest(for: leftAvatar)
    NukeExtensions.cancelRequest(for: rightAvatar)
    NukeExtensions.cancelRequest(for: photoImageView)
    leftAvatar.image = nil
    rightAvatar.image = nil
    photoImageView.image = nil
    sendingSpinner.stopAnimating()
    retryButton.isHidden = true
  }

  private func buildSubviews() {
    timestampLabel.translatesAutoresizingMaskIntoConstraints = false
    timestampLabel.font = .systemFont(ofSize: 11, weight: .medium)
    timestampLabel.textColor = .tertiaryLabel
    timestampLabel.textAlignment = .center
    contentView.addSubview(timestampLabel)

    rowContainer.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(rowContainer)

    for (avatar, isRight) in [(leftAvatar, false), (rightAvatar, true)] {
      avatar.translatesAutoresizingMaskIntoConstraints = false
      avatar.contentMode = .scaleAspectFill
      avatar.clipsToBounds = true
      avatar.layer.cornerRadius = 18
      avatar.isUserInteractionEnabled = true
      avatar.tag = isRight ? 1 : 0
      avatar.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleAvatarTap(_:))))
      rowContainer.addSubview(avatar)
    }

    bubbleView.translatesAutoresizingMaskIntoConstraints = false
    bubbleView.layer.cornerRadius = 16
    bubbleView.layer.cornerCurve = .continuous
    bubbleView.clipsToBounds = true
    bubbleView.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:))))
    rowContainer.addSubview(bubbleView)

    messageLabel.translatesAutoresizingMaskIntoConstraints = false
    messageLabel.font = .systemFont(ofSize: 15.5, weight: .regular)
    messageLabel.numberOfLines = 0
    bubbleView.addSubview(messageLabel)

    photoImageView.translatesAutoresizingMaskIntoConstraints = false
    photoImageView.contentMode = .scaleAspectFill
    photoImageView.clipsToBounds = true
    photoImageView.isUserInteractionEnabled = true
    photoImageView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleImageTap)))
    bubbleView.addSubview(photoImageView)

    sendingSpinner.translatesAutoresizingMaskIntoConstraints = false
    sendingSpinner.hidesWhenStopped = true
    sendingSpinner.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
    rowContainer.addSubview(sendingSpinner)

    retryButton.translatesAutoresizingMaskIntoConstraints = false
    retryButton.setImage(UIImage(systemName: "exclamationmark.circle.fill"), for: .normal)
    retryButton.tintColor = .systemRed
    retryButton.isHidden = true
    retryButton.addTarget(self, action: #selector(handleRetryTap), for: .touchUpInside)
    rowContainer.addSubview(retryButton)

    readReceiptLabel.translatesAutoresizingMaskIntoConstraints = false
    readReceiptLabel.font = .systemFont(ofSize: 11, weight: .regular)
    readReceiptLabel.textColor = .tertiaryLabel
    readReceiptLabel.textAlignment = .right
    readReceiptLabel.text = "已读"
    contentView.addSubview(readReceiptLabel)

    let tsTop = rowContainer.topAnchor.constraint(equalTo: timestampLabel.bottomAnchor, constant: 6)
    timestampTopConstraint = tsTop

    let leadToAvatar = bubbleView.leadingAnchor.constraint(equalTo: leftAvatar.trailingAnchor, constant: 8)
    let trailToAvatar = bubbleView.trailingAnchor.constraint(equalTo: rightAvatar.leadingAnchor, constant: -8)
    let leadMin = bubbleView.leadingAnchor.constraint(greaterThanOrEqualTo: rowContainer.leadingAnchor, constant: 64)
    let trailMax = bubbleView.trailingAnchor.constraint(lessThanOrEqualTo: rowContainer.trailingAnchor, constant: -64)
    bubbleLeadingToAvatar = leadToAvatar
    bubbleTrailingToAvatar = trailToAvatar
    bubbleLeadingMin = leadMin
    bubbleTrailingMax = trailMax

    let pW = photoImageView.widthAnchor.constraint(equalToConstant: 160)
    let pH = photoImageView.heightAnchor.constraint(equalToConstant: 160)
    pW.priority = .defaultHigh
    pH.priority = .defaultHigh
    photoWidthConstraint = pW
    photoHeightConstraint = pH

    textConstraints = [
      messageLabel.topAnchor.constraint(equalTo: bubbleView.topAnchor, constant: 9),
      messageLabel.bottomAnchor.constraint(equalTo: bubbleView.bottomAnchor, constant: -9),
      messageLabel.leadingAnchor.constraint(equalTo: bubbleView.leadingAnchor, constant: 12),
      messageLabel.trailingAnchor.constraint(equalTo: bubbleView.trailingAnchor, constant: -12),
    ]
    photoConstraints = [
      photoImageView.topAnchor.constraint(equalTo: bubbleView.topAnchor),
      photoImageView.bottomAnchor.constraint(equalTo: bubbleView.bottomAnchor),
      photoImageView.leadingAnchor.constraint(equalTo: bubbleView.leadingAnchor),
      photoImageView.trailingAnchor.constraint(equalTo: bubbleView.trailingAnchor),
      pW,
      pH,
    ]

    let readH = readReceiptLabel.heightAnchor.constraint(equalToConstant: 0)
    readLabelHeightConstraint = readH

    NSLayoutConstraint.activate([
      timestampLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
      timestampLabel.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),

      tsTop,
      rowContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
      rowContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),

      leftAvatar.topAnchor.constraint(equalTo: rowContainer.topAnchor),
      leftAvatar.leadingAnchor.constraint(equalTo: rowContainer.leadingAnchor),
      leftAvatar.widthAnchor.constraint(equalToConstant: 36),
      leftAvatar.heightAnchor.constraint(equalToConstant: 36),

      rightAvatar.topAnchor.constraint(equalTo: rowContainer.topAnchor),
      rightAvatar.trailingAnchor.constraint(equalTo: rowContainer.trailingAnchor),
      rightAvatar.widthAnchor.constraint(equalToConstant: 36),
      rightAvatar.heightAnchor.constraint(equalToConstant: 36),

      bubbleView.topAnchor.constraint(equalTo: rowContainer.topAnchor),
      bubbleView.bottomAnchor.constraint(equalTo: rowContainer.bottomAnchor),
      rowContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),

      sendingSpinner.trailingAnchor.constraint(equalTo: bubbleView.leadingAnchor, constant: -6),
      sendingSpinner.centerYAnchor.constraint(equalTo: bubbleView.centerYAnchor),

      retryButton.trailingAnchor.constraint(equalTo: bubbleView.leadingAnchor, constant: -6),
      retryButton.centerYAnchor.constraint(equalTo: bubbleView.centerYAnchor),
      retryButton.widthAnchor.constraint(equalToConstant: 24),
      retryButton.heightAnchor.constraint(equalToConstant: 24),

      readReceiptLabel.topAnchor.constraint(equalTo: rowContainer.bottomAnchor, constant: 2),
      readReceiptLabel.trailingAnchor.constraint(equalTo: rightAvatar.leadingAnchor, constant: -10),
      readReceiptLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
      readH,
    ])
  }

  func configure(
    message: TiebaDMMessage,
    peerName: String,
    peerPortrait: String,
    myPortrait: String,
    showTimestamp: Bool,
    showReadLabel: Bool
  ) {
    currentMessage = message
    let theme = TiebaChromeTheme.current

    if showTimestamp {
      timestampLabel.text = Self.formatFullTime(message.createTime)
      timestampLabel.isHidden = false
      timestampTopConstraint?.constant = 8
    } else {
      timestampLabel.text = nil
      timestampLabel.isHidden = true
      timestampTopConstraint?.constant = 2
    }

    let isOut = message.isOutgoing
    leftAvatar.isHidden = isOut
    rightAvatar.isHidden = !isOut

    bubbleLeadingToAvatar?.isActive = !isOut
    bubbleTrailingMax?.isActive = !isOut
    bubbleTrailingToAvatar?.isActive = isOut
    bubbleLeadingMin?.isActive = isOut

    let targetAvatar = isOut ? rightAvatar : leftAvatar
    targetAvatar.backgroundColor = theme.tint.withAlphaComponent(0.15)
    let portrait = isOut ? myPortrait : peerPortrait
    if let url = TiebaSimpleRowParser.avatarURL(portrait) {
      let options = TiebaNuke.options(maxPixel: 108, mode: .fill, transition: false)
      loadImage(with: TiebaNuke.secureURL(url), options: options, into: targetAvatar)
    }

    if message.isImage {
      NSLayoutConstraint.deactivate(textConstraints)
      messageLabel.isHidden = true
      photoImageView.isHidden = false
      NSLayoutConstraint.activate(photoConstraints)

      bubbleView.backgroundColor = theme.dark ? UIColor(white: 1, alpha: 0.08) : UIColor.secondarySystemFill
      let fitted = Self.fitPhotoSize(width: message.imageWidth, height: message.imageHeight)
      photoWidthConstraint?.constant = fitted.width
      photoHeightConstraint?.constant = fitted.height

      loadBubblePhoto(message)
    } else {
      NSLayoutConstraint.deactivate(photoConstraints)
      photoImageView.isHidden = true
      messageLabel.isHidden = false
      NSLayoutConstraint.activate(textConstraints)

      if isOut {
        bubbleView.backgroundColor = theme.tint
        messageLabel.attributedText = buildAttributedText(
          message.displayText.isEmpty ? message.previewSummary : message.displayText,
          textColor: .white
        )
      } else {
        bubbleView.backgroundColor = theme.dark
          ? UIColor(white: 1, alpha: 0.11)
          : UIColor.secondarySystemGroupedBackground
        messageLabel.attributedText = buildAttributedText(
          message.displayText.isEmpty ? message.previewSummary : message.displayText,
          textColor: .label
        )
      }
    }

    if isOut {
      switch message.sendState {
      case .sending:
        sendingSpinner.startAnimating()
        retryButton.isHidden = true
      case .failed:
        sendingSpinner.stopAnimating()
        retryButton.isHidden = false
      case .sent:
        sendingSpinner.stopAnimating()
        retryButton.isHidden = true
      }
    } else {
      sendingSpinner.stopAnimating()
      retryButton.isHidden = true
    }

    readReceiptLabel.isHidden = !showReadLabel
    readLabelHeightConstraint?.constant = showReadLabel ? 14 : 0
  }

  private func loadBubblePhoto(_ message: TiebaDMMessage) {
    NukeExtensions.cancelRequest(for: photoImageView)
    photoImageView.image = nil

    let remoteStr = message.imageURL.isEmpty ? message.bigImageURL : message.imageURL
    if !remoteStr.isEmpty, let url = URL(string: remoteStr) {
      let options = TiebaNuke.options(maxPixel: 600, mode: .fit, transition: true)
      loadImage(with: TiebaNuke.secureURL(url), options: options, into: photoImageView)
      return
    }
    if !message.localImageUri.isEmpty {
      let localURL: URL
      if message.localImageUri.hasPrefix("file://"), let parsed = URL(string: message.localImageUri) {
        localURL = parsed
      } else {
        localURL = URL(fileURLWithPath: message.localImageUri)
      }
      if let data = try? Data(contentsOf: localURL), let image = UIImage(data: data) {
        photoImageView.image = image
      }
    }
  }

  /// 将文本中的贴吧经典表情 `#(滑稽)` 渲染为内联小图（缺失时异步加载并回调刷新）。
  private func buildAttributedText(_ raw: String, textColor: UIColor) -> NSAttributedString {
    let font = UIFont.systemFont(ofSize: 15.5, weight: .regular)
    let baseAttrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: textColor,
    ]
    guard raw.contains("#("),
      let regex = try? NSRegularExpression(pattern: #"#\(([^()\n]{1,12})\)"#)
    else {
      return NSAttributedString(string: raw, attributes: baseAttrs)
    }

    let ns = raw as NSString
    let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else {
      return NSAttributedString(string: raw, attributes: baseAttrs)
    }

    let result = NSMutableAttributedString()
    var cursor = 0
    var missingSources: [String] = []

    for match in matches {
      if match.range.location > cursor {
        let prefix = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
        result.append(NSAttributedString(string: prefix, attributes: baseAttrs))
      }
      let name = ns.substring(with: match.range(at: 1))
      if let num = TiebaViewModelMapper.emoticonNameMap[name] {
        let src = TiebaViewModelMapper.buildEmoticonSrc(num)
        if let image = TiebaEmoticonCache.shared.image(src: src) {
          let attachment = NSTextAttachment()
          attachment.image = image
          attachment.bounds = CGRect(x: 0, y: -4, width: 20, height: 20)
          result.append(NSAttributedString(attachment: attachment))
        } else {
          missingSources.append(src)
          result.append(NSAttributedString(string: ns.substring(with: match.range), attributes: baseAttrs))
        }
      } else {
        result.append(NSAttributedString(string: ns.substring(with: match.range), attributes: baseAttrs))
      }
      cursor = match.range.location + match.range.length
    }

    if cursor < ns.length {
      result.append(NSAttributedString(string: ns.substring(from: cursor), attributes: baseAttrs))
    }

    if !missingSources.isEmpty {
      TiebaEmoticonCache.shared.load(missingSources) { [weak self] in
        self?.onRequestEmoticonReload?()
      }
    }
    return result
  }

  private static func fitPhotoSize(width: Int, height: Int) -> CGSize {
    let maxW: CGFloat = 210
    let maxH: CGFloat = 260
    let minW: CGFloat = 96
    let minH: CGFloat = 72
    guard width > 0, height > 0 else { return CGSize(width: 168, height: 168) }
    let aspect = CGFloat(width) / CGFloat(height)
    var w: CGFloat
    var h: CGFloat
    if aspect >= 1 {
      w = min(maxW, max(minW, CGFloat(width) / 2))
      h = w / aspect
      if h < minH { h = minH }
    } else {
      h = min(maxH, max(minH, CGFloat(height) / 2))
      w = h * aspect
      if w < minW { w = minW }
    }
    return CGSize(width: min(maxW, round(w)), height: min(maxH, round(h)))
  }

  private static func formatFullTime(_ seconds: Int64) -> String {
    guard seconds > 0 else { return "" }
    let date = Date(timeIntervalSince1970: TimeInterval(seconds))
    let cal = Calendar.current
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    if cal.isDateInToday(date) {
      formatter.dateFormat = "HH:mm"
      return formatter.string(from: date)
    }
    if cal.isDateInYesterday(date) {
      formatter.dateFormat = "昨天 HH:mm"
      return formatter.string(from: date)
    }
    if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
      formatter.dateFormat = "MM月dd日 HH:mm"
      return formatter.string(from: date)
    }
    formatter.dateFormat = "yyyy年MM月dd日 HH:mm"
    return formatter.string(from: date)
  }

  @objc private func handleAvatarTap(_ gesture: UITapGestureRecognizer) {
    let isRight = (gesture.view?.tag ?? 0) == 1
    onAvatarTap?(isRight)
  }

  @objc private func handleImageTap() {
    onImageTap?(photoImageView)
  }

  @objc private func handleRetryTap() {
    onRetryTap?()
  }

  @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began, let message = currentMessage else { return }
    if message.isImage {
      onImageTap?(photoImageView)
    } else if !message.displayText.isEmpty {
      onCopyText?(message.displayText)
    }
  }
}
