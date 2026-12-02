// TiebaLite — 空/错状态与页内小件的共享实现
//
// 收敛本域此前逐字近似的多份实现：错误态 UIContentUnavailableConfiguration
//（三角 + 重试）8 份、TiebaStateContentView 三态 switch 2 份、空态占位行 4 份、
// 列表色板染色 7 份、统计列 3 份、头像+标题+按钮行 2 份。
//
// 调用方只给数据与回调；状态视图的按钮 id 恒为 "retry"（各页原约定未变）。

import UIKit

// MARK: - 系统空/错状态（iOS 17+ 走 UIContentUnavailableView，iOS 14–16 走原生 UIStackView 降级）

@available(iOS 17.0, *)
@MainActor
enum TiebaContentUnavailable {
  /// 错误态唯一入口：三角 + "加载失败" + 说明 + 重试。
  static func error(
    _ message: String,
    onRetry: @escaping () -> Void
  ) -> UIContentUnavailableConfiguration {
    var config = UIContentUnavailableConfiguration.empty()
    config.image = UIImage(systemName: "exclamationmark.triangle")
    config.text = "加载失败"
    config.secondaryText = message
    var button = UIButton.Configuration.borderedProminent()
    button.title = "重试"
    config.button = button
    // 原 JS Button 默认 haptic=true（ErrorState 的重试钮也走它）。
    config.buttonProperties.primaryAction = UIAction { _ in
      TiebaSceneHaptics.fire("press")
      onRetry()
    }
    return config
  }

  /// 空态：图标 + 标题/说明 + 可选按钮（无按钮 = 纯说明，如吧规空态）。
  static func empty(
    image: String,
    text: String,
    secondaryText: String? = nil,
    buttonTitle: String? = nil,
    buttonImage: String? = nil,
    onButton: (() -> Void)? = nil
  ) -> UIContentUnavailableConfiguration {
    var config = UIContentUnavailableConfiguration.empty()
    config.image = UIImage(systemName: image)
    config.text = text
    config.secondaryText = secondaryText
    if let buttonTitle {
      var button = UIButton.Configuration.borderedProminent()
      button.title = buttonTitle
      if let buttonImage { button.image = UIImage(systemName: buttonImage) }
      config.button = button
      if let onButton {
        config.buttonProperties.primaryAction = UIAction { _ in
          TiebaSceneHaptics.fire("press")
          onButton()
        }
      }
    }
    return config
  }
}

/// 跨 iOS 14–27 的空态 / 错误态 / 加载态视图容器：
/// - iOS 17+ 内部直接挂载系统 `UIContentUnavailableView`；
/// - iOS 14–16 用纯 UIKit StackView + SF Symbol + 标签 + 胶囊按钮还原同形排版。
final class TiebaUnavailableView: UIView {
  private var nativeView: UIView?
  private let legacyStack = UIStackView()
  private let legacySpinner = UIActivityIndicatorView(style: .large)
  private let legacyImageView = UIImageView()
  private let legacyTitleLabel = UILabel()
  private let legacySecondaryLabel = UILabel()
  private let legacyButton = UIButton(type: .system)
  private var legacyImageSizeConstraints: [NSLayoutConstraint] = []
  private var legacyAction: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    if #available(iOS 17.0, *) {
      let view = UIContentUnavailableView(configuration: .empty())
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
      NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: leadingAnchor),
        view.trailingAnchor.constraint(equalTo: trailingAnchor),
        view.topAnchor.constraint(equalTo: topAnchor),
        view.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
      nativeView = view
    } else {
      setUpLegacy()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private func setUpLegacy() {
    legacyStack.axis = .vertical
    legacyStack.alignment = .center
    legacyStack.spacing = 10
    legacyStack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(legacyStack)

    legacySpinner.hidesWhenStopped = true
    legacyImageView.contentMode = .scaleAspectFit
    legacyImageView.tintColor = .secondaryLabel
    legacyTitleLabel.font = .preferredFont(forTextStyle: .title3)
    legacyTitleLabel.textColor = .label
    legacyTitleLabel.textAlignment = .center
    legacyTitleLabel.numberOfLines = 0
    legacySecondaryLabel.font = .preferredFont(forTextStyle: .subheadline)
    legacySecondaryLabel.textColor = .secondaryLabel
    legacySecondaryLabel.textAlignment = .center
    legacySecondaryLabel.numberOfLines = 0
    legacyButton.addAction(UIAction { [weak self] _ in
      TiebaSceneHaptics.fire("press")
      self?.legacyAction?()
    }, for: .touchUpInside)

    for sub in [legacySpinner, legacyImageView, legacyTitleLabel, legacySecondaryLabel, legacyButton] as [UIView] {
      sub.isHidden = true
      legacyStack.addArrangedSubview(sub)
    }
    legacyStack.setCustomSpacing(16, after: legacySecondaryLabel)
    NSLayoutConstraint.activate([
      legacyStack.centerXAnchor.constraint(equalTo: centerXAnchor),
      legacyStack.centerYAnchor.constraint(equalTo: centerYAnchor),
      legacyStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
      legacyStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
      legacyStack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 16),
      legacyStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -16),
    ])
  }

  /// 挂加载态（转圈）。
  func showLoading(text: String? = nil) {
    if #available(iOS 17.0, *), let view = nativeView as? UIContentUnavailableView {
      var config = UIContentUnavailableConfiguration.loading()
      if let text { config.text = text }
      view.configuration = config
      isHidden = false
      return
    }
    legacyImageView.isHidden = true
    legacySecondaryLabel.isHidden = true
    legacyButton.isHidden = true
    legacyAction = nil
    legacySpinner.isHidden = false
    legacySpinner.startAnimating()
    if let text, !text.isEmpty {
      legacyTitleLabel.font = .preferredFont(forTextStyle: .subheadline)
      legacyTitleLabel.textColor = .secondaryLabel
      legacyTitleLabel.text = text
      legacyTitleLabel.isHidden = false
    } else {
      legacyTitleLabel.isHidden = true
    }
    isHidden = false
  }

  /// 挂错误态（三角 + 重试）并显示自身。
  func showError(_ message: String, onRetry: @escaping () -> Void) {
    if #available(iOS 17.0, *), let view = nativeView as? UIContentUnavailableView {
      view.configuration = TiebaContentUnavailable.error(message, onRetry: onRetry)
      isHidden = false
      return
    }
    applyEmpty(
      image: "exclamationmark.triangle",
      text: "加载失败",
      secondaryText: message,
      buttonTitle: "重试",
      onButton: onRetry
    )
    isHidden = false
  }

  /// 挂空态并显示自身（可选按钮）。
  func showEmpty(
    image: String,
    text: String,
    secondaryText: String? = nil,
    buttonTitle: String? = nil,
    buttonImage: String? = nil,
    onButton: (() -> Void)? = nil
  ) {
    if #available(iOS 17.0, *), let view = nativeView as? UIContentUnavailableView {
      view.configuration = TiebaContentUnavailable.empty(
        image: image,
        text: text,
        secondaryText: secondaryText,
        buttonTitle: buttonTitle,
        buttonImage: buttonImage,
        onButton: onButton
      )
      isHidden = false
      return
    }
    applyEmpty(
      image: image,
      text: text,
      secondaryText: secondaryText,
      buttonTitle: buttonTitle,
      buttonImage: buttonImage,
      onButton: onButton
    )
    isHidden = false
  }

  /// 通用内容装配（供 TiebaStateContentView / TiebaSubpostsViewController 等自定义样式场景使用）。
  func applyEmpty(
    image: String?,
    text: String?,
    secondaryText: String? = nil,
    imageColor: UIColor? = nil,
    imageSize: CGFloat? = nil,
    textFont: UIFont? = nil,
    textColor: UIColor? = nil,
    secondaryFont: UIFont? = nil,
    secondaryColor: UIColor? = nil,
    buttonTitle: String? = nil,
    buttonImage: String? = nil,
    onButton: (() -> Void)? = nil
  ) {
    if #available(iOS 17.0, *), let view = nativeView as? UIContentUnavailableView {
      var config = UIContentUnavailableConfiguration.empty()
      if let image, !image.isEmpty {
        config.image = UIImage(
          systemName: image,
          withConfiguration: UIImage.SymbolConfiguration(pointSize: imageSize ?? 48, weight: .regular)
        )
        config.imageProperties.tintColor = imageColor
        if let imageSize {
          config.imageProperties.maximumSize = CGSize(width: imageSize, height: imageSize)
        }
      }
      config.text = text
      if let textFont { config.textProperties.font = textFont }
      if let textColor { config.textProperties.color = textColor }
      config.secondaryText = secondaryText
      if let secondaryFont { config.secondaryTextProperties.font = secondaryFont }
      if let secondaryColor { config.secondaryTextProperties.color = secondaryColor }
      if let buttonTitle {
        var button = UIButton.Configuration.borderedProminent()
        button.title = buttonTitle
        if let buttonImage { button.image = UIImage(systemName: buttonImage) }
        config.button = button
        if let onButton {
          config.buttonProperties.primaryAction = UIAction { _ in
            TiebaSceneHaptics.fire("press")
            onButton()
          }
        }
      }
      view.configuration = config
      return
    }

    legacySpinner.stopAnimating()
    legacySpinner.isHidden = true
    NSLayoutConstraint.deactivate(legacyImageSizeConstraints)
    legacyImageSizeConstraints.removeAll()
    if let image, !image.isEmpty {
      let side = imageSize ?? 48
      legacyImageView.image = UIImage(
        systemName: image,
        withConfiguration: UIImage.SymbolConfiguration(pointSize: side, weight: .regular)
      )
      legacyImageView.tintColor = imageColor ?? .secondaryLabel
      let w = legacyImageView.widthAnchor.constraint(lessThanOrEqualToConstant: side + 8)
      let h = legacyImageView.heightAnchor.constraint(lessThanOrEqualToConstant: side + 8)
      NSLayoutConstraint.activate([w, h])
      legacyImageSizeConstraints = [w, h]
      legacyImageView.isHidden = false
    } else {
      legacyImageView.image = nil
      legacyImageView.isHidden = true
    }

    if let text, !text.isEmpty {
      legacyTitleLabel.font = textFont ?? .systemFont(ofSize: 18, weight: .semibold)
      legacyTitleLabel.textColor = textColor ?? .label
      legacyTitleLabel.text = text
      legacyTitleLabel.isHidden = false
    } else {
      legacyTitleLabel.text = nil
      legacyTitleLabel.isHidden = true
    }

    if let secondaryText, !secondaryText.isEmpty {
      legacySecondaryLabel.font = secondaryFont ?? .preferredFont(forTextStyle: .subheadline)
      legacySecondaryLabel.textColor = secondaryColor ?? .secondaryLabel
      legacySecondaryLabel.text = secondaryText
      legacySecondaryLabel.isHidden = false
    } else {
      legacySecondaryLabel.text = nil
      legacySecondaryLabel.isHidden = true
    }

    legacyAction = onButton
    if let buttonTitle {
      let icon = buttonImage.flatMap { UIImage(systemName: $0) }
      if #available(iOS 15.0, *) {
        var cfg = UIButton.Configuration.filled()
        cfg.cornerStyle = .capsule
        cfg.title = buttonTitle
        cfg.image = icon
        cfg.imagePadding = icon == nil ? 0 : 6
        legacyButton.configuration = cfg
      } else {
        legacyButton.tiebaApplyLegacyStyle(
          title: buttonTitle,
          image: icon,
          font: .systemFont(ofSize: 15, weight: .semibold),
          foregroundColor: .white,
          backgroundColor: tintColor ?? .systemBlue,
          cornerRadius: 18,
          insets: UIEdgeInsets(top: 9, left: 20, bottom: 9, right: 20),
          imagePadding: icon == nil ? 0 : 6
        )
      }
      legacyButton.isHidden = false
    } else {
      legacyButton.isHidden = true
    }
  }
}

// MARK: - 列表状态视图三态（TiebaStateContentView）

/// 列表页三态：加载（转圈/骨架由视图的 skeletonVariant 决定）/ 空 / 错。
enum TiebaListStateKind {
  case loading
  case empty(image: String, title: String, subtitle: String, refresh: Bool)
  case error(String)
}

extension TiebaStateContentView {
  /// 三态统一应用（错误态与 UIContentUnavailable 版同形：三角 + 重试 id "retry"）。
  func applyListState(_ state: TiebaListStateKind) {
    switch state {
    case .loading:
      showsSpinner = true
      imageName = nil
      text = nil
      secondaryText = nil
      buttons = []
    case .empty(let image, let title, let subtitle, let refresh):
      showsSpinner = false
      imageName = image
      text = title
      secondaryText = subtitle
      buttons = refresh
        ? [TiebaStateButton(raw: ["id": "retry", "title": "刷新", "style": "borderedProminent", "capsule": true])]
        : []
    case .error(let message):
      showsSpinner = false
      imageName = "exclamationmark.triangle"
      text = "加载失败"
      secondaryText = message
      buttons = [
        TiebaStateButton(raw: ["id": "retry", "title": "重试", "style": "borderedProminent", "capsule": true])
      ]
    }
  }
}

// MARK: - 空态占位行（simple 行的 summary 变体）

enum TiebaEmptyPlaceholderRow {
  /// 空 tab 的占位行：列表头仍在、滚动不塌。
  static func make(
    a11y: String,
    icon: String,
    title: String,
    subtitle: String,
    marginH: Double = 10,
    marginV: Double = 4,
    colors: [String: Any]? = nil
  ) -> [String: Any] {
    var row: [String: Any] = [
      "variant": "summary",
      "a11y": a11y,
      "icon": icon,
      "iconSize": 20,
      "iconBox": 40,
      "iconBoxRadius": 12,
      "title": title,
      "titleSize": 16,
      "titleWeight": 600,
      "subtitle": subtitle,
      "subtitleSize": 13,
      "subtitleWeight": 400,
      "subtitleMarginTop": 2,
      "marginH": marginH,
      "marginV": marginV,
    ]
    if let colors { row["colors"] = colors }
    return row
  }
}

// MARK: - 列表色板染色

enum TiebaChromePalette {
  /// 列表色板 = 默认语义色 + 导航壳主色（primary/chip/onChip 三键，与底栏强调色一致）。
  static func listPalette() -> TiebaSimpleRowPalette {
    var palette = TiebaSimpleRowPalette.default
    let tint = TiebaChromeTheme.current.tint
    palette.base.primary = tint
    return palette
  }
}

// MARK: - 统计列（值 + 标签）

/// 统计列：竖排 = 值上标签下（页宽等分统计行）；横排 = 值左标签右（资料卡
/// 统计行）。点击由调用方接 target（默认不可交互）。
final class TiebaStatColumnView: UIControl {
  enum Axis {
    case vertical
    case horizontal
  }

  private let valueLabel = UILabel()
  private let labelLabel = UILabel()

  init(axis: Axis, valueFont: UIFont, labelFont: UIFont, spacing: CGFloat = 2) {
    super.init(frame: .zero)
    valueLabel.font = valueFont
    valueLabel.adjustsFontForContentSizeCategory = true
    labelLabel.font = labelFont
    labelLabel.adjustsFontForContentSizeCategory = true
    if axis == .vertical {
      valueLabel.textAlignment = .center
      labelLabel.textAlignment = .center
    }
    let stack = UIStackView(arrangedSubviews: [valueLabel, labelLabel])
    stack.axis = axis == .vertical ? .vertical : .horizontal
    stack.spacing = spacing
    stack.alignment = axis == .vertical ? .center : .firstBaseline
    stack.isUserInteractionEnabled = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func configure(value: String, label: String, valueColor: UIColor, labelColor: UIColor) {
    valueLabel.text = value
    valueLabel.textColor = valueColor
    labelLabel.text = label
    labelLabel.textColor = labelColor
    isAccessibilityElement = true
    accessibilityLabel = "\(label) \(value)"
  }
}

/// 页宽等分统计行（N 列 + hairline 竖分隔）。列数随数据增删，数据更新只改文本。
final class TiebaStatColumnsRow: UIView {
  enum SeparatorStyle {
    /// 分隔线上下各内缩 inset（统计行自带留白）。
    case fill(inset: CGFloat)
    /// 固定高度。
    case fixed(height: CGFloat)
  }

  private let valueFont: UIFont
  private let labelFont: UIFont
  private let separatorStyle: SeparatorStyle
  private let stack = UIStackView()
  private var columns: [TiebaStatColumnView] = []
  private var separators: [UIView] = []

  init(valueFont: UIFont, labelFont: UIFont, separator: SeparatorStyle) {
    self.valueFont = valueFont
    self.labelFont = labelFont
    separatorStyle = separator
    super.init(frame: .zero)
    stack.axis = .horizontal
    stack.distribution = .fillEqually
    stack.alignment = .center
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 更新各列（列数按数据增删）。
  func setColumns(values: [String], labels: [String], valueColor: UIColor, labelColor: UIColor) {
    while columns.count < values.count {
      let column = TiebaStatColumnView(axis: .vertical, valueFont: valueFont, labelFont: labelFont)
      stack.addArrangedSubview(column)
      columns.append(column)
    }
    while columns.count > values.count, let last = columns.popLast() {
      stack.removeArrangedSubview(last)
      last.removeFromSuperview()
    }
    rebuildSeparators()
    for (index, column) in columns.enumerated() {
      column.configure(
        value: values[index],
        label: labels[index],
        valueColor: valueColor,
        labelColor: labelColor
      )
    }
  }

  private func rebuildSeparators() {
    for separator in separators {
      separator.removeFromSuperview()
    }
    separators.removeAll()
    guard columns.count > 1 else { return }
    for index in 1..<columns.count {
      let divider = UIView()
      divider.backgroundColor = .separator
      divider.translatesAutoresizingMaskIntoConstraints = false
      addSubview(divider)
      var constraints = [
        divider.centerXAnchor.constraint(equalTo: columns[index].leadingAnchor),
        divider.centerYAnchor.constraint(equalTo: centerYAnchor),
        divider.widthAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)),
      ]
      switch separatorStyle {
      case .fill(let inset):
        constraints.append(
          divider.heightAnchor.constraint(equalTo: heightAnchor, constant: -inset * 2)
        )
      case .fixed(let height):
        constraints.append(divider.heightAnchor.constraint(equalToConstant: height))
      }
      NSLayoutConstraint.activate(constraints)
      separators.append(divider)
    }
  }
}

// MARK: - 头像 + 标题列 + 按钮列（吧名片 / 用户资料卡的同一行几何）

/// 横向行：头像（定宽、垂直居中）+ 标题列（吸收剩余宽）+ 按钮列（贴右）。
/// 标题列/按钮列的内容由调用方装入（本视图只管行级几何）。
final class TiebaAvatarHeaderRow: UIView {
  let avatarView: TiebaForumAvatarView
  let titleColumn = UIStackView()
  let actionRow = UIStackView()

  init(
    avatarSize: CGFloat,
    avatarSpacing: CGFloat,
    columnSpacing: CGFloat,
    titleSpacing: CGFloat = 4
  ) {
    avatarView = TiebaForumAvatarView(size: avatarSize)
    super.init(frame: .zero)
    titleColumn.axis = .vertical
    // .fill 而不是 .leading：标题列宽度由外层行给，label 必须被压到该宽度才会
    // 截断（.leading 下按固有宽度溢出，会压到右侧按钮上）。
    titleColumn.alignment = .fill
    titleColumn.spacing = titleSpacing
    titleColumn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    actionRow.axis = .horizontal
    actionRow.spacing = 6
    actionRow.alignment = .center
    actionRow.setContentHuggingPriority(.required, for: .horizontal)
    actionRow.setContentCompressionResistancePriority(.required, for: .horizontal)
    avatarView.setContentHuggingPriority(.required, for: .horizontal)
    avatarView.setContentCompressionResistancePriority(.required, for: .horizontal)

    let row = UIStackView(arrangedSubviews: [avatarView, titleColumn, actionRow])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = columnSpacing
    row.setCustomSpacing(avatarSpacing, after: avatarView)
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor),
      row.trailingAnchor.constraint(equalTo: trailingAnchor),
      row.topAnchor.constraint(equalTo: topAnchor),
      row.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
