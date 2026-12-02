import UIKit

/// 帖子「更多」sheet（原 src/app/thread/[id]/more.tsx）：只读客户端只保留
/// 浏览、排序、跳页、分享；canDelete 仍随路由兼容传入，但不再生成删除入口。
///
/// 点行先收起 sheet；本页 viewDidDisappear（收起转场结束）时经 TiebaThreadMoreSignal
/// 把动作交给帖子页（原 DeviceEventEmitter 通道的原生替身）。
final class TiebaThreadMoreViewController: UIViewController {
  private let threadId: String
  private let canDelete: Bool
  private let seeLz: Bool
  private let sort: TiebaThreadSort
  private let form = TiebaFormListView(frame: .zero)
  /// 选中动作暂存：等本页 viewDidDisappear（收起转场结束）再经 signal 发出。
  private var pendingAction: TiebaThreadMoreSignal.Action?

  init(threadId: String, canDelete: Bool, seeLz: Bool, sort: TiebaThreadSort) {
    self.threadId = threadId
    self.canDelete = canDelete
    self.seeLz = seeLz
    self.sort = sort
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    form.translatesAutoresizingMaskIntoConstraints = false
    form.isDark = TiebaChromeTheme.current.dark
    form.onRowPress = { [weak self] id in self?.handleRowPress(id) }
    form.onPick = { [weak self] group, value in
      guard group == "sort" else { return }
      self?.handleSortPick(value)
    }
    view.addSubview(form)
    NSLayoutConstraint.activate([
      form.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      form.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      form.topAnchor.constraint(equalTo: view.topAnchor),
      form.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    form.sections = sections()
  }

  private func sections() -> [TiebaFormSection] {
    let browsing = [
      TiebaFormRow(
        id: "seeLz",
        kind: .link,
        title: seeLz ? "只看楼主（开启）" : "只看楼主",
        icon: seeLz ? "person.fill" : "person",
        iconTint: TiebaFormColor.resolve("#5856D6")
      ),
      TiebaFormRow(
        id: "jump",
        kind: .link,
        title: "跳转页码",
        icon: "arrow.right.to.line",
        iconTint: TiebaFormColor.resolve("#5856D6")
      ),
    ]
    // 排序 = 三档直接选（与帖子页那颗药丸同一套语义），当前档打勾；不再是"点一次换一档"。
    let sortRows = TiebaThreadSort.allCases.map { option in
      TiebaFormRow(
        id: "sort",
        kind: .option,
        title: option.title,
        value: String(option.rawValue),
        selected: option == sort
      )
    }
    let actions = [
      TiebaFormRow(
        id: "share",
        kind: .link,
        title: "分享",
        icon: "square.and.arrow.up",
        iconTint: TiebaFormColor.resolve("#0A84FF")
      ),
      TiebaFormRow(
        id: "copyLink",
        kind: .link,
        title: "复制链接",
        icon: "link",
        iconTint: TiebaFormColor.resolve("#0A84FF")
      ),
    ]
    var result = [
      TiebaFormSection(title: "浏览", rows: browsing),
      TiebaFormSection(title: "排序", rows: sortRows),
      TiebaFormSection(title: "分享", rows: actions),
    ]
    if TiebaThreadArchivePreferences.isEnabled {
      let existingArchive = TiebaThreadArchiveStore.shared.summary(threadId: threadId)
      var archiveRows: [TiebaFormRow] = []
      if let summary = existingArchive {
        let countText = summary.subpostCount > 0
          ? "已存 \(summary.floorCount) 楼 · \(summary.subpostCount) 条楼中楼"
          : "已存 \(summary.floorCount) 楼"
        archiveRows.append(
          TiebaFormRow(
            id: "archiveOrUpdate",
            kind: .link,
            title: "更新贴子存档",
            subtitle: countText + "（同步楼中楼，保留被删楼）",
            icon: "arrow.triangle.2.circlepath",
            iconTint: TiebaFormColor.resolve("#007AFF")
          )
        )
        let deletedHint = summary.totalDeletedCount > 0
          ? "保留 \(summary.totalDeletedCount) 条已删记录"
          : "离线阅读已存档内容"
        archiveRows.append(
          TiebaFormRow(
            id: "openArchive",
            kind: .link,
            title: "查看离线存档",
            subtitle: deletedHint,
            icon: "archivebox.fill",
            iconTint: TiebaFormColor.resolve("#34C759")
          )
        )
      } else {
        archiveRows.append(
          TiebaFormRow(
            id: "archiveOrUpdate",
            kind: .link,
            title: "存档本帖",
            subtitle: "保存全帖与楼中楼，后续更新保留被删楼层",
            icon: "archivebox",
            iconTint: TiebaFormColor.resolve("#007AFF")
          )
        )
      }
      result.append(TiebaFormSection(title: "存档", rows: archiveRows))
    }
    if canDelete {
      result.append(
        TiebaFormSection(
          title: "管理",
          rows: [
            TiebaFormRow(
              id: "delete",
              kind: .link,
              title: "删除帖子",
              icon: "trash",
              iconTint: .systemRed,
              destructive: true
            )
          ]
        )
      )
    }
    return result
  }

  /// 收起转场已结束（viewDidDisappear 在 dismiss 动画完成后才到）才把动作交给
  /// 帖子页：接收侧收到即可直接 present（新窗口不会被收起中的转场静默拒绝）。
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    guard let action = pendingAction else { return }
    pendingAction = nil
    TiebaThreadMoreSignal.shared.post(threadId: threadId, action: action)
  }

  private func handleRowPress(_ id: String) {
    TiebaSceneHaptics.fire("press")
    switch id {
    case "seeLz": pendingAction = .seeLz
    case "jump": pendingAction = .jump
    case "share": pendingAction = .share
    case "copyLink": pendingAction = .copyLink
    case "archiveOrUpdate": pendingAction = .archiveOrUpdate
    case "openArchive": pendingAction = .openArchive
    case "delete": pendingAction = .delete
    default: break
    }
    TiebaNavigator.shared.dismissPresented(animated: true)
  }

  /// 排序档位（option 行的 value = TiebaThreadSort 的 rawValue）。选的就是当前档
  /// 也不必特判：收起后由帖子页按"同档不重载"处理。
  private func handleSortPick(_ value: String) {
    TiebaSceneHaptics.fire("press")
    pendingAction = .selectSort(TiebaThreadSort(rawValue: Int(value) ?? -1) ?? .hot)
    TiebaNavigator.shared.dismissPresented(animated: true)
  }
}
