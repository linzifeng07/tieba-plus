// 私信本地 SQLite 持久化与富文本/图片报文解析。
// 使用独立库文件 $(Documents)/SQLite/tiebalite_im.db（与 tiebalite.db 隔离，不碰主库迁移版本号），
// 所有表按 owner_uid 隔离，切换账号互不串号；全量访问由 TiebaMutex 串行保护，严格并发安全。
import Foundation
import SQLite3

// MARK: - 数据模型

enum TiebaDMSendState: Int, Sendable, Hashable {
  case sent = 0
  case sending = 1
  case failed = 2
}

struct TiebaDMConversation: Sendable, Hashable {
  var ownerUid: String
  var peerUid: Int64
  var peerName: String
  var peerPortrait: String
  var lastPreview: String
  var lastTime: Int64
  var lastMsgId: Int64
  var unreadCount: Int
  var lastReadMsgId: Int64
  var peerReadMsgId: Int64

  var displayName: String {
    let trimmed = peerName.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "用户 \(peerUid)" : trimmed
  }
}

struct TiebaDMMessage: Sendable, Hashable {
  var localId: String
  var ownerUid: String
  var peerUid: Int64
  var msgId: Int64
  var recordId: Int64
  var senderUid: Int64
  var isOutgoing: Bool
  var msgType: Int32
  var rawContent: String
  var displayText: String
  var imageURL: String
  var bigImageURL: String
  var imageWidth: Int
  var imageHeight: Int
  var localImageUri: String
  var createTime: Int64
  var sendState: TiebaDMSendState
  var errorMessage: String

  var isImage: Bool {
    msgType == 2 || !imageURL.isEmpty || !bigImageURL.isEmpty || !localImageUri.isEmpty
  }

  var previewSummary: String {
    if isImage { return "[图片]" }
    let trimmed = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    switch msgType {
    case 3: return "[语音]"
    default: return "[消息]"
    }
  }
}

struct TiebaIMAccountCursor: Sendable, Hashable {
  var privGid: Int64 = 0
  var lastPulledMsgId: Int64 = 0
}

// MARK: - 报文解析与构造（对齐 TBClient 22.15.1）

struct TiebaIMParsedContent: Sendable {
  var displayText: String = ""
  var imageURL: String = ""
  var bigImageURL: String = ""
  var imageWidth: Int = 0
  var imageHeight: Int = 0
  var isImage: Bool = false
  var previewSummary: String = ""
}

nonisolated enum TiebaIMContentParser {
  /// 构造官方私信图片报文 JSON（核对自 TBClient 22.15.1 `TBCGroupBubbleView.parserSendImage:withAry:item:`）。
  /// 固定格式：`[{"type":"3","src":"...","bsize":"W,H","big_src":"...","big_size":"W,H"}]`
  static func encodeImageContent(
    smallURL: String,
    bigURL: String,
    width: Int,
    height: Int
  ) -> String {
    let safeW = max(width, 1)
    let safeH = max(height, 1)
    let sizeString = "\(safeW),\(safeH)"
    let payload: [[String: String]] = [
      [
        "type": "3",
        "src": smallURL,
        "bsize": sizeString,
        "big_src": bigURL,
        "big_size": sizeString,
      ]
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]),
      let json = String(data: data, encoding: .utf8)
    {
      return json
    }
    return "[{\"type\":\"3\",\"src\":\"\(smallURL)\",\"bsize\":\"\(sizeString)\",\"big_src\":\"\(bigURL)\",\"big_size\":\"\(sizeString)\"}]"
  }

  /// 解析 `msgType == 22`（对方已读回执）：`{"eventId":22001,"eventParam":{"readMsgId":...}}`。
  static func parseReadReceipt(_ rawContent: String) -> Int64? {
    guard let data = rawContent.data(using: .utf8),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    let eventId = int64Value(dict["eventId"]) ?? 0
    guard eventId == 22001 else { return nil }
    if let param = dict["eventParam"] as? [String: Any],
      let readId = int64Value(param["readMsgId"]), readId > 0
    {
      return readId
    }
    return nil
  }

  /// 解析任意私信内容：兼容纯文本、贴吧表情 `#(...)`、官方 JSON 数组富文本/图片、JSON 对象、语音与分享卡片。
  static func parse(
    msgType: Int32,
    rawContent: String,
    duration: Int32 = 0,
    link: String = ""
  ) -> TiebaIMParsedContent {
    var result = TiebaIMParsedContent()
    let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)

    if msgType == 3 {
      let text = duration > 0 ? "[语音 \(duration)\"]" : "[语音]"
      result.displayText = text
      result.previewSummary = text
      return result
    }

    if trimmed.hasPrefix("["),
      let data = trimmed.data(using: .utf8),
      let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    {
      var textParts: [String] = []
      for item in items {
        let typeStr = stringValue(item["type"]) ?? ""
        switch typeStr {
        case "3":
          let src = firstNonEmpty(item, keys: ["src", "small_src", "pic_url", "big_src", "origin_src"])
          let big = firstNonEmpty(item, keys: ["big_src", "origin_src", "src", "pic_url"])
          if !src.isEmpty || !big.isEmpty {
            result.isImage = true
            result.imageURL = toHttps(src.isEmpty ? big : src)
            result.bigImageURL = toHttps(big.isEmpty ? src : big)
            let size = parseSizePair(firstNonEmpty(item, keys: ["big_size", "bsize"]))
            result.imageWidth = size.width
            result.imageHeight = size.height
          }
        case "2":
          let emo = firstNonEmpty(item, keys: ["c", "text"])
          if !emo.isEmpty {
            textParts.append(emo.hasPrefix("#(") ? emo : "#(\(emo))")
          }
        case "1":
          let t = firstNonEmpty(item, keys: ["text", "link"])
          if !t.isEmpty { textParts.append(t) }
        default:
          let t = firstNonEmpty(item, keys: ["text", "c", "title", "content"])
          if !t.isEmpty { textParts.append(t) }
        }
      }
      let joined = textParts.joined()
      result.displayText = joined
      if result.isImage {
        result.previewSummary = joined.isEmpty ? "[图片]" : "[图片] \(joined)"
      } else {
        result.previewSummary = joined.isEmpty ? "[消息]" : joined
      }
      return result
    }

    if trimmed.hasPrefix("{"),
      let data = trimmed.data(using: .utf8),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    {
      let src = firstNonEmpty(dict, keys: ["src", "small_src", "pic_url", "pic", "big_src", "origin_src"])
      let big = firstNonEmpty(dict, keys: ["big_src", "origin_src", "src", "pic_url", "pic"])
      if msgType == 2 || (!src.isEmpty && (src.hasPrefix("http://") || src.hasPrefix("https://"))) {
        result.isImage = true
        result.imageURL = toHttps(src.isEmpty ? big : src)
        result.bigImageURL = toHttps(big.isEmpty ? src : big)
        let size = parseSizePair(firstNonEmpty(dict, keys: ["big_size", "bsize"]))
        if size.width > 0 {
          result.imageWidth = size.width
          result.imageHeight = size.height
        } else {
          result.imageWidth = Int(int64Value(dict["width"]) ?? 0)
          result.imageHeight = Int(int64Value(dict["height"]) ?? 0)
        }
        result.previewSummary = "[图片]"
        return result
      }

      let title = firstNonEmpty(dict, keys: ["title", "text", "content", "msg", "desc"])
      if !title.isEmpty {
        result.displayText = title
        result.previewSummary = title
        return result
      }
      if !link.isEmpty {
        result.displayText = "[分享链接] \(link)"
        result.previewSummary = "[分享链接]"
        return result
      }
    }

    if msgType == 2, (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) {
      let url = toHttps(trimmed)
      result.isImage = true
      result.imageURL = url
      result.bigImageURL = url
      result.previewSummary = "[图片]"
      return result
    }

    if trimmed.isEmpty && !link.isEmpty {
      result.displayText = link
      result.previewSummary = "[分享链接]"
      return result
    }

    result.displayText = rawContent
    result.previewSummary = trimmed.isEmpty ? "[消息]" : trimmed
    return result
  }

  private static func parseSizePair(_ raw: String) -> (width: Int, height: Int) {
    guard !raw.isEmpty else { return (0, 0) }
    let parts = raw.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
    if parts.count >= 2, parts[0] > 0, parts[1] > 0 {
      return (parts[0], parts[1])
    }
    return (0, 0)
  }

  private static func firstNonEmpty(_ dict: [String: Any], keys: [String]) -> String {
    for key in keys {
      if let value = stringValue(dict[key]), !value.isEmpty {
        return value
      }
    }
    return ""
  }

  private static func stringValue(_ value: Any?) -> String? {
    if let s = value as? String { return s }
    if let n = value as? NSNumber { return n.stringValue }
    return nil
  }

  private static func int64Value(_ value: Any?) -> Int64? {
    if let n = value as? NSNumber { return n.int64Value }
    if let s = value as? String { return Int64(s) }
    return nil
  }

  private static func toHttps(_ raw: String) -> String {
    if raw.hasPrefix("http://") {
      return "https://" + raw.dropFirst("http://".count)
    }
    return raw
  }
}

// MARK: - SQLite 本地仓库

final class TiebaIMStore: Sendable {
  static let shared = TiebaIMStore()

  private let dbHandle = TiebaMutex<OpaquePointer?>(nil)

  private init() {}

  private var databasePath: String {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("SQLite", isDirectory: true)
      .appendingPathComponent("tiebalite_im.db")
      .path
  }

  private static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS dm_account_state (
      owner_uid TEXT PRIMARY KEY NOT NULL,
      priv_gid INTEGER NOT NULL DEFAULT 0,
      last_pulled_msg_id INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS dm_conversations (
      owner_uid TEXT NOT NULL,
      peer_uid INTEGER NOT NULL,
      peer_name TEXT NOT NULL DEFAULT '',
      peer_portrait TEXT NOT NULL DEFAULT '',
      last_preview TEXT NOT NULL DEFAULT '',
      last_time INTEGER NOT NULL DEFAULT 0,
      last_msg_id INTEGER NOT NULL DEFAULT 0,
      unread_count INTEGER NOT NULL DEFAULT 0,
      last_read_msg_id INTEGER NOT NULL DEFAULT 0,
      peer_read_msg_id INTEGER NOT NULL DEFAULT 0,
      last_local_record_id INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (owner_uid, peer_uid)
    );
    CREATE INDEX IF NOT EXISTS idx_dm_conv_owner_time
      ON dm_conversations(owner_uid, last_time DESC, last_msg_id DESC);
    CREATE TABLE IF NOT EXISTS dm_messages (
      local_id TEXT PRIMARY KEY NOT NULL,
      owner_uid TEXT NOT NULL,
      peer_uid INTEGER NOT NULL,
      msg_id INTEGER NOT NULL DEFAULT 0,
      record_id INTEGER NOT NULL DEFAULT 0,
      sender_uid INTEGER NOT NULL DEFAULT 0,
      is_outgoing INTEGER NOT NULL DEFAULT 0,
      msg_type INTEGER NOT NULL DEFAULT 1,
      raw_content TEXT NOT NULL DEFAULT '',
      display_text TEXT NOT NULL DEFAULT '',
      image_url TEXT NOT NULL DEFAULT '',
      big_image_url TEXT NOT NULL DEFAULT '',
      image_width INTEGER NOT NULL DEFAULT 0,
      image_height INTEGER NOT NULL DEFAULT 0,
      local_image_uri TEXT NOT NULL DEFAULT '',
      create_time INTEGER NOT NULL DEFAULT 0,
      send_state INTEGER NOT NULL DEFAULT 0,
      error_message TEXT NOT NULL DEFAULT ''
    );
    CREATE INDEX IF NOT EXISTS idx_dm_msg_owner_peer_time
      ON dm_messages(owner_uid, peer_uid, create_time ASC, msg_id ASC);
    CREATE INDEX IF NOT EXISTS idx_dm_msg_owner_msgid
      ON dm_messages(owner_uid, msg_id);
    CREATE INDEX IF NOT EXISTS idx_dm_msg_owner_recordid
      ON dm_messages(owner_uid, peer_uid, record_id);
    """

  private func withDatabase<R>(_ body: (OpaquePointer) -> R, fallback: R) -> R {
    dbHandle.withLock { handle in
      if handle == nil {
        handle = openDatabaseLocked()
      }
      guard let db = handle else { return fallback }
      return body(db)
    }
  }

  private func openDatabaseLocked() -> OpaquePointer? {
    let path = databasePath
    try? FileManager.default.createDirectory(
      at: URL(fileURLWithPath: path).deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    var handle: OpaquePointer?
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let db = handle else {
      if let handle { sqlite3_close_v2(handle) }
      return nil
    }
    sqlite3_busy_timeout(db, 2000)
    _ = sqlite3_exec(db, "PRAGMA journal_mode = WAL;", nil, nil, nil)
    _ = sqlite3_exec(db, "PRAGMA synchronous = NORMAL;", nil, nil, nil)
    _ = sqlite3_exec(db, Self.schemaSQL, nil, nil, nil)
    return db
  }

  // MARK: - 游标管理

  func accountCursor(ownerUid: String) -> TiebaIMAccountCursor {
    guard !ownerUid.isEmpty else { return TiebaIMAccountCursor() }
    return withDatabase({ db in
      guard let stmt = prepare(db, "SELECT priv_gid, last_pulled_msg_id FROM dm_account_state WHERE owner_uid = ?;") else {
        return TiebaIMAccountCursor()
      }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, ownerUid)
      guard sqlite3_step(stmt) == SQLITE_ROW else { return TiebaIMAccountCursor() }
      return TiebaIMAccountCursor(
        privGid: sqlite3_column_int64(stmt, 0),
        lastPulledMsgId: sqlite3_column_int64(stmt, 1)
      )
    }, fallback: TiebaIMAccountCursor())
  }

  func saveAccountCursor(ownerUid: String, privGid: Int64, lastPulledMsgId: Int64) {
    guard !ownerUid.isEmpty else { return }
    withDatabase({ db in
      let sql = """
        INSERT INTO dm_account_state(owner_uid, priv_gid, last_pulled_msg_id)
        VALUES(?, ?, ?)
        ON CONFLICT(owner_uid) DO UPDATE SET
          priv_gid = CASE WHEN excluded.priv_gid > 0 THEN excluded.priv_gid ELSE dm_account_state.priv_gid END,
          last_pulled_msg_id = MAX(dm_account_state.last_pulled_msg_id, excluded.last_pulled_msg_id);
        """
      guard let stmt = prepare(db, sql) else { return }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, ownerUid)
      sqlite3_bind_int64(stmt, 2, privGid)
      sqlite3_bind_int64(stmt, 3, lastPulledMsgId)
      _ = sqlite3_step(stmt)
    }, fallback: ())
  }

  /// 清空所有本地缓存的 `priv_gid`（用于升级迁移，清除旧版共享 CUID 可能缓存的错误会话组 ID；保留本地消息记录）。
  func clearAllPrivGids() {
    withDatabase({ db in
      _ = sqlite3_exec(db, "UPDATE dm_account_state SET priv_gid = 0;", nil, nil, nil)
    }, fallback: ())
  }

  /// 生成下一条发送消息的 `recordId`（对齐 aiotieba `MsgIDManager.get_local_msg_id`：
  /// `max(lastLocalRecordId, pulledMsgId * 100) + 1`）。
  func nextRecordId(ownerUid: String, peerUid: Int64) -> Int64 {
    let fallbackMs = Int64(Date().timeIntervalSince1970 * 1000)
    guard !ownerUid.isEmpty, peerUid > 0 else { return fallbackMs }
    return withDatabase({ db in
      var lastLocal: Int64 = 0
      var lastMsgId: Int64 = 0
      if let stmt = prepare(db, "SELECT last_local_record_id, last_msg_id FROM dm_conversations WHERE owner_uid = ? AND peer_uid = ?;") {
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ownerUid)
        sqlite3_bind_int64(stmt, 2, peerUid)
        if sqlite3_step(stmt) == SQLITE_ROW {
          lastLocal = sqlite3_column_int64(stmt, 0)
          lastMsgId = sqlite3_column_int64(stmt, 1)
        }
      }
      let scaled = lastMsgId > 0 ? lastMsgId.multipliedReportingOverflow(by: 100).partialValue : 0
      let base = max(lastLocal, scaled > 0 ? scaled : 0)
      let next = base > 0 ? base + 1 : fallbackMs

      let upsertSQL = """
        INSERT INTO dm_conversations(owner_uid, peer_uid, last_local_record_id)
        VALUES(?, ?, ?)
        ON CONFLICT(owner_uid, peer_uid) DO UPDATE SET
          last_local_record_id = MAX(dm_conversations.last_local_record_id, excluded.last_local_record_id);
        """
      if let stmt = prepare(db, upsertSQL) {
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ownerUid)
        sqlite3_bind_int64(stmt, 2, peerUid)
        sqlite3_bind_int64(stmt, 3, next)
        _ = sqlite3_step(stmt)
      }
      return next
    }, fallback: fallbackMs)
  }

  // MARK: - 会话查询与维护

  func conversations(ownerUid: String) -> [TiebaDMConversation] {
    guard !ownerUid.isEmpty else { return [] }
    return withDatabase({ db in
      let sql = """
        SELECT owner_uid, peer_uid, peer_name, peer_portrait, last_preview, last_time,
               last_msg_id, unread_count, last_read_msg_id, peer_read_msg_id
        FROM dm_conversations
        WHERE owner_uid = ? AND (last_time > 0 OR last_preview != '')
        ORDER BY last_time DESC, last_msg_id DESC;
        """
      guard let stmt = prepare(db, sql) else { return [] }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, ownerUid)
      var list: [TiebaDMConversation] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        list.append(readConversation(stmt))
      }
      return list
    }, fallback: [])
  }

  func conversation(ownerUid: String, peerUid: Int64) -> TiebaDMConversation? {
    guard !ownerUid.isEmpty, peerUid > 0 else { return nil }
    return withDatabase({ db in
      let sql = """
        SELECT owner_uid, peer_uid, peer_name, peer_portrait, last_preview, last_time,
               last_msg_id, unread_count, last_read_msg_id, peer_read_msg_id
        FROM dm_conversations
        WHERE owner_uid = ? AND peer_uid = ?;
        """
      guard let stmt = prepare(db, sql) else { return nil }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, ownerUid)
      sqlite3_bind_int64(stmt, 2, peerUid)
      guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
      return readConversation(stmt)
    }, fallback: nil)
  }

  func totalUnreadCount(ownerUid: String) -> Int {
    guard !ownerUid.isEmpty else { return 0 }
    return withDatabase({ db in
      guard let stmt = prepare(db, "SELECT COALESCE(SUM(unread_count), 0) FROM dm_conversations WHERE owner_uid = ?;") else {
        return 0
      }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, ownerUid)
      guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
      return Int(sqlite3_column_int64(stmt, 0))
    }, fallback: 0)
  }

  func messages(ownerUid: String, peerUid: Int64, limit: Int = 300) -> [TiebaDMMessage] {
    guard !ownerUid.isEmpty, peerUid > 0 else { return [] }
    return withDatabase({ db in
      let sql = """
        SELECT local_id, owner_uid, peer_uid, msg_id, record_id, sender_uid, is_outgoing,
               msg_type, raw_content, display_text, image_url, big_image_url,
               image_width, image_height, local_image_uri, create_time, send_state, error_message
        FROM (
          SELECT *, rowid AS rid FROM dm_messages
          WHERE owner_uid = ? AND peer_uid = ?
          ORDER BY create_time DESC,
                   CASE WHEN msg_id > 0 THEN msg_id ELSE record_id END DESC,
                   rid DESC
          LIMIT ?
        )
        ORDER BY create_time ASC,
                 CASE WHEN msg_id > 0 THEN msg_id ELSE record_id END ASC,
                 rid ASC;
        """
      guard let stmt = prepare(db, sql) else { return [] }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, ownerUid)
      sqlite3_bind_int64(stmt, 2, peerUid)
      sqlite3_bind_int64(stmt, 3, Int64(max(limit, 1)))
      var list: [TiebaDMMessage] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        list.append(readMessage(stmt))
      }
      return list
    }, fallback: [])
  }

  func ensureConversationMetadata(ownerUid: String, peerUid: Int64, peerName: String, peerPortrait: String) {
    guard !ownerUid.isEmpty, peerUid > 0 else { return }
    let cleanPortrait = TiebaSimpleRowParser.cleanPortrait(peerPortrait)
    withDatabase({ db in
      let sql = """
        INSERT INTO dm_conversations(owner_uid, peer_uid, peer_name, peer_portrait)
        VALUES(?, ?, ?, ?)
        ON CONFLICT(owner_uid, peer_uid) DO UPDATE SET
          peer_name = CASE WHEN excluded.peer_name != '' THEN excluded.peer_name ELSE dm_conversations.peer_name END,
          peer_portrait = CASE WHEN excluded.peer_portrait != '' THEN excluded.peer_portrait ELSE dm_conversations.peer_portrait END;
        """
      guard let stmt = prepare(db, sql) else { return }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, ownerUid)
      sqlite3_bind_int64(stmt, 2, peerUid)
      bindText(stmt, 3, peerName)
      bindText(stmt, 4, cleanPortrait)
      _ = sqlite3_step(stmt)
    }, fallback: ())
  }

  func updatePeerReadReceipt(ownerUid: String, peerUid: Int64, readMsgId: Int64) {
    guard !ownerUid.isEmpty, peerUid > 0, readMsgId > 0 else { return }
    withDatabase({ db in
      let sql = """
        UPDATE dm_conversations
        SET peer_read_msg_id = MAX(peer_read_msg_id, ?)
        WHERE owner_uid = ? AND peer_uid = ?;
        """
      guard let stmt = prepare(db, sql) else { return }
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_int64(stmt, 1, readMsgId)
      bindText(stmt, 2, ownerUid)
      sqlite3_bind_int64(stmt, 3, peerUid)
      _ = sqlite3_step(stmt)
    }, fallback: ())
  }

  /// 清零会话未读数并推进 `last_read_msg_id`，返回待上报服务端的最新 `msg_id`。
  func markConversationRead(ownerUid: String, peerUid: Int64) -> Int64 {
    guard !ownerUid.isEmpty, peerUid > 0 else { return 0 }
    return withDatabase({ db in
      var lastMsgId: Int64 = 0
      if let stmt = prepare(db, "SELECT last_msg_id FROM dm_conversations WHERE owner_uid = ? AND peer_uid = ?;") {
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ownerUid)
        sqlite3_bind_int64(stmt, 2, peerUid)
        if sqlite3_step(stmt) == SQLITE_ROW {
          lastMsgId = sqlite3_column_int64(stmt, 0)
        }
      }
      if let stmt = prepare(db, """
        UPDATE dm_conversations
        SET unread_count = 0,
            last_read_msg_id = MAX(last_read_msg_id, last_msg_id)
        WHERE owner_uid = ? AND peer_uid = ?;
        """) {
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ownerUid)
        sqlite3_bind_int64(stmt, 2, peerUid)
        _ = sqlite3_step(stmt)
      }
      return lastMsgId
    }, fallback: 0)
  }

  func deleteConversation(ownerUid: String, peerUid: Int64) {
    guard !ownerUid.isEmpty, peerUid > 0 else { return }
    withDatabase({ db in
      if let stmt = prepare(db, "DELETE FROM dm_messages WHERE owner_uid = ? AND peer_uid = ?;") {
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ownerUid)
        sqlite3_bind_int64(stmt, 2, peerUid)
        _ = sqlite3_step(stmt)
      }
      if let stmt = prepare(db, "DELETE FROM dm_conversations WHERE owner_uid = ? AND peer_uid = ?;") {
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ownerUid)
        sqlite3_bind_int64(stmt, 2, peerUid)
        _ = sqlite3_step(stmt)
      }
    }, fallback: ())
  }

  // MARK: - 写入与合并消息

  /// 插入本地乐观发送消息（先上屏，再走网络回填）。
  func insertOptimisticMessage(
    ownerUid: String,
    peerUid: Int64,
    peerName: String,
    peerPortrait: String,
    senderUid: Int64,
    recordId: Int64,
    msgType: Int32,
    rawContent: String,
    displayText: String,
    localImageUri: String = "",
    imageWidth: Int = 0,
    imageHeight: Int = 0
  ) -> TiebaDMMessage {
    let now = Int64(Date().timeIntervalSince1970)
    let message = TiebaDMMessage(
      localId: "l:\(UUID().uuidString)",
      ownerUid: ownerUid,
      peerUid: peerUid,
      msgId: 0,
      recordId: recordId,
      senderUid: senderUid,
      isOutgoing: true,
      msgType: msgType,
      rawContent: rawContent,
      displayText: displayText,
      imageURL: "",
      bigImageURL: "",
      imageWidth: imageWidth,
      imageHeight: imageHeight,
      localImageUri: localImageUri,
      createTime: now,
      sendState: .sending,
      errorMessage: ""
    )
    let cleanPortrait = TiebaSimpleRowParser.cleanPortrait(peerPortrait)
    withDatabase({ db in
      insertMessageRowLocked(db, message)
      upsertConversationSummaryLocked(
        db,
        ownerUid: ownerUid,
        peerUid: peerUid,
        peerName: peerName,
        peerPortrait: cleanPortrait,
        preview: message.previewSummary,
        time: now,
        msgId: 0,
        incrementUnread: false,
        recordId: recordId
      )
    }, fallback: ())
    return message
  }

  func markOptimisticSending(localId: String, recordId: Int64) {
    withDatabase({ db in
      guard let stmt = prepare(db, "UPDATE dm_messages SET send_state = 1, error_message = '', record_id = ? WHERE local_id = ?;") else {
        return
      }
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_int64(stmt, 1, recordId)
      bindText(stmt, 2, localId)
      _ = sqlite3_step(stmt)
    }, fallback: ())
  }

  func markOptimisticSent(
    localId: String,
    ownerUid: String,
    peerUid: Int64,
    msgId: Int64,
    recordId: Int64,
    rawContent: String? = nil,
    imageURL: String? = nil,
    bigImageURL: String? = nil,
    width: Int? = nil,
    height: Int? = nil
  ) {
    withDatabase({ db in
      let sql = """
        UPDATE dm_messages
        SET msg_id = CASE WHEN ? > 0 THEN ? ELSE msg_id END,
            record_id = CASE WHEN ? > 0 THEN ? ELSE record_id END,
            raw_content = COALESCE(?, raw_content),
            image_url = COALESCE(?, image_url),
            big_image_url = COALESCE(?, big_image_url),
            image_width = COALESCE(?, image_width),
            image_height = COALESCE(?, image_height),
            send_state = 0,
            error_message = ''
        WHERE local_id = ?;
        """
      if let stmt = prepare(db, sql) {
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, msgId)
        sqlite3_bind_int64(stmt, 2, msgId)
        sqlite3_bind_int64(stmt, 3, recordId)
        sqlite3_bind_int64(stmt, 4, recordId)
        bindOptionalText(stmt, 5, rawContent)
        bindOptionalText(stmt, 6, imageURL)
        bindOptionalText(stmt, 7, bigImageURL)
        bindOptionalInt64(stmt, 8, width.map(Int64.init))
        bindOptionalInt64(stmt, 9, height.map(Int64.init))
        bindText(stmt, 10, localId)
        _ = sqlite3_step(stmt)
      }
      if msgId > 0, let stmt = prepare(db, """
        UPDATE dm_conversations
        SET last_msg_id = MAX(last_msg_id, ?),
            last_read_msg_id = MAX(last_read_msg_id, ?),
            last_local_record_id = MAX(last_local_record_id, ?)
        WHERE owner_uid = ? AND peer_uid = ?;
        """) {
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, msgId)
        sqlite3_bind_int64(stmt, 2, msgId)
        sqlite3_bind_int64(stmt, 3, recordId)
        bindText(stmt, 4, ownerUid)
        sqlite3_bind_int64(stmt, 5, peerUid)
        _ = sqlite3_step(stmt)
      }
    }, fallback: ())
  }

  func markOptimisticFailed(localId: String, errorMessage: String) {
    withDatabase({ db in
      guard let stmt = prepare(db, "UPDATE dm_messages SET send_state = 2, error_message = ? WHERE local_id = ?;") else {
        return
      }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, errorMessage)
      bindText(stmt, 2, localId)
      _ = sqlite3_step(stmt)
    }, fallback: ())
  }

  /// 合并服务端拉取的消息（自动按 msgId / recordId 去重，返回是否为全新消息）。
  @discardableResult
  func upsertServerMessage(
    ownerUid: String,
    peerUid: Int64,
    peerName: String,
    peerPortrait: String,
    senderUid: Int64,
    isOutgoing: Bool,
    msgId: Int64,
    recordId: Int64,
    msgType: Int32,
    rawContent: String,
    duration: Int32,
    link: String,
    createTime: Int64,
    isActiveChat: Bool
  ) -> Bool {
    guard !ownerUid.isEmpty, peerUid > 0 else { return false }
    let parsed = TiebaIMContentParser.parse(
      msgType: msgType,
      rawContent: rawContent,
      duration: duration,
      link: link
    )
    let cleanPortrait = TiebaSimpleRowParser.cleanPortrait(peerPortrait)
    let effectiveTime = createTime > 0 ? createTime : Int64(Date().timeIntervalSince1970)
    let normalizedType: Int32 = parsed.isImage ? 2 : msgType

    return withDatabase({ db in
      // 1. 按 msgId 查重
      if msgId > 0, let existingLocalId = findLocalId(db, ownerUid: ownerUid, msgId: msgId) {
        updateExistingServerMessageLocked(
          db,
          localId: existingLocalId,
          msgId: msgId,
          recordId: recordId,
          msgType: normalizedType,
          rawContent: rawContent,
          parsed: parsed,
          createTime: effectiveTime
        )
        ensurePeerProfileLocked(db, ownerUid: ownerUid, peerUid: peerUid, peerName: peerName, peerPortrait: cleanPortrait)
        return false
      }

      // 2. 按 recordId 合并本地乐观发送回显（避免发出后拉取产生重复气泡）
      if recordId > 0, let existingLocalId = findLocalId(db, ownerUid: ownerUid, peerUid: peerUid, recordId: recordId) {
        updateExistingServerMessageLocked(
          db,
          localId: existingLocalId,
          msgId: msgId,
          recordId: recordId,
          msgType: normalizedType,
          rawContent: rawContent,
          parsed: parsed,
          createTime: effectiveTime
        )
        upsertConversationSummaryLocked(
          db,
          ownerUid: ownerUid,
          peerUid: peerUid,
          peerName: peerName,
          peerPortrait: cleanPortrait,
          preview: parsed.previewSummary,
          time: effectiveTime,
          msgId: msgId,
          incrementUnread: false,
          recordId: recordId
        )
        return false
      }

      // 3. 新消息落库
      let localId = msgId > 0 ? "s:\(ownerUid):\(msgId)" : "r:\(UUID().uuidString)"
      let message = TiebaDMMessage(
        localId: localId,
        ownerUid: ownerUid,
        peerUid: peerUid,
        msgId: msgId,
        recordId: recordId,
        senderUid: senderUid,
        isOutgoing: isOutgoing,
        msgType: normalizedType,
        rawContent: rawContent,
        displayText: parsed.displayText,
        imageURL: parsed.imageURL,
        bigImageURL: parsed.bigImageURL,
        imageWidth: parsed.imageWidth,
        imageHeight: parsed.imageHeight,
        localImageUri: "",
        createTime: effectiveTime,
        sendState: .sent,
        errorMessage: ""
      )
      insertMessageRowLocked(db, message)

      let lastReadId = currentLastReadMsgIdLocked(db, ownerUid: ownerUid, peerUid: peerUid)
      let shouldCountUnread = !isOutgoing && !isActiveChat && (msgId == 0 || msgId > lastReadId)
      upsertConversationSummaryLocked(
        db,
        ownerUid: ownerUid,
        peerUid: peerUid,
        peerName: peerName,
        peerPortrait: cleanPortrait,
        preview: parsed.previewSummary,
        time: effectiveTime,
        msgId: msgId,
        incrementUnread: shouldCountUnread,
        recordId: isOutgoing ? recordId : 0
      )
      if isActiveChat && msgId > 0 {
        if let stmt = prepare(db, "UPDATE dm_conversations SET unread_count = 0, last_read_msg_id = MAX(last_read_msg_id, ?) WHERE owner_uid = ? AND peer_uid = ?;") {
          defer { sqlite3_finalize(stmt) }
          sqlite3_bind_int64(stmt, 1, msgId)
          bindText(stmt, 2, ownerUid)
          sqlite3_bind_int64(stmt, 3, peerUid)
          _ = sqlite3_step(stmt)
        }
      }
      return true
    }, fallback: false)
  }

  /// 返回需要补齐资料（缺少头像或仅有占位昵称）的对端 UID 列表。
  func peerUidsNeedingProfileBackfill(ownerUid: String, limit: Int = 10) -> [Int64] {
    guard !ownerUid.isEmpty else { return [] }
    return withDatabase({ db in
      let sql = """
        SELECT peer_uid FROM dm_conversations
        WHERE owner_uid = ? AND (peer_portrait = '' OR peer_name = '' OR peer_name LIKE '用户 %')
        ORDER BY last_time DESC
        LIMIT ?;
        """
      guard let stmt = prepare(db, sql) else { return [] }
      defer { sqlite3_finalize(stmt) }
      bindText(stmt, 1, ownerUid)
      sqlite3_bind_int64(stmt, 2, Int64(limit))
      var result: [Int64] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        result.append(sqlite3_column_int64(stmt, 0))
      }
      return result
    }, fallback: [])
  }

  // MARK: - 内部 SQLite 辅助

  private func insertMessageRowLocked(_ db: OpaquePointer, _ message: TiebaDMMessage) {
    let sql = """
      INSERT OR REPLACE INTO dm_messages(
        local_id, owner_uid, peer_uid, msg_id, record_id, sender_uid, is_outgoing,
        msg_type, raw_content, display_text, image_url, big_image_url,
        image_width, image_height, local_image_uri, create_time, send_state, error_message
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
      """
    guard let stmt = prepare(db, sql) else { return }
    defer { sqlite3_finalize(stmt) }
    bindText(stmt, 1, message.localId)
    bindText(stmt, 2, message.ownerUid)
    sqlite3_bind_int64(stmt, 3, message.peerUid)
    sqlite3_bind_int64(stmt, 4, message.msgId)
    sqlite3_bind_int64(stmt, 5, message.recordId)
    sqlite3_bind_int64(stmt, 6, message.senderUid)
    sqlite3_bind_int64(stmt, 7, message.isOutgoing ? 1 : 0)
    sqlite3_bind_int64(stmt, 8, Int64(message.msgType))
    bindText(stmt, 9, message.rawContent)
    bindText(stmt, 10, message.displayText)
    bindText(stmt, 11, message.imageURL)
    bindText(stmt, 12, message.bigImageURL)
    sqlite3_bind_int64(stmt, 13, Int64(message.imageWidth))
    sqlite3_bind_int64(stmt, 14, Int64(message.imageHeight))
    bindText(stmt, 15, message.localImageUri)
    sqlite3_bind_int64(stmt, 16, message.createTime)
    sqlite3_bind_int64(stmt, 17, Int64(message.sendState.rawValue))
    bindText(stmt, 18, message.errorMessage)
    _ = sqlite3_step(stmt)
  }

  private func updateExistingServerMessageLocked(
    _ db: OpaquePointer,
    localId: String,
    msgId: Int64,
    recordId: Int64,
    msgType: Int32,
    rawContent: String,
    parsed: TiebaIMParsedContent,
    createTime: Int64
  ) {
    let sql = """
      UPDATE dm_messages
      SET msg_id = CASE WHEN ? > 0 THEN ? ELSE msg_id END,
          record_id = CASE WHEN ? > 0 THEN ? ELSE record_id END,
          msg_type = ?,
          raw_content = CASE WHEN ? != '' THEN ? ELSE raw_content END,
          display_text = CASE WHEN ? != '' THEN ? ELSE display_text END,
          image_url = CASE WHEN ? != '' THEN ? ELSE image_url END,
          big_image_url = CASE WHEN ? != '' THEN ? ELSE big_image_url END,
          image_width = CASE WHEN ? > 0 THEN ? ELSE image_width END,
          image_height = CASE WHEN ? > 0 THEN ? ELSE image_height END,
          create_time = CASE WHEN ? > 0 THEN ? ELSE create_time END,
          send_state = 0,
          error_message = ''
      WHERE local_id = ?;
      """
    guard let stmt = prepare(db, sql) else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int64(stmt, 1, msgId)
    sqlite3_bind_int64(stmt, 2, msgId)
    sqlite3_bind_int64(stmt, 3, recordId)
    sqlite3_bind_int64(stmt, 4, recordId)
    sqlite3_bind_int64(stmt, 5, Int64(msgType))
    bindText(stmt, 6, rawContent)
    bindText(stmt, 7, rawContent)
    bindText(stmt, 8, parsed.displayText)
    bindText(stmt, 9, parsed.displayText)
    bindText(stmt, 10, parsed.imageURL)
    bindText(stmt, 11, parsed.imageURL)
    bindText(stmt, 12, parsed.bigImageURL)
    bindText(stmt, 13, parsed.bigImageURL)
    sqlite3_bind_int64(stmt, 14, Int64(parsed.imageWidth))
    sqlite3_bind_int64(stmt, 15, Int64(parsed.imageWidth))
    sqlite3_bind_int64(stmt, 16, Int64(parsed.imageHeight))
    sqlite3_bind_int64(stmt, 17, Int64(parsed.imageHeight))
    sqlite3_bind_int64(stmt, 18, createTime)
    sqlite3_bind_int64(stmt, 19, createTime)
    bindText(stmt, 20, localId)
    _ = sqlite3_step(stmt)
  }

  private func upsertConversationSummaryLocked(
    _ db: OpaquePointer,
    ownerUid: String,
    peerUid: Int64,
    peerName: String,
    peerPortrait: String,
    preview: String,
    time: Int64,
    msgId: Int64,
    incrementUnread: Bool,
    recordId: Int64
  ) {
    let sql = """
      INSERT INTO dm_conversations(
        owner_uid, peer_uid, peer_name, peer_portrait, last_preview, last_time,
        last_msg_id, unread_count, last_local_record_id
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(owner_uid, peer_uid) DO UPDATE SET
        peer_name = CASE WHEN excluded.peer_name != '' THEN excluded.peer_name ELSE dm_conversations.peer_name END,
        peer_portrait = CASE WHEN excluded.peer_portrait != '' THEN excluded.peer_portrait ELSE dm_conversations.peer_portrait END,
        last_preview = CASE
          WHEN excluded.last_time > dm_conversations.last_time
            OR (excluded.last_time = dm_conversations.last_time AND excluded.last_msg_id >= dm_conversations.last_msg_id)
          THEN excluded.last_preview
          ELSE dm_conversations.last_preview
        END,
        last_time = MAX(dm_conversations.last_time, excluded.last_time),
        last_msg_id = MAX(dm_conversations.last_msg_id, excluded.last_msg_id),
        unread_count = dm_conversations.unread_count + excluded.unread_count,
        last_local_record_id = MAX(dm_conversations.last_local_record_id, excluded.last_local_record_id);
      """
    guard let stmt = prepare(db, sql) else { return }
    defer { sqlite3_finalize(stmt) }
    bindText(stmt, 1, ownerUid)
    sqlite3_bind_int64(stmt, 2, peerUid)
    bindText(stmt, 3, peerName)
    bindText(stmt, 4, peerPortrait)
    bindText(stmt, 5, preview)
    sqlite3_bind_int64(stmt, 6, time)
    sqlite3_bind_int64(stmt, 7, msgId)
    sqlite3_bind_int64(stmt, 8, incrementUnread ? 1 : 0)
    sqlite3_bind_int64(stmt, 9, recordId)
    _ = sqlite3_step(stmt)
  }

  private func ensurePeerProfileLocked(
    _ db: OpaquePointer,
    ownerUid: String,
    peerUid: Int64,
    peerName: String,
    peerPortrait: String
  ) {
    guard !peerName.isEmpty || !peerPortrait.isEmpty else { return }
    let sql = """
      UPDATE dm_conversations
      SET peer_name = CASE WHEN ? != '' THEN ? ELSE peer_name END,
          peer_portrait = CASE WHEN ? != '' THEN ? ELSE peer_portrait END
      WHERE owner_uid = ? AND peer_uid = ?;
      """
    guard let stmt = prepare(db, sql) else { return }
    defer { sqlite3_finalize(stmt) }
    bindText(stmt, 1, peerName)
    bindText(stmt, 2, peerName)
    bindText(stmt, 3, peerPortrait)
    bindText(stmt, 4, peerPortrait)
    bindText(stmt, 5, ownerUid)
    sqlite3_bind_int64(stmt, 6, peerUid)
    _ = sqlite3_step(stmt)
  }

  private func findLocalId(_ db: OpaquePointer, ownerUid: String, msgId: Int64) -> String? {
    guard let stmt = prepare(db, "SELECT local_id FROM dm_messages WHERE owner_uid = ? AND msg_id = ? LIMIT 1;") else {
      return nil
    }
    defer { sqlite3_finalize(stmt) }
    bindText(stmt, 1, ownerUid)
    sqlite3_bind_int64(stmt, 2, msgId)
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    return columnText(stmt, 0)
  }

  private func findLocalId(_ db: OpaquePointer, ownerUid: String, peerUid: Int64, recordId: Int64) -> String? {
    guard let stmt = prepare(db, "SELECT local_id FROM dm_messages WHERE owner_uid = ? AND peer_uid = ? AND record_id = ? LIMIT 1;") else {
      return nil
    }
    defer { sqlite3_finalize(stmt) }
    bindText(stmt, 1, ownerUid)
    sqlite3_bind_int64(stmt, 2, peerUid)
    sqlite3_bind_int64(stmt, 3, recordId)
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    return columnText(stmt, 0)
  }

  private func currentLastReadMsgIdLocked(_ db: OpaquePointer, ownerUid: String, peerUid: Int64) -> Int64 {
    guard let stmt = prepare(db, "SELECT last_read_msg_id FROM dm_conversations WHERE owner_uid = ? AND peer_uid = ?;") else {
      return 0
    }
    defer { sqlite3_finalize(stmt) }
    bindText(stmt, 1, ownerUid)
    sqlite3_bind_int64(stmt, 2, peerUid)
    guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
    return sqlite3_column_int64(stmt, 0)
  }

  private func readConversation(_ stmt: OpaquePointer) -> TiebaDMConversation {
    TiebaDMConversation(
      ownerUid: columnText(stmt, 0),
      peerUid: sqlite3_column_int64(stmt, 1),
      peerName: columnText(stmt, 2),
      peerPortrait: columnText(stmt, 3),
      lastPreview: columnText(stmt, 4),
      lastTime: sqlite3_column_int64(stmt, 5),
      lastMsgId: sqlite3_column_int64(stmt, 6),
      unreadCount: Int(sqlite3_column_int64(stmt, 7)),
      lastReadMsgId: sqlite3_column_int64(stmt, 8),
      peerReadMsgId: sqlite3_column_int64(stmt, 9)
    )
  }

  private func readMessage(_ stmt: OpaquePointer) -> TiebaDMMessage {
    TiebaDMMessage(
      localId: columnText(stmt, 0),
      ownerUid: columnText(stmt, 1),
      peerUid: sqlite3_column_int64(stmt, 2),
      msgId: sqlite3_column_int64(stmt, 3),
      recordId: sqlite3_column_int64(stmt, 4),
      senderUid: sqlite3_column_int64(stmt, 5),
      isOutgoing: sqlite3_column_int64(stmt, 6) != 0,
      msgType: Int32(sqlite3_column_int64(stmt, 7)),
      rawContent: columnText(stmt, 8),
      displayText: columnText(stmt, 9),
      imageURL: columnText(stmt, 10),
      bigImageURL: columnText(stmt, 11),
      imageWidth: Int(sqlite3_column_int64(stmt, 12)),
      imageHeight: Int(sqlite3_column_int64(stmt, 13)),
      localImageUri: columnText(stmt, 14),
      createTime: sqlite3_column_int64(stmt, 15),
      sendState: TiebaDMSendState(rawValue: Int(sqlite3_column_int64(stmt, 16))) ?? .sent,
      errorMessage: columnText(stmt, 17)
    )
  }

  private func prepare(_ db: OpaquePointer, _ sql: String) -> OpaquePointer? {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
    return stmt
  }

  private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
    sqlite3_bind_text(stmt, index, value, -1, TiebaSQLiteCore.transient())
  }

  private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
    if let value {
      bindText(stmt, index, value)
    } else {
      sqlite3_bind_null(stmt, index)
    }
  }

  private func bindOptionalInt64(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64?) {
    if let value {
      sqlite3_bind_int64(stmt, index, value)
    } else {
      sqlite3_bind_null(stmt, index)
    }
  }

  private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
    TiebaSQLiteCore.columnString(stmt, index) ?? ""
  }
}
