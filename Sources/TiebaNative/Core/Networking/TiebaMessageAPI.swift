// 消息中心数据访问（原 src/services/api/endpoints/messages.ts + notificationStore）：
// /c/s/msg 计数 + replyme / atme / agreeme 三类列表（signed 通道，pn 从 0 起）。
// 行字典 = TiebaSimpleRows 的 message 变体（键名与旧 MessageRow 同源）。
import Foundation
import UIKit
import UserNotifications
import os

private let messageLog = Logger(subsystem: "com.tiebalite.app", category: "message")

struct TiebaNotificationCounts: Equatable, Sendable {
  var reply = 0
  var at = 0
  var agree = 0
  var total: Int { reply + at + agree }

  static let zero = TiebaNotificationCounts()

  func count(for tab: TiebaMessageTab) -> Int {
    switch tab {
    case .reply: return reply
    case .at: return at
    case .agree: return agree
    }
  }

  mutating func setCount(_ value: Int, for tab: TiebaMessageTab) {
    let clamped = max(value, 0)
    switch tab {
    case .reply: reply = clamped
    case .at: at = clamped
    case .agree: agree = clamped
    }
  }
}

/// 消息列表本地已读记录（按 uid 隔离持久化）：
/// 避免点开消息或「双击底栏消息一键已读」后，刷新列表时旧红点重新冒出来。
enum TiebaMessageReadState {
  private static let lock = NSLock()
  private static let maxStoredIds = 200

  private static func watermarkKey(_ uid: String) -> String { "tiebalite_msg_read_all_ms_\(uid)" }
  private static func itemIdsKey(_ uid: String) -> String { "tiebalite_msg_read_ids_\(uid)" }

  static func markAllReadNow(uid: String) {
    guard !uid.isEmpty else { return }
    let nowMs = Date().timeIntervalSince1970 * 1000
    lock.withLock {
      UserDefaults.standard.set(nowMs, forKey: watermarkKey(uid))
    }
  }

  static func markItemRead(uid: String, itemId: String) {
    guard !uid.isEmpty, !itemId.isEmpty else { return }
    lock.withLock {
      var list = UserDefaults.standard.stringArray(forKey: itemIdsKey(uid)) ?? []
      if let existing = list.firstIndex(of: itemId) {
        list.remove(at: existing)
      }
      list.append(itemId)
      if list.count > maxStoredIds {
        list.removeFirst(list.count - maxStoredIds)
      }
      UserDefaults.standard.set(list, forKey: itemIdsKey(uid))
    }
  }

  static func isLocallyRead(uid: String, itemId: String, createTimeMs: Double) -> Bool {
    guard !uid.isEmpty else { return false }
    return lock.withLock {
      let watermark = UserDefaults.standard.double(forKey: watermarkKey(uid))
      if watermark > 0, createTimeMs > 0, createTimeMs <= watermark {
        return true
      }
      if !itemId.isEmpty {
        let list = UserDefaults.standard.stringArray(forKey: itemIdsKey(uid)) ?? []
        if list.contains(itemId) { return true }
      }
      return false
    }
  }
}

enum TiebaMessageTab: String, CaseIterable {
  case reply
  case at
  case agree

  var title: String {
    switch self {
    case .reply: return "回复我的"
    case .at: return "提到我的"
    case .agree: return "赞我的"
    }
  }

  var path: String {
    switch self {
    case .reply: return "/c/u/feed/replyme"
    case .at: return "/c/u/feed/atme"
    case .agree: return "/c/u/feed/agreeme"
    }
  }

  var emptyTitle: String {
    switch self {
    case .reply: return "暂无回复"
    case .at: return "暂无@提到我"
    case .agree: return "暂无收到的赞"
    }
  }

  var emptyDescription: String {
    switch self {
    case .reply: return "还没有人回复你的贴子"
    case .at: return "暂时没有 @你 的内容"
    case .agree: return "你收到的赞会显示在这里"
    }
  }
}

struct TiebaMessageItem {
  var id = ""
  var tab: TiebaMessageTab = .reply
  var fromUserId = ""
  var fromUserName = ""
  var fromUserPortrait = ""
  var threadId = ""
  var threadTitle = ""
  var postId = ""
  /// 是否为楼中楼回复（replyme / atme 的 `is_floor == 1`，或 agreeme 的 `type == 2`）。
  var isFloor = false
  /// 楼中楼回复所属的父楼层 pid（`quote_pid`）。
  var quotePid = ""
  var forumName = ""
  var content = ""
  /// 毫秒（服务端秒级 ×1000，已是毫秒原样）。
  var createTime: Double = 0
  var isRead = false
}

enum TiebaMessageAPI {
  /// 前台/后台轮询刷新消息计数后广播，消息页据此实时更新顶部各分段小红点。
  static let countsDidUpdateNotification = Notification.Name("TiebaMessageCountsDidUpdate")

  /// 读取本地缓存的最近一次未读分类计数（用于消息页首帧立即点亮各分段小红点）。
  static func cachedCounts() -> TiebaNotificationCounts {
    let uid = TiebaBackgroundSnapshot.shared.uid
    guard !uid.isEmpty, let raw = TiebaBackgroundSync.shared.getNotificationCounts(uid: uid) else {
      return .zero
    }
    var counts = TiebaNotificationCounts()
    counts.reply = max(TiebaJSON.intValue(raw["reply"]) ?? 0, 0)
    counts.at = max(TiebaJSON.intValue(raw["at"]) ?? 0, 0)
    counts.agree = max(TiebaJSON.intValue(raw["agree"]) ?? 0, 0)
    return counts
  }

  /// 未读计数：POST /c/s/msg（bookmark=1）。计数在顶层 message 对象
  /// （replyme/atme/agreeme），兼容 data 包装与平铺三种形状。
  static func counts() async throws -> TiebaNotificationCounts {
    let response = try await TiebaNativeClient.shared.postForm(
      urlString: "https://c.tieba.baidu.com/c/s/msg",
      fields: ["bookmark": "1"],
      includeCommon: true,
      includeSign: true,
      requestId: "native-msg-\(UUID().uuidString)",
      timeout: 15
    )
    let raw = (response["message"] as? [String: Any])
      ?? (response["data"] as? [String: Any])
      ?? response
    func count(_ key: String, _ alt: String) -> Int {
      max(TiebaJSON.intValue(raw[key] ?? raw[alt]) ?? 0, 0)
    }
    var counts = TiebaNotificationCounts()
    counts.reply = count("replyme", "reply")
    counts.at = count("atme", "at")
    counts.agree = count("agreeme", "agree")
    return counts
  }

  /// 分类列表：reply/at 用 pn（从 0 起）；agree 用 id 游标（首页 "0"）+ rn=20。
  static func list(
    tab: TiebaMessageTab,
    pn: Int,
    lastId: String = ""
  ) async throws -> (items: [TiebaMessageItem], hasMore: Bool) {
    let fields: [String: String]
    if tab == .agree {
      fields = [
        "id": lastId.isEmpty ? "0" : lastId,
        "rn": "20",
      ]
    } else {
      fields = ["pn": String(max(pn, 0))]
    }
    let response = try await TiebaNativeClient.shared.postForm(
      urlString: "https://c.tieba.baidu.com\(tab.path)",
      fields: fields,
      includeCommon: true,
      includeSign: true,
      requestId: "native-msg-\(tab.rawValue)-\(UUID().uuidString)",
      timeout: 15
    )
    let data = (response["data"] as? [String: Any]) ?? response
    let key = tab == .reply ? "reply_list" : (tab == .at ? "at_list" : "agree_list")
    let list = (data[key] as? [[String: Any]]) ?? (response[key] as? [[String: Any]]) ?? []
    return (list.map { mapItem($0, tab: tab) }, hasMore(response))
  }

  /// 页面出现时把当前计数写成通知基线（原 resetNotificationBaseline：避免
  /// 已读过的增量再次提醒）+ 同步应用角标。
  static func markSeen(counts: TiebaNotificationCounts) {
    let uid = TiebaBackgroundSnapshot.shared.uid
    guard !uid.isEmpty else { return }
    let payload: [String: Any] = [
      "reply": counts.reply,
      "at": counts.at,
      "agree": counts.agree,
      "total": counts.total,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload),
      let text = String(data: data, encoding: .utf8)
    {
      // 写事务挪后台（与 feed 快照同口径）：调用线程是主线程，这里只有 KV 写。
      let key = "tiebalite_last_notif_counts_\(uid)"
      Task.detached(priority: .utility) {
        do {
          try TiebaKvStore.shared.set(key: key, value: text)
        } catch {
          messageLog.error("notification baseline write failed: \(error.localizedDescription, privacy: .public)")
        }
      }
    }
    // 原生后台轮询的基线也要同写（JS 侧同款：setNotificationCounts），否则后台
    // 任务会用旧基线把刚看过的增量再提醒一次。
    TiebaBackgroundSync.shared.setNotificationCounts(
      uid: uid,
      reply: counts.reply,
      at: counts.at,
      agree: counts.agree,
      total: counts.total
    )
    let combinedTotal = counts.total + TiebaIMStore.shared.totalUnreadCount(ownerUid: uid)
    TiebaAppHooks.setTabBadge(
      index: TiebaTabIndex.notifications,
      text: combinedTotal > 99 ? "99+" : (combinedTotal > 0 ? String(combinedTotal) : "")
    )
    Task { await UNUserNotificationCenter.current().tiebaSetBadgeCount(combinedTotal) }
  }

  /// 通知贴吧服务端清零回复/提到/赞三类未读计数（拉取各分类首页即会触发服务端已读）。
  static func clearServerUnread() async {
    guard !TiebaBackgroundSnapshot.shared.bduss.isEmpty else { return }
    await withTaskGroup(of: Void.self) { group in
      for tab in TiebaMessageTab.allCases {
        group.addTask {
          _ = try? await list(tab: tab, pn: 0, lastId: "")
        }
      }
    }
  }

  /// 消息根屏尚未挂载时（例如从其他 tab 快速双击底栏「消息」）的兜底一键已读。
  @MainActor
  static func markAllReadInBackground() {
    guard TiebaUserAPI.isLoggedIn else { return }
    let uid = TiebaBackgroundSnapshot.shared.uid
    if !uid.isEmpty {
      TiebaMessageReadState.markAllReadNow(uid: uid)
    }
    markSeen(counts: .zero)
    TiebaIMClient.shared.markAllConversationsRead()
    TiebaSceneHaptics.fire("action-success")
    Task { await clearServerUnread() }
  }

  /// 行字典（TiebaSimpleRows 的 message 变体；字号/色板键与旧 MessageRow 一致）。
  static func row(for item: TiebaMessageItem, palette: TiebaSimpleRowPalette) -> [String: Any] {
    let icon = typeIcon(item.tab, palette: palette)
    let displayName = item.fromUserName.isEmpty ? "贴吧用户" : item.fromUserName
    return [
      "variant": "message",
      "a11y": "\(displayName) \(item.content)",
      "avatar": TiebaSimpleRowParser.avatarURL(item.fromUserPortrait)?.absoluteString ?? "",
      "avatarInitial": String(displayName.prefix(1)),
      "unread": !item.isRead,
      "name": displayName,
      "nameSize": 15,
      "nameWeight": 600,
      "nameLineHeight": 20,
      "icon": icon.name,
      "iconSize": 13,
      "content": item.content.isEmpty ? "..." : item.content,
      "contentSize": 15,
      "contentWeight": 400,
      "contentLineHeight": 20,
      "contentLines": 2,
      "threadTitle": item.threadTitle.isEmpty ? "" : "原贴: \(item.threadTitle)",
      "threadSize": 12,
      "threadWeight": 400,
      "threadLineHeight": 16,
      "time": TiebaTimeText.label(ms: item.createTime),
      "timeSize": 11,
      "timeWeight": 400,
      "timeLineHeight": 13,
      "colors": [
        "bg": hex(palette.base.card),
        "unreadDotColor": hex(.systemRed),
        "iconColor": hex(icon.color),
      ],
    ]
  }

  private static func typeIcon(_ tab: TiebaMessageTab, palette: TiebaSimpleRowPalette) -> (name: String, color: UIColor) {
    switch tab {
    case .reply: return ("arrowshape.turn.up.left.fill", palette.base.primary)
    case .at: return ("at", palette.base.warning)
    case .agree: return ("hand.thumbsup.fill", palette.success)
    }
  }

  /// mapMessageItem：
  /// - replyme / atme：用户信息在 `replyer` / `replyer_info`，标题与正文为顶层平铺字段；
  /// - agreeme：点赞人在 `agreeer`，主题信息在 `thread_info`，被赞回复在 `post_info`（`content` 为富文本段数组），
  ///   `type` 区分 1=回复 / 2=楼中楼 / 3=主题帖。
  private static func mapItem(_ raw: [String: Any], tab: TiebaMessageTab) -> TiebaMessageItem {
    var item = TiebaMessageItem()
    item.tab = tab
    let actor = (raw["agreeer"] as? [String: Any])
      ?? (raw["replyer"] as? [String: Any])
      ?? (raw["replyer_info"] as? [String: Any])
      ?? (raw["user_info"] as? [String: Any])
      ?? (raw["user"] as? [String: Any])
      ?? [:]
    let threadInfo = (raw["thread_info"] as? [String: Any]) ?? [:]
    let postInfo = (raw["post_info"] as? [String: Any]) ?? [:]

    let threadId = firstNonEmpty(
      text(threadInfo["id"] ?? threadInfo["tid"] ?? threadInfo["thread_id"]),
      text(raw["thread_id"] ?? raw["threadId"] ?? raw["tid"])
    )
    let postId = firstNonEmpty(
      text(postInfo["id"] ?? postInfo["pid"] ?? postInfo["post_id"]),
      text(raw["post_id"] ?? raw["postId"] ?? raw["pid"])
    )
    item.threadId = threadId
    item.postId = postId
    item.quotePid = firstNonEmpty(
      text(raw["quote_pid"] ?? raw["quotePid"]),
      text(postInfo["quote_pid"] ?? postInfo["quotePid"])
    )
    item.forumName = firstNonEmpty(
      text(raw["fname"] ?? raw["forum_name"]),
      text((raw["forum_info"] as? [String: Any])?["name"]),
      text(threadInfo["fname"])
    )
    if tab == .agree {
      item.isFloor = (TiebaJSON.int(raw, "type") ?? 0) == 2
    } else if let floorFlag = TiebaJSON.boolValue(raw["is_floor"] ?? raw["isFloor"]) {
      item.isFloor = floorFlag
    } else {
      item.isFloor = text(raw["is_floor"] ?? raw["isFloor"]) == "1"
    }
    item.id = text(raw["id"] ?? raw["agree_id"] ?? raw["reply_id"] ?? raw["msg_id"])
    if item.id.isEmpty {
      item.id = postId.isEmpty ? threadId : "\(threadId)_\(postId)"
    }
    item.fromUserId = firstNonEmpty(
      text(actor["id"] ?? actor["uid"] ?? actor["user_id"]),
      text(raw["user_id"] ?? raw["userId"] ?? raw["from_user_id"] ?? raw["fromUserId"] ?? raw["uid"])
    )
    item.fromUserName = firstNonEmpty(
      text(actor["name_show"] ?? actor["nick_name_new"] ?? actor["nick_name"] ?? actor["name"]),
      text(raw["name_show"] ?? raw["user_name"] ?? raw["userName"] ?? raw["name"])
    )
    item.fromUserPortrait = TiebaSimpleRowParser.cleanPortrait(
      firstNonEmpty(
        text(actor["portrait"]),
        text(raw["user_portrait"] ?? raw["userPortrait"] ?? raw["portrait"])
      )
    )
    item.threadTitle = firstNonEmpty(
      text(threadInfo["title"]),
      text(raw["thread_title"] ?? raw["threadTitle"] ?? raw["title"])
    )

    let rawPostText = firstNonEmpty(
      extractRichText(postInfo["content"]),
      extractRichText(raw["content"]),
      text(raw["reply_content"] ?? raw["replyContent"] ?? raw["summary"])
    )

    if tab == .agree {
      let agreeType = TiebaJSON.int(raw, "type") ?? 0
      let actionLabel: String
      switch agreeType {
      case 1: actionLabel = "赞了你的回复"
      case 2: actionLabel = "赞了你的评论"
      case 3: actionLabel = "赞了你的帖子"
      default: actionLabel = postId.isEmpty ? "赞了你的帖子" : "赞了你的回复"
      }
      if !rawPostText.isEmpty {
        item.content = "\(actionLabel)：\(rawPostText)"
      } else {
        let threadSnippet = extractRichText(threadInfo["content"])
        item.content = threadSnippet.isEmpty ? actionLabel : "\(actionLabel)：\(threadSnippet)"
      }
    } else {
      item.content = rawPostText
    }

    let time = TiebaJSON.doubleValue(
      raw["time"] ?? raw["create_time"] ?? raw["createTime"] ?? raw["reply_time"] ?? raw["agree_time"]
    ) ?? 0
    item.createTime = time >= 100_000_000_000 ? time : time * 1000
    // agreeme 无 unread 字段，默认已读；replyme / atme 的 unread=1 表示未读。
    if let unread = TiebaJSON.boolValue(raw["unread"]) {
      item.isRead = !unread
    } else if let isRead = TiebaJSON.boolValue(raw["is_read"] ?? raw["isRead"]) {
      item.isRead = isRead
    } else {
      item.isRead = true
    }
    return item
  }

  /// 解析字符串或贴吧 PbContent 富文本段数组（`post_info.content` / `thread_info.content`）。
  private static func extractRichText(_ value: Any?) -> String {
    if let s = value as? String {
      return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let array = value as? [[String: Any]] else { return "" }
    var parts: [String] = []
    for seg in array {
      let segType = TiebaJSON.int(seg, "type") ?? 0
      switch segType {
      case 2:
        let emo = firstNonEmpty(text(seg["c"]), text(seg["text"]))
        if !emo.isEmpty {
          parts.append(emo.hasPrefix("#(") ? emo : "#(\(emo))")
        }
      case 3, 20:
        parts.append("[图片]")
      case 5:
        parts.append("[视频]")
      case 9:
        parts.append("[语音]")
      case 1:
        let linkText = firstNonEmpty(text(seg["text"]), text(seg["link"]))
        if !linkText.isEmpty { parts.append(linkText) }
      default:
        let fragment = firstNonEmpty(text(seg["text"]), text(seg["c"]))
        if !fragment.isEmpty { parts.append(fragment) }
      }
    }
    return parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func firstNonEmpty(_ values: String...) -> String {
    for value in values {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { return trimmed }
    }
    return ""
  }

  private static func hasMore(_ raw: [String: Any]) -> Bool {
    let data = raw["data"] as? [String: Any]
    let value = (data?["page"] as? [String: Any])?["has_more"]
      ?? (raw["page"] as? [String: Any])?["has_more"]
      ?? data?["has_more"]
      ?? raw["has_more"]
    return TiebaJSON.boolValue(value) ?? false
  }

  /// 单值 → 非空串（列/字段可能是 text 或 number，统一走 TiebaJSON）。
  private static func text(_ value: Any?) -> String {
    TiebaJSON.stringValue(value) ?? ""
  }

  static func hex(_ color: UIColor) -> String {
    let traits = UITraitCollection(userInterfaceStyle: TiebaChromeTheme.current.dark ? .dark : .light)
    let resolved = color.resolvedColor(with: traits)
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
    if a >= 0.999 {
      return String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }
    return String(format: "rgba(%d,%d,%d,%.2f)", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()), a)
  }
}
