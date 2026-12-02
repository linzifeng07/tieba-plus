// 贴子存档列表页（入口：我的 → 贴子存档）：
// 展示所有本地离线存档的贴子，支持单帖滑动更新/删除、顶栏一键全部更新，点击进入离线阅读页。
import UIKit

final class TiebaThreadArchiveListViewController: UIViewController, TiebaNativeScreen,
  UITableViewDataSource, UITableViewDelegate
{
  var screenTitle: String? {
    summaries.isEmpty ? "贴子存档" : "贴子存档（\(summaries.count)）"
  }

  var screenRightBarItems: [UIBarButtonItem]? {
    guard !summaries.isEmpty else { return nil }
    if isBatchUpdating {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.color = TiebaChromeTheme.current.tint
      spinner.startAnimating()
      let item = UIBarButtonItem(customView: spinner)
      item.accessibilityLabel = "正在批量更新存档"
      return [item]
    }
    let item = UIBarButtonItem(
      title: "全部更新",
      image: nil,
      primaryAction: UIAction { [weak self] _ in
        self?.handleBatchUpdate()
      }
    )
    item.tintColor = TiebaChromeTheme.current.tint
    return [item]
  }

  private let tableView = UITableView(frame: .zero, style: .insetGrouped)
  private let emptyView = UIContentUnavailableView(configuration: .empty())
  private let pill = TiebaPhotoBrowserPillView()

  private var summaries: [TiebaArchivedThreadSummary] = []
  private var syncingIds: Set<String> = []
  private var isBatchUpdating = false
  private nonisolated(unsafe) var storeToken: NSObjectProtocol?

  deinit {
    if let storeToken { NotificationCenter.default.removeObserver(storeToken) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground

    tableView.translatesAutoresizingMaskIntoConstraints = false
    tableView.dataSource = self
    tableView.delegate = self
    tableView.rowHeight = UITableView.automaticDimension
    tableView.estimatedRowHeight = 108
    tableView.register(TiebaThreadArchiveListCell.self, forCellReuseIdentifier: TiebaThreadArchiveListCell.reuseId)
    view.addSubview(tableView)

    var emptyConfig = UIContentUnavailableConfiguration.empty()
    emptyConfig.image = UIImage(systemName: "archivebox")
    emptyConfig.text = "暂无贴子存档"
    emptyConfig.secondaryText = "在贴子右上角或「更多」菜单中点击存档，即可离线保存正文、楼中楼，并在后续更新时保留被删除的楼层。"
    emptyView.configuration = emptyConfig
    emptyView.translatesAutoresizingMaskIntoConstraints = false
    emptyView.isHidden = true
    view.addSubview(emptyView)

    pill.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(pill)

    NSLayoutConstraint.activate([
      tableView.topAnchor.constraint(equalTo: view.topAnchor),
      tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      emptyView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      emptyView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      emptyView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      emptyView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

      pill.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
      pill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
      pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.86),
      pill.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
    ])

    storeToken = NotificationCenter.default.addObserver(
      forName: TiebaThreadArchiveStore.didChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.reloadLocal()
      }
    }

    reloadLocal()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    reloadLocal()
  }

  func screenThemeDidChange() {
    tableView.reloadData()
    tiebaRouteHost?.syncNativeScreenChrome()
  }

  // MARK: - 数据

  private func reloadLocal() {
    Task { @MainActor [weak self] in
      let loaded = await Task.detached(priority: .userInitiated) {
        TiebaThreadArchiveStore.shared.listSummaries()
      }.value
      guard let self else { return }
      self.summaries = loaded
      self.emptyView.isHidden = !loaded.isEmpty
      self.tableView.isHidden = loaded.isEmpty
      self.tableView.reloadData()
      self.tiebaRouteHost?.syncNativeScreenChrome()
    }
  }

  // MARK: - 更新与删除

  private func updateSingle(_ summary: TiebaArchivedThreadSummary) {
    guard !syncingIds.contains(summary.threadId) else { return }
    TiebaSceneHaptics.fire("press")
    syncingIds.insert(summary.threadId)
    tableView.reloadData()
    pill.show(text: "正在更新存档…", progress: nil)

    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.syncingIds.remove(summary.threadId)
        self.tableView.reloadData()
      }
      do {
        let report = try await TiebaThreadArchiveSyncService.shared.syncThread(
          threadId: summary.threadId,
          fallbackInfo: summary.asThreadInfo,
          onProgress: { [weak self] progress in
            self?.pill.show(text: progress.text, progress: progress.fraction)
          }
        )
        TiebaSceneHaptics.fire("action-success")
        self.pill.showResult(success: true, text: report.summaryText)
      } catch is CancellationError {
        self.pill.hide()
      } catch {
        TiebaSceneHaptics.fire("action-fail")
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        self.pill.showResult(success: false, text: detail.isEmpty ? "更新失败" : "更新失败：\(detail)")
      }
    }
  }

  private func handleBatchUpdate() {
    guard !isBatchUpdating, !summaries.isEmpty else { return }
    TiebaSceneHaptics.fire("press")
    isBatchUpdating = true
    tiebaRouteHost?.syncNativeScreenChrome()
    let targets = summaries

    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.isBatchUpdating = false
        self.syncingIds.removeAll()
        self.tableView.reloadData()
        self.tiebaRouteHost?.syncNativeScreenChrome()
      }
      var succeeded = 0
      var failed = 0
      var totalAddedFloors = 0
      var totalAddedSubs = 0
      var totalNewDeleted = 0
      for (index, item) in targets.enumerated() {
        self.syncingIds.insert(item.threadId)
        self.tableView.reloadData()
        self.pill.show(
          text: "正在更新 \(index + 1)/\(targets.count)：\(item.title.prefix(12))…",
          progress: Double(index) / Double(max(targets.count, 1))
        )
        do {
          let report = try await TiebaThreadArchiveSyncService.shared.syncThread(
            threadId: item.threadId,
            fallbackInfo: item.asThreadInfo
          )
          succeeded += 1
          totalAddedFloors += report.addedFloors
          totalAddedSubs += report.addedSubPosts
          totalNewDeleted += report.newlyDeletedFloors + report.newlyDeletedSubPosts
        } catch {
          failed += 1
        }
        self.syncingIds.remove(item.threadId)
      }
      var summaryParts: [String] = ["完成 \(succeeded)/\(targets.count) 帖"]
      if totalAddedFloors > 0 { summaryParts.append("新增 \(totalAddedFloors) 楼") }
      if totalAddedSubs > 0 { summaryParts.append("新增 \(totalAddedSubs) 楼中楼") }
      if totalNewDeleted > 0 { summaryParts.append("保留 \(totalNewDeleted) 条新删") }
      if failed > 0 { summaryParts.append("\(failed) 帖失败") }
      TiebaSceneHaptics.fire(failed == 0 ? "action-success" : "action-fail")
      self.pill.showResult(success: failed == 0, text: summaryParts.joined(separator: " · "))
    }
  }

  private func confirmDelete(_ summary: TiebaArchivedThreadSummary) {
    let titleText = summary.title.isEmpty ? "该贴子" : "「\(summary.title.prefix(24))」"
    let alert = UIAlertController(
      title: "删除本地存档？",
      message: "删除 \(titleText) 后，离线正文、楼中楼及保留的已删除楼层将被永久移除，无法恢复。",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
      TiebaSceneHaptics.fire("destructive")
      Task.detached(priority: .userInitiated) {
        try? TiebaThreadArchiveStore.shared.deleteArchive(threadId: summary.threadId)
      }
      self?.pill.showResult(success: true, text: "已删除存档")
    })
    (tiebaRouteHost ?? parent ?? self).present(alert, animated: true)
  }

  // MARK: - UITableViewDataSource / Delegate

  func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    summaries.count
  }

  func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(
      withIdentifier: TiebaThreadArchiveListCell.reuseId,
      for: indexPath
    ) as! TiebaThreadArchiveListCell
    let item = summaries[indexPath.row]
    let syncing = syncingIds.contains(item.threadId) || TiebaThreadArchiveSyncService.shared.isSyncing(threadId: item.threadId)
    cell.configure(summary: item, isSyncing: syncing)
    return cell
  }

  func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    guard summaries.indices.contains(indexPath.row) else { return }
    let item = summaries[indexPath.row]
    TiebaSceneHaptics.fire("press")
    TiebaNavigator.shared.navigate(.threadArchive(id: item.threadId))
  }

  func tableView(
    _ tableView: UITableView,
    trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
  ) -> UISwipeActionsConfiguration? {
    guard summaries.indices.contains(indexPath.row) else { return nil }
    let item = summaries[indexPath.row]

    let deleteAction = UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, done in
      self?.confirmDelete(item)
      done(true)
    }
    deleteAction.image = UIImage(systemName: "trash")

    let updateAction = UIContextualAction(style: .normal, title: "更新") { [weak self] _, _, done in
      self?.updateSingle(item)
      done(true)
    }
    updateAction.backgroundColor = TiebaChromeTheme.current.tint
    updateAction.image = UIImage(systemName: "arrow.triangle.2.circlepath")

    let config = UISwipeActionsConfiguration(actions: [deleteAction, updateAction])
    config.performsFirstActionWithFullSwipe = false
    return config
  }
}

// MARK: - 列表单元格

private final class TiebaThreadArchiveListCell: UITableViewCell {
  static let reuseId = "TiebaThreadArchiveListCell"

  private let titleLabel = UILabel()
  private let metaLabel = UILabel()
  private let badgeStack = UIStackView()
  private let syncSpinner = UIActivityIndicatorView(style: .medium)

  override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
    super.init(style: style, reuseIdentifier: reuseIdentifier)
    accessoryType = .disclosureIndicator

    titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
    titleLabel.textColor = .label
    titleLabel.numberOfLines = 2

    metaLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
    metaLabel.textColor = .secondaryLabel
    metaLabel.numberOfLines = 1

    badgeStack.axis = .horizontal
    badgeStack.spacing = 6
    badgeStack.alignment = .center

    let badgeSpacer = UIView()
    badgeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let badgeRow = UIStackView(arrangedSubviews: [badgeStack, badgeSpacer])
    badgeRow.axis = .horizontal
    badgeRow.alignment = .center

    let textColumn = UIStackView(arrangedSubviews: [titleLabel, metaLabel, badgeRow])
    textColumn.axis = .vertical
    textColumn.spacing = 6
    textColumn.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(textColumn)

    syncSpinner.hidesWhenStopped = true
    syncSpinner.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(syncSpinner)

    NSLayoutConstraint.activate([
      textColumn.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
      textColumn.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
      textColumn.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
      textColumn.trailingAnchor.constraint(equalTo: syncSpinner.leadingAnchor, constant: -8),

      syncSpinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      syncSpinner.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func configure(summary: TiebaArchivedThreadSummary, isSyncing: Bool) {
    titleLabel.text = summary.title.isEmpty ? "贴子 #\(summary.threadId)" : summary.title

    var metaParts: [String] = []
    if !summary.forumName.isEmpty {
      let forum = summary.forumName.hasSuffix("吧") ? summary.forumName : "\(summary.forumName)吧"
      metaParts.append(forum)
    }
    if !summary.displayName.isEmpty {
      metaParts.append(summary.displayName)
    }
    metaParts.append("更新于 \(TiebaArchiveFormat.shortTime(ms: summary.updatedAtMs))")
    metaLabel.text = metaParts.joined(separator: " · ")

    for view in badgeStack.arrangedSubviews {
      badgeStack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    badgeStack.addArrangedSubview(Self.makeBadge("\(summary.floorCount) 楼", tint: .secondaryLabel, bg: .tertiarySystemFill))
    if summary.subpostCount > 0 {
      badgeStack.addArrangedSubview(
        Self.makeBadge("\(summary.subpostCount) 楼中楼", tint: .secondaryLabel, bg: .tertiarySystemFill)
      )
    }
    if summary.totalDeletedCount > 0 {
      badgeStack.addArrangedSubview(
        Self.makeBadge(
          "保留 \(summary.totalDeletedCount) 已删",
          tint: .systemRed,
          bg: UIColor.systemRed.withAlphaComponent(0.14)
        )
      )
    }
    if summary.isThreadDeleted {
      badgeStack.addArrangedSubview(
        Self.makeBadge(
          "原帖已删",
          tint: .systemRed,
          bg: UIColor.systemRed.withAlphaComponent(0.14)
        )
      )
    }

    if isSyncing {
      syncSpinner.startAnimating()
      accessoryType = .none
    } else {
      syncSpinner.stopAnimating()
      accessoryType = .disclosureIndicator
    }
  }

  private static func makeBadge(_ text: String, tint: UIColor, bg: UIColor) -> UILabel {
    let label = TiebaArchivePillLabel()
    label.text = text
    label.font = .systemFont(ofSize: 11, weight: .medium)
    label.textColor = tint
    label.backgroundColor = bg
    label.layer.cornerRadius = 5
    label.layer.cornerCurve = .continuous
    label.clipsToBounds = true
    return label
  }
}

final class TiebaArchivePillLabel: UILabel {
  var insets = UIEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)

  override func drawText(in rect: CGRect) {
    super.drawText(in: rect.inset(by: insets))
  }

  override var intrinsicContentSize: CGSize {
    let base = super.intrinsicContentSize
    return CGSize(
      width: base.width + insets.left + insets.right,
      height: base.height + insets.top + insets.bottom
    )
  }
}

enum TiebaArchiveFormat {
  private static let sameYearFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "MM-dd HH:mm"
    return f
  }()

  private static let fullFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f
  }()

  static func shortTime(ms: Double) -> String {
    guard ms > 0 else { return "刚刚" }
    let date = Date(timeIntervalSince1970: ms / 1000)
    let delta = Date().timeIntervalSince(date)
    if delta >= 0, delta < 60 { return "刚刚" }
    if delta >= 0, delta < 3600 { return "\(Int(delta / 60))分钟前" }
    let cal = Calendar.current
    if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
      return sameYearFormatter.string(from: date)
    }
    return fullFormatter.string(from: date)
  }
}
