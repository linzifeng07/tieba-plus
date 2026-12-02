// 贴子离线存档详情页：
// 复用 TiebaPostListPageController + TiebaPostRowView，完整展示已存档主贴、全部楼层（含红标「已删除」
// 的保留楼层）与楼中楼预览（含 [已删除] 标），支持「全部 / 仅看已删 / 只看楼主」筛选、正序/倒序切换、
// 一键增量更新存档及跳转原帖。
import UIKit

final class TiebaArchivedThreadViewController: TiebaPostListPageController, TiebaNativeScreen {
  enum FilterMode: Int {
    case all = 0
    case deletedOnly = 1
    case lzOnly = 2
  }

  var screenTitle: String? {
    if snapshot?.summary.isThreadDeleted == true { return "已删存档" }
    return "离线存档"
  }

  var screenRightBarItems: [UIBarButtonItem]? {
    let openItem = UIBarButtonItem(
      image: UIImage(systemName: "arrow.up.forward.app"),
      primaryAction: UIAction { [weak self] _ in
        guard let self else { return }
        TiebaSceneHaptics.fire("press")
        TiebaNavigator.shared.navigate(.thread(id: self.threadId))
      }
    )
    openItem.tintColor = TiebaChromeTheme.current.navTint
    openItem.accessibilityLabel = "打开原帖"

    let updateItem: UIBarButtonItem
    if isSyncing {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.color = TiebaChromeTheme.current.tint
      spinner.startAnimating()
      updateItem = UIBarButtonItem(customView: spinner)
      updateItem.accessibilityLabel = "正在更新存档"
    } else {
      updateItem = UIBarButtonItem(
        image: UIImage(systemName: "arrow.triangle.2.circlepath"),
        primaryAction: UIAction { [weak self] _ in
          self?.syncArchive()
        }
      )
      updateItem.tintColor = TiebaChromeTheme.current.tint
      updateItem.accessibilityLabel = "更新存档"
    }
    return [openItem, updateItem]
  }

  private let threadId: String
  private var snapshot: TiebaArchivedThreadSnapshot?
  private var filterMode: FilterMode = .all
  private var descending = false
  private var isSyncing = false

  private let topBackdrop = UIView()
  private let headerBar = UIView()
  private let statusLabel = UILabel()
  private let filterControl = UISegmentedControl(items: ["全部", "仅看已删", "只看楼主"])
  private let sortButton = UIButton(type: .system)
  private let headerHairline = UIView()
  private static let headerBarHeight: CGFloat = 74

  private nonisolated(unsafe) var storeToken: NSObjectProtocol?

  override var driverKeyPrefix: String { "archive-thread-\(threadId)" }
  override var skeletonVariant: TiebaSkeletonVariant { .post }
  override var skeletonCount: Int { 4 }
  override var pillBottomInset: CGFloat { 28 }
  override var emptySecondaryText: String { "当前筛选条件下没有楼层" }

  init(threadId: String) {
    self.threadId = threadId
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    if let storeToken { NotificationCenter.default.removeObserver(storeToken) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    applyPalette()
    installSharedSubviews()
    configureSharedList()
    list.separatorHeight = 0
    installHeaderBar()
    view.bringSubviewToFront(pill)

    storeToken = NotificationCenter.default.addObserver(
      forName: TiebaThreadArchiveStore.didChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      let changedId = note.userInfo?["threadId"] as? String
      Task { @MainActor [weak self] in
        guard let self else { return }
        if changedId == nil || changedId == self.threadId {
          self.loadLocalSnapshot()
        }
      }
    }

    loadLocalSnapshot()
  }

  private func installHeaderBar() {
    topBackdrop.translatesAutoresizingMaskIntoConstraints = false
    topBackdrop.backgroundColor = .systemBackground
    topBackdrop.isUserInteractionEnabled = false
    view.addSubview(topBackdrop)

    headerBar.translatesAutoresizingMaskIntoConstraints = false
    headerBar.backgroundColor = .systemBackground
    view.addSubview(headerBar)

    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
    statusLabel.textColor = .secondaryLabel
    statusLabel.lineBreakMode = .byTruncatingTail
    headerBar.addSubview(statusLabel)

    filterControl.translatesAutoresizingMaskIntoConstraints = false
    filterControl.selectedSegmentIndex = 0
    filterControl.addTarget(self, action: #selector(handleFilterChanged), for: .valueChanged)
    headerBar.addSubview(filterControl)

    sortButton.translatesAutoresizingMaskIntoConstraints = false
    sortButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
    sortButton.semanticContentAttribute = .forceRightToLeft
    sortButton.setImage(
      UIImage(
        systemName: "arrow.up.arrow.down",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
      ),
      for: .normal
    )
    sortButton.addTarget(self, action: #selector(handleToggleSort), for: .touchUpInside)
    updateSortButtonTitle()
    headerBar.addSubview(sortButton)

    headerHairline.translatesAutoresizingMaskIntoConstraints = false
    headerHairline.backgroundColor = .separator
    headerBar.addSubview(headerHairline)

    NSLayoutConstraint.activate([
      topBackdrop.topAnchor.constraint(equalTo: view.topAnchor),
      topBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      topBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      topBackdrop.bottomAnchor.constraint(equalTo: headerBar.topAnchor),

      headerBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      headerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      headerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      headerBar.heightAnchor.constraint(equalToConstant: Self.headerBarHeight),

      statusLabel.topAnchor.constraint(equalTo: headerBar.topAnchor, constant: 6),
      statusLabel.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 16),
      statusLabel.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -16),

      filterControl.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
      filterControl.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 16),
      filterControl.trailingAnchor.constraint(equalTo: sortButton.leadingAnchor, constant: -10),
      filterControl.heightAnchor.constraint(equalToConstant: 30),

      sortButton.centerYAnchor.constraint(equalTo: filterControl.centerYAnchor),
      sortButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -14),
      sortButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),

      headerHairline.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
      headerHairline.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
      headerHairline.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
      headerHairline.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)),
    ])
  }

  func screenThemeDidChange() {
    applyPalette()
    if snapshot != nil { publish(fresh: true) }
    tiebaRouteHost?.syncNativeScreenChrome()
  }

  override func applyPalette() {
    super.applyPalette()
    view.backgroundColor = .systemBackground
    list.backgroundColor = .clear
    topBackdrop.backgroundColor = .systemBackground
    headerBar.backgroundColor = .systemBackground
    sortButton.tintColor = TiebaChromeTheme.current.tint
  }

  override func applyInsets() {
    applyBaseInsets()
    list.contentInsetTop = view.safeAreaInsets.top + Self.headerBarHeight
    list.contentInsetBottom = view.safeAreaInsets.bottom + 24
  }

  // MARK: - 数据与同步

  /// 下拉刷新直接触发增量更新存档，让操作直觉统一。
  override func reload() {
    if isUserRefresh {
      isUserRefresh = false
      syncArchive()
    } else {
      loadLocalSnapshot()
    }
  }

  private func loadLocalSnapshot() {
    let tid = threadId
    Task { @MainActor [weak self] in
      let loaded = await Task.detached(priority: .userInitiated) {
        TiebaThreadArchiveStore.shared.loadThread(threadId: tid)
      }.value
      guard let self else { return }
      self.list.endRefreshing()
      guard let loaded else {
        self.snapshot = nil
        self.showState(.error("未找到该帖的本地存档"))
        return
      }
      self.snapshot = loaded
      self.updateHeaderStatus()
      self.tiebaRouteHost?.syncNativeScreenChrome()
      self.publish(fresh: true)
    }
  }

  private func syncArchive() {
    guard !isSyncing else {
      list.endRefreshing()
      return
    }
    TiebaSceneHaptics.fire("press")
    isSyncing = true
    tiebaRouteHost?.syncNativeScreenChrome()
    pill.show(text: "正在更新存档…", progress: nil)

    let fallback = snapshot?.summary.asThreadInfo
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.isSyncing = false
        self.list.endRefreshing()
        self.tiebaRouteHost?.syncNativeScreenChrome()
      }
      do {
        let report = try await TiebaThreadArchiveSyncService.shared.syncThread(
          threadId: self.threadId,
          fallbackInfo: fallback,
          onProgress: { [weak self] progress in
            self?.pill.show(text: progress.text, progress: progress.fraction)
          }
        )
        TiebaSceneHaptics.fire("action-success")
        self.pill.showResult(success: true, text: report.summaryText)
        self.loadLocalSnapshot()
      } catch is CancellationError {
        self.pill.hide()
      } catch {
        TiebaSceneHaptics.fire("action-fail")
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        self.pill.showResult(success: false, text: detail.isEmpty ? "更新失败" : "更新失败：\(detail)")
      }
    }
  }

  private func updateHeaderStatus() {
    guard let summary = snapshot?.summary else { return }
    let deletedCount = summary.deletedFloorCount
    let deletedSegmentTitle = deletedCount > 0 ? "仅看已删(\(deletedCount))" : "仅看已删"
    filterControl.setTitle(deletedSegmentTitle, forSegmentAt: 1)

    let timeText = TiebaArchiveFormat.shortTime(ms: summary.updatedAtMs)
    if summary.isThreadDeleted {
      statusLabel.textColor = .systemRed
      statusLabel.text = "原帖已删 · 本地保留 \(summary.floorCount) 楼 · \(summary.subpostCount) 条楼中楼"
    } else {
      statusLabel.textColor = summary.totalDeletedCount > 0 ? .label : .secondaryLabel
      var parts = ["更新于 \(timeText)", "\(summary.floorCount) 楼"]
      if summary.subpostCount > 0 { parts.append("\(summary.subpostCount) 楼中楼") }
      if summary.totalDeletedCount > 0 { parts.append("保留 \(summary.totalDeletedCount) 已删") }
      statusLabel.text = parts.joined(separator: " · ")
    }
  }

  private func updateSortButtonTitle() {
    sortButton.setTitle(descending ? "倒序 " : "正序 ", for: .normal)
  }

  @objc private func handleFilterChanged() {
    TiebaSceneHaptics.fire("toggle")
    filterMode = FilterMode(rawValue: filterControl.selectedSegmentIndex) ?? .all
    publish(fresh: true)
  }

  @objc private func handleToggleSort() {
    TiebaSceneHaptics.fire("toggle")
    descending.toggle()
    updateSortButtonTitle()
    publish(fresh: true)
  }

  // MARK: - 渲染

  private struct PreparedArchiveSnapshot: @unchecked Sendable {
    let models: [TiebaPostRowModel]
    let posts: [TiebaThreadPost]
    let identities: [TiebaRowDiff.Entry.Identity]
  }

  override func publish(fresh: Bool) {
    guard let snapshot else { return }
    let summary = snapshot.summary
    let mainPost = snapshot.mainPost

    var replies = snapshot.posts
    switch filterMode {
    case .all:
      break
    case .deletedOnly:
      replies = replies.filter { $0.isArchivedDeleted }
    case .lzOnly:
      let lzId = summary.authorId
      if !lzId.isEmpty {
        replies = replies.filter { $0.authorId == lzId }
      }
    }
    if descending {
      replies.reverse()
    }

    var source: [TiebaThreadPost] = []
    if filterMode == .deletedOnly {
      if let mainPost, mainPost.isArchivedDeleted {
        source.append(mainPost)
      }
      source.append(contentsOf: replies)
    } else {
      if let mainPost { source.append(mainPost) }
      source.append(contentsOf: replies)
    }

    if source.isEmpty {
      rowPosts = []
      showState(.empty)
      return
    }

    let finalSource = source
    let mainId = (filterMode == .deletedOnly) ? nil : mainPost?.id
    let threadAuthorId = summary.authorId
    let forumName = summary.forumName
    let threadTitle = summary.title
    let threadPoll = summary.poll
    let preferences = TiebaPostPreferences.load()
    let blockFilter = TiebaPostBlockFilter.load()
    let palette = list.palette.base
    let box = TiebaMutex<PreparedArchiveSnapshot?>(nil)

    driver.publishPrepared(fresh: fresh, appendOnly: false) { key, width in
      var models: [TiebaPostRowModel] = []
      var kept: [TiebaThreadPost] = []
      var identities: [TiebaRowDiff.Entry.Identity] = []

      for post in finalSource {
        let isMain = mainId.map { $0 == post.id } ?? false
        models.append(TiebaPostRowModel(
          pageKey: key,
          index: models.count,
          post: post,
          isMain: isMain,
          canDelete: false,
          threadAuthorId: threadAuthorId,
          toolbar: nil,
          preferences: preferences,
          blockFilter: blockFilter,
          palette: palette,
          forumName: forumName,
          containerWidth: width,
          title: isMain ? threadTitle : "",
          heroThreadId: nil,
          poll: isMain ? threadPoll : nil,
          allowsTapToReply: false
        ))
        kept.append(post)
        identities.append(TiebaPostRowIdentity.make(post))
      }

      let prepared = PreparedArchiveSnapshot(models: models, posts: kept, identities: identities)
      box.withLock { $0 = prepared }
    } land: { [weak self] key in
      guard let self, let prepared = box.withLock({ $0 }) else { return }
      self.rowPosts = prepared.posts
      TiebaPostRowMetrics.shared.prepare(pageKey: key, models: prepared.models)
      TiebaKindRowPages.shared.publish(
        pageKey: key,
        kinds: Array(repeating: .post, count: prepared.models.count)
      )
      self.list.setPage(pageKey: key, identities: prepared.identities)
      self.list.footerState = .none
      self.showList()
      self.refreshMediaVisibility()
    }
  }

  // MARK: - 交互事件（只读离线浏览）

  override func handlePostEvent(_ index: Int, _ event: TiebaPostRowEvent) {
    guard rowPosts.indices.contains(index) else { return }
    let post = rowPosts[index]
    switch event {
    case .avatar:
      guard !post.authorId.isEmpty else { return }
      TiebaNavigator.shared.navigate(.user(uid: post.authorId))
    case .copyContent:
      TiebaSceneHaptics.fire("press")
      TiebaClipboard.setString(post.plainText.isEmpty ? "[图片/视频/音频]" : post.plainText)
      TiebaSceneHaptics.fire("action-success")
      pill.showResult(success: true, text: "已复制")
    case .copyTitle:
      let title = (snapshot?.summary.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty else { return }
      TiebaClipboard.setString(title)
      TiebaSceneHaptics.fire("action-success")
      pill.showResult(success: true, text: "已复制标题")
    case .share:
      let text = post.plainText.isEmpty ? (snapshot?.summary.title ?? "") : post.plainText
      let url = "https://tieba.baidu.com/p/\(threadId)?pid=\(post.id)#\(post.id)"
      TiebaShareSheet.present(text: text.isEmpty ? url : "\(text)\n\(url)", from: presenterViewController)
    case .copyLink:
      TiebaClipboard.setString("https://tieba.baidu.com/p/\(threadId)?pid=\(post.id)#\(post.id)")
      TiebaSceneHaptics.fire("action-success")
      pill.showResult(success: true, text: "已复制链接")
    case .subPosts:
      TiebaNavigator.shared.navigate(.archivedSubposts(threadId: threadId, postId: post.id))
    case .image(let mediaIndex, let rect):
      presentImageBrowser(
        post: post,
        index: mediaIndex,
        rect: rect,
        contextTitle: Self.floorSummary(post)
      )
    case .link(let url):
      TiebaLinkOpener.open(url)
    case .user(let uid):
      guard !uid.isEmpty else { return }
      TiebaNavigator.shared.navigate(.user(uid: uid))
    case .agree, .reply, .delete, .votePoll, .toggleSeeLz, .selectSort:
      break
    }
  }
}
