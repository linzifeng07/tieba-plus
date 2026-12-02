// 吧内发新主题贴编辑器（标题 + 正文 + 多图上传 + 贴吧表情 + 按吧保存草稿 + 风控验证码）。
import UIKit

final class TiebaThreadComposerViewController: UIViewController, UITextViewDelegate {
  private let forumId: String
  private let forumName: String
  private let onPublished: (TiebaThreadActionAPI.NewThreadResult) -> Void

  private let headerBar = UIView()
  private let cancelButton = UIButton(type: .system)
  private let titleLabel = UILabel()
  private let publishButton = UIButton(type: .system)
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let headerHairline = UIView()

  private let subjectField = UITextField()
  private let subjectHairline = UIView()
  private let bodyTextView = UITextView()
  private let bodyPlaceholder = UILabel()
  private let statusLabel = UILabel()

  private let attachmentStrip = TiebaComposerAttachmentStripView()
  private var attachmentHeightConstraint: NSLayoutConstraint?

  private let emoticonStrip = TiebaComposerEmoticonStripView()
  private var emoticonHeightConstraint: NSLayoutConstraint?
  private var showsEmoticons = false

  private let toolbar = UIView()
  private let toolbarHairline = UIView()
  private let photoButton = UIButton(type: .system)
  private let emoticonButton = UIButton(type: .system)
  private let disclaimerButton = UIButton(type: .system)
  private let countLabel = UILabel()
  private var toolbarBottomConstraint: NSLayoutConstraint?

  private var selectedImageUris: [String] = []
  private var isSubmitting = false
  private static let maxImages = 9

  private var titleDraftKey: String { "@tiebalite:draft_thread_title_\(forumName)" }
  private var bodyDraftKey: String { "@tiebalite:draft_thread_body_\(forumName)" }

  init(
    forumId: String,
    forumName: String,
    onPublished: @escaping (TiebaThreadActionAPI.NewThreadResult) -> Void
  ) {
    self.forumId = forumId
    self.forumName = forumName.hasSuffix("吧") ? String(forumName.dropLast()) : forumName
    self.onPublished = onPublished
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .pageSheet
    tiebaConfigureSheet(
      detents: [.large],
      prefersGrabberVisible: true,
      preferredCornerRadius: 28
    )
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    buildUI()
    restoreDraft()
    observeKeyboard()
    updatePublishState()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if (subjectField.text ?? "").isEmpty {
      subjectField.becomeFirstResponder()
    } else {
      bodyTextView.becomeFirstResponder()
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    saveDraftIfNeeded()
  }

  // MARK: - UI

  private func buildUI() {
    let tint = TiebaChromeTheme.current.tint
    let pixel = 1 / max(traitCollection.displayScale, 1)
    view.backgroundColor = .systemBackground

    headerBar.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(headerBar)

    cancelButton.setTitle("取消", for: .normal)
    cancelButton.titleLabel?.font = .systemFont(ofSize: 16)
    cancelButton.tintColor = .secondaryLabel
    cancelButton.addTarget(self, action: #selector(handleCancel), for: .touchUpInside)

    titleLabel.text = "发帖到 \(forumName)吧"
    titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
    titleLabel.textColor = .label
    titleLabel.textAlignment = .center
    titleLabel.lineBreakMode = .byTruncatingTail

    if #available(iOS 15.0, *) {
      var publishConfig = UIButton.Configuration.filled()
      publishConfig.title = "发布"
      publishConfig.cornerStyle = .capsule
      publishConfig.baseBackgroundColor = tint
      publishConfig.baseForegroundColor = .white
      publishConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16)
      publishButton.configuration = publishConfig
    } else {
      publishButton.tiebaApplyLegacyStyle(
        title: "发布",
        font: .systemFont(ofSize: 15, weight: .semibold),
        foregroundColor: .white,
        backgroundColor: tint,
        cornerRadius: 15,
        insets: UIEdgeInsets(top: 6, left: 16, bottom: 6, right: 16)
      )
    }
    publishButton.addTarget(self, action: #selector(handlePublish), for: .touchUpInside)

    spinner.hidesWhenStopped = true
    headerHairline.backgroundColor = .separator

    for subview in [cancelButton, titleLabel, publishButton, spinner, headerHairline] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      headerBar.addSubview(subview)
    }

    subjectField.translatesAutoresizingMaskIntoConstraints = false
    subjectField.placeholder = "标题（选填，建议 31 字内）"
    subjectField.font = .systemFont(ofSize: 18, weight: .semibold)
    subjectField.textColor = .label
    subjectField.clearButtonMode = .whileEditing
    subjectField.addTarget(self, action: #selector(handleSubjectChanged), for: .editingChanged)
    view.addSubview(subjectField)

    subjectHairline.translatesAutoresizingMaskIntoConstraints = false
    subjectHairline.backgroundColor = .separator
    view.addSubview(subjectHairline)

    bodyTextView.translatesAutoresizingMaskIntoConstraints = false
    bodyTextView.font = .systemFont(ofSize: 16)
    bodyTextView.textColor = .label
    bodyTextView.backgroundColor = .clear
    bodyTextView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
    bodyTextView.delegate = self
    bodyTextView.alwaysBounceVertical = true
    view.addSubview(bodyTextView)

    bodyPlaceholder.translatesAutoresizingMaskIntoConstraints = false
    bodyPlaceholder.text = "说点什么…"
    bodyPlaceholder.font = .systemFont(ofSize: 16)
    bodyPlaceholder.textColor = .placeholderText
    bodyTextView.addSubview(bodyPlaceholder)

    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
    statusLabel.textColor = .secondaryLabel
    statusLabel.isHidden = true
    view.addSubview(statusLabel)

    attachmentStrip.translatesAutoresizingMaskIntoConstraints = false
    attachmentStrip.onRemove = { [weak self] index in
      guard let self, self.selectedImageUris.indices.contains(index) else { return }
      self.selectedImageUris.remove(at: index)
      self.syncAttachments()
      self.updatePublishState()
    }
    view.addSubview(attachmentStrip)

    emoticonStrip.translatesAutoresizingMaskIntoConstraints = false
    emoticonStrip.isHidden = true
    emoticonStrip.onSelect = { [weak self] name in
      self?.insertEmoticon(name: name)
    }
    view.addSubview(emoticonStrip)

    toolbar.translatesAutoresizingMaskIntoConstraints = false
    toolbar.backgroundColor = .secondarySystemBackground
    view.addSubview(toolbar)

    toolbarHairline.translatesAutoresizingMaskIntoConstraints = false
    toolbarHairline.backgroundColor = .separator
    toolbar.addSubview(toolbarHairline)

    photoButton.translatesAutoresizingMaskIntoConstraints = false
    photoButton.setImage(
      UIImage(systemName: "photo.on.rectangle.angled", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19)),
      for: .normal
    )
    photoButton.tintColor = tint
    photoButton.accessibilityLabel = "添加图片"
    photoButton.addTarget(self, action: #selector(handlePickImages), for: .touchUpInside)
    toolbar.addSubview(photoButton)

    emoticonButton.translatesAutoresizingMaskIntoConstraints = false
    emoticonButton.setImage(
      UIImage(systemName: "face.smiling", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19)),
      for: .normal
    )
    emoticonButton.tintColor = tint
    emoticonButton.accessibilityLabel = "贴吧表情"
    emoticonButton.addTarget(self, action: #selector(handleToggleEmoticons), for: .touchUpInside)
    toolbar.addSubview(emoticonButton)

    let disclaimerIcon = UIImage(
      systemName: "exclamationmark.shield",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
    )
    if #available(iOS 15.0, *) {
      var disclaimerConfig = UIButton.Configuration.plain()
      disclaimerConfig.image = disclaimerIcon
      disclaimerConfig.title = "免责声明"
      disclaimerConfig.imagePadding = 4
      disclaimerConfig.baseForegroundColor = .secondaryLabel
      disclaimerConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
      disclaimerConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var outgoing = incoming
        outgoing.font = .systemFont(ofSize: 12, weight: .regular)
        return outgoing
      }
      disclaimerButton.configuration = disclaimerConfig
    } else {
      disclaimerButton.tiebaApplyLegacyStyle(
        title: "免责声明",
        image: disclaimerIcon,
        font: .systemFont(ofSize: 12, weight: .regular),
        foregroundColor: .secondaryLabel,
        insets: UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 8),
        imagePadding: 4
      )
    }
    disclaimerButton.translatesAutoresizingMaskIntoConstraints = false
    disclaimerButton.accessibilityLabel = "查看发帖免责声明"
    disclaimerButton.addTarget(self, action: #selector(handleShowDisclaimer), for: .touchUpInside)
    toolbar.addSubview(disclaimerButton)

    countLabel.translatesAutoresizingMaskIntoConstraints = false
    countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    countLabel.textColor = .secondaryLabel
    toolbar.addSubview(countLabel)

    let attachHeight = attachmentStrip.heightAnchor.constraint(equalToConstant: 0)
    attachmentHeightConstraint = attachHeight
    let emoHeight = emoticonStrip.heightAnchor.constraint(equalToConstant: 0)
    emoticonHeightConstraint = emoHeight
    let bottom = toolbar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
    toolbarBottomConstraint = bottom

    NSLayoutConstraint.activate([
      headerBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
      headerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      headerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      headerBar.heightAnchor.constraint(equalToConstant: 48),

      cancelButton.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 16),
      cancelButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

      publishButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -16),
      publishButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

      spinner.centerXAnchor.constraint(equalTo: publishButton.centerXAnchor),
      spinner.centerYAnchor.constraint(equalTo: publishButton.centerYAnchor),

      titleLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
      titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: cancelButton.trailingAnchor, constant: 12),
      titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: publishButton.leadingAnchor, constant: -12),
      titleLabel.centerXAnchor.constraint(equalTo: headerBar.centerXAnchor),

      headerHairline.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
      headerHairline.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
      headerHairline.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
      headerHairline.heightAnchor.constraint(equalToConstant: pixel),

      subjectField.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: 6),
      subjectField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      subjectField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      subjectField.heightAnchor.constraint(equalToConstant: 44),

      subjectHairline.topAnchor.constraint(equalTo: subjectField.bottomAnchor, constant: 4),
      subjectHairline.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      subjectHairline.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      subjectHairline.heightAnchor.constraint(equalToConstant: pixel),

      bodyTextView.topAnchor.constraint(equalTo: subjectHairline.bottomAnchor),
      bodyTextView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      bodyTextView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      bodyTextView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -4),

      bodyPlaceholder.topAnchor.constraint(equalTo: bodyTextView.topAnchor, constant: 12),
      bodyPlaceholder.leadingAnchor.constraint(equalTo: bodyTextView.leadingAnchor, constant: 17),

      statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      statusLabel.bottomAnchor.constraint(equalTo: attachmentStrip.topAnchor, constant: -4),

      attachmentStrip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      attachmentStrip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      attachmentStrip.bottomAnchor.constraint(equalTo: emoticonStrip.topAnchor),
      attachHeight,

      emoticonStrip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      emoticonStrip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      emoticonStrip.bottomAnchor.constraint(equalTo: toolbar.topAnchor),
      emoHeight,

      toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      toolbar.heightAnchor.constraint(equalToConstant: 44),
      bottom,

      toolbarHairline.topAnchor.constraint(equalTo: toolbar.topAnchor),
      toolbarHairline.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
      toolbarHairline.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
      toolbarHairline.heightAnchor.constraint(equalToConstant: pixel),

      photoButton.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 12),
      photoButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
      photoButton.widthAnchor.constraint(equalToConstant: 40),
      photoButton.heightAnchor.constraint(equalToConstant: 40),

      emoticonButton.leadingAnchor.constraint(equalTo: photoButton.trailingAnchor, constant: 6),
      emoticonButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
      emoticonButton.widthAnchor.constraint(equalToConstant: 40),
      emoticonButton.heightAnchor.constraint(equalToConstant: 40),

      disclaimerButton.leadingAnchor.constraint(equalTo: emoticonButton.trailingAnchor, constant: 4),
      disclaimerButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

      countLabel.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -16),
      countLabel.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
    ])
  }

  private func observeKeyboard() {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleKeyboardFrame(_:)),
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil
    )
  }

  @objc private func handleKeyboardFrame(_ notification: Notification) {
    guard let info = notification.userInfo,
          let endFrame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
    else { return }
    let localFrame = view.convert(endFrame, from: nil)
    let overlap = max(0, view.bounds.maxY - localFrame.minY - view.safeAreaInsets.bottom)
    let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
    toolbarBottomConstraint?.constant = -overlap
    UIView.animate(withDuration: duration) {
      self.view.layoutIfNeeded()
    }
  }

  // MARK: - 交互

  func textViewDidChange(_ textView: UITextView) {
    updatePublishState()
  }

  @objc private func handleSubjectChanged() {
    updatePublishState()
  }

  private func updatePublishState() {
    let title = (subjectField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let body = bodyTextView.text ?? ""
    bodyPlaceholder.isHidden = !body.isEmpty
    let hasPayload = !title.isEmpty || !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !selectedImageUris.isEmpty
    publishButton.isEnabled = hasPayload && !isSubmitting
    publishButton.alpha = isSubmitting ? 0 : (hasPayload ? 1 : 0.45)
    photoButton.isEnabled = !isSubmitting && selectedImageUris.count < Self.maxImages
    emoticonButton.isEnabled = !isSubmitting
    countLabel.text = "\(body.count) 字" + (selectedImageUris.isEmpty ? "" : " · \(selectedImageUris.count)/\(Self.maxImages) 图")
  }

  private func syncAttachments() {
    attachmentStrip.setUris(selectedImageUris)
    attachmentHeightConstraint?.constant = selectedImageUris.isEmpty ? 0 : 76
    UIView.animate(withDuration: 0.2) { self.view.layoutIfNeeded() }
  }

  private func insertEmoticon(name: String) {
    TiebaSceneHaptics.fire("press")
    bodyTextView.insertText("#(\(name))")
    updatePublishState()
  }

  @objc private func handleCancel() {
    saveDraftIfNeeded()
    dismiss(animated: true)
  }

  @objc private func handleToggleEmoticons() {
    TiebaSceneHaptics.fire("toggle")
    showsEmoticons.toggle()
    emoticonStrip.isHidden = !showsEmoticons
    emoticonHeightConstraint?.constant = showsEmoticons ? 52 : 0
    UIView.animate(withDuration: 0.2) { self.view.layoutIfNeeded() }
  }

  @objc private func handlePickImages() {
    let remaining = Self.maxImages - selectedImageUris.count
    guard remaining > 0 else { return }
    TiebaSceneHaptics.fire("press")
    TiebaPhotoPicker.presentMultipleImages(maxCount: remaining, from: self) { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let uris):
        guard !uris.isEmpty else { return }
        self.selectedImageUris.append(contentsOf: uris.prefix(remaining))
        self.syncAttachments()
        self.updatePublishState()
      case .failure(let error):
        self.showErrorAlert(error.localizedDescription)
      }
    }
  }

  @objc private func handleShowDisclaimer() {
    TiebaSceneHaptics.fire("press")
    view.endEditing(true)
    TiebaInteractionDisclaimer.presentReadOnly(from: self)
  }

  @objc private func handlePublish() {
    TiebaInteractionDisclaimer.ensureAccepted(from: self) { [weak self] in
      self?.submit(vcode: nil, vcodeMD5: nil, vcodeType: nil, uploadedMarkups: nil)
    }
  }

  private func submit(
    vcode: String?,
    vcodeMD5: String?,
    vcodeType: String?,
    uploadedMarkups: [String]?
  ) {
    guard !isSubmitting else { return }
    let titleText = (subjectField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let bodyText = (bodyTextView.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !titleText.isEmpty || !bodyText.isEmpty || !selectedImageUris.isEmpty else { return }

    isSubmitting = true
    spinner.startAnimating()
    updatePublishState()
    let imageUris = selectedImageUris
    let forumId = self.forumId
    let forumName = self.forumName
    let isCaptchaRetry = vcode != nil

    Task { @MainActor in
      var resolvedMarkups = uploadedMarkups ?? []
      do {
        if uploadedMarkups == nil, !imageUris.isEmpty {
          resolvedMarkups = []
          for (index, uri) in imageUris.enumerated() {
            setStatus("正在上传图片 \(index + 1)/\(imageUris.count)…")
            let uploaded = try await TiebaImageUploadAPI.upload(fileUri: uri, forumId: forumId)
            resolvedMarkups.append(uploaded.inlineMarkup)
          }
        }
        setStatus("正在发布主题贴…")
        var contentParts: [String] = []
        if !bodyText.isEmpty { contentParts.append(bodyText) }
        if !resolvedMarkups.isEmpty { contentParts.append(resolvedMarkups.joined(separator: "\n")) }
        let finalContent = contentParts.joined(separator: "\n")

        let result = try await TiebaThreadActionAPI.addThread(
          forumId: forumId,
          forumName: forumName,
          title: titleText,
          content: finalContent,
          vcode: vcode,
          vcodeMD5: vcodeMD5,
          vcodeType: vcodeType
        )
        clearDraft()
        setStatus(nil)
        spinner.stopAnimating()
        isSubmitting = false
        TiebaSceneHaptics.fire("action-success")
        dismiss(animated: true) {
          self.onPublished(result)
        }
      } catch TiebaWriteAPIError.captchaRequired(let challenge) {
        setStatus(nil)
        spinner.stopAnimating()
        isSubmitting = false
        updatePublishState()
        TiebaCaptchaPrompt.present(
          from: self,
          challenge: challenge,
          isRetry: isCaptchaRetry
        ) { [weak self] code in
          self?.submit(
            vcode: code,
            vcodeMD5: challenge.md5,
            vcodeType: challenge.type,
            uploadedMarkups: resolvedMarkups
          )
        }
      } catch {
        setStatus(nil)
        spinner.stopAnimating()
        isSubmitting = false
        updatePublishState()
        TiebaSceneHaptics.fire("action-fail")
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        showErrorAlert(detail.isEmpty ? "发布失败，请稍后重试" : detail)
      }
    }
  }

  private func setStatus(_ text: String?) {
    statusLabel.text = text
    statusLabel.isHidden = (text?.isEmpty ?? true)
  }

  private func showErrorAlert(_ message: String) {
    let alert = UIAlertController(title: "发布失败", message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "知道了", style: .default))
    present(alert, animated: true)
  }

  // MARK: - 草稿

  private func restoreDraft() {
    if let title = TiebaKvStore.shared.get(key: titleDraftKey), !title.isEmpty {
      subjectField.text = title
    }
    if let body = TiebaKvStore.shared.get(key: bodyDraftKey), !body.isEmpty {
      bodyTextView.text = body
    }
  }

  private func saveDraftIfNeeded() {
    let title = (subjectField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let body = (bodyTextView.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if title.isEmpty {
      try? TiebaKvStore.shared.remove(key: titleDraftKey)
    } else {
      try? TiebaKvStore.shared.set(key: titleDraftKey, value: title)
    }
    if body.isEmpty {
      try? TiebaKvStore.shared.remove(key: bodyDraftKey)
    } else {
      try? TiebaKvStore.shared.set(key: bodyDraftKey, value: body)
    }
  }

  private func clearDraft() {
    try? TiebaKvStore.shared.remove(key: titleDraftKey)
    try? TiebaKvStore.shared.remove(key: bodyDraftKey)
  }
}
