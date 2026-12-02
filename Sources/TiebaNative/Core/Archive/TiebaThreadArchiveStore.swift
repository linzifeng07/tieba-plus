// 贴子本地离线存档仓库（SQLite 持久化 + 增量合并 + 被删楼层/楼中楼保留）。
//
// 所有数据统一落在 $(Documents)/SQLite/tiebalite.db（不建第二库文件），表结构由
// TiebaDatabaseSchema v4 与 TiebaSQLite.relationalSchema 双保险建表。
//
// 保留契约（防误删核心防线）：
// 1. mergeSync 永远不执行 DELETE —— 原帖被删除的楼层与楼中楼全部原样保留并标记 is_deleted = 1；
// 2. 只有整帖全部页抓取无错（fullThreadCrawlCompleted == true）时，才把未出现的旧楼标为已删除；
// 3. 只有单楼楼中楼全页抓取无错（进入 fullSubPostsByPostId）时，才把该楼未出现的旧楼中楼标为已删除；
// 4. 若后续原帖恢复可见（解屏蔽/审核通过），再次更新会自动把 is_deleted 复原为 0。
import Foundation

// MARK: - 设置开关（默认关闭）

enum TiebaThreadArchivePreferences {
  static let enabledKey = "threadArchiveEnabled"

  /// 贴子存档功能开关：默认关闭，可在设置中手动开启。
  static var isEnabled: Bool {
    TiebaPreferences.bool(enabledKey, default: false)
  }

  @discardableResult
  static func setEnabled(_ enabled: Bool) -> Bool {
    TiebaPreferences.set(enabledKey, bool: enabled)
  }
}

// MARK: - 领域模型

struct TiebaArchivedThreadSummary: Sendable, Equatable {
  var threadId: String
  var title: String
  var forumId: String
  var forumName: String
  var forumAvatar: String
  var authorId: String
  var authorName: String
  var authorNameShow: String
  var authorPortrait: String
  var authorLevel: Int
  var authorIp: String
  var firstPostId: String
  var replyNum: Int
  var viewNum: Int
  var zanNum: Int
  var createTimeMs: Double
  var poll: TiebaThreadPoll?
  var archivedAtMs: Double
  var updatedAtMs: Double
  var floorCount: Int
  var deletedFloorCount: Int
  var subpostCount: Int
  var deletedSubpostCount: Int
  var isThreadDeleted: Bool

  var displayName: String {
    authorNameShow.isEmpty ? authorName : authorNameShow
  }

  var totalDeletedCount: Int {
    deletedFloorCount + deletedSubpostCount
  }

  var asThreadInfo: TiebaThreadInfo {
    TiebaThreadInfo(
      id: threadId,
      title: title,
      forumId: forumId,
      forumName: forumName,
      forumAvatar: forumAvatar,
      authorId: authorId,
      authorName: authorName,
      authorNameShow: authorNameShow,
      authorPortrait: authorPortrait,
      authorLevel: authorLevel,
      authorIp: authorIp,
      replyNum: max(replyNum, max(0, floorCount - 1)),
      viewNum: viewNum,
      zanNum: zanNum,
      hasAgree: false,
      createTimeMs: createTimeMs,
      firstPostId: firstPostId,
      poll: poll
    )
  }
}

struct TiebaArchivedThreadSnapshot: Sendable {
  var summary: TiebaArchivedThreadSummary
  var mainPost: TiebaThreadPost?
  /// 不含主贴的楼层列表（按 floor 升序排列，含 isArchivedDeleted == true 的已删楼层）。
  var posts: [TiebaThreadPost]
}

struct TiebaArchivedFloorSubPosts: Sendable {
  var summary: TiebaArchivedThreadSummary
  var floorPost: TiebaThreadPost?
  /// 该楼全部已存档楼中楼（按时间升序排列，含已删除保留项）。
  var subPosts: [TiebaThreadPost]
}

struct TiebaThreadArchiveSyncReport: Sendable {
  var threadId: String
  var isNewArchive: Bool
  var threadDeleted: Bool
  var addedFloors: Int
  var updatedFloors: Int
  var newlyDeletedFloors: Int
  var totalFloors: Int
  var totalDeletedFloors: Int
  var addedSubPosts: Int
  var newlyDeletedSubPosts: Int
  var totalSubPosts: Int
  var totalDeletedSubPosts: Int
  var subpostSyncFailedFloors: Int

  var summaryText: String {
    if threadDeleted {
      return "原帖已无法访问或被删除，本地存档已完整保留（\(totalFloors) 楼）"
    }
    if isNewArchive {
      var text = "已存档：共 \(totalFloors) 楼"
      if totalSubPosts > 0 { text += " · \(totalSubPosts) 条楼中楼" }
      if subpostSyncFailedFloors > 0 {
        text += "（\(subpostSyncFailedFloors) 层楼中楼待重试）"
      }
      return text
    }
    var parts: [String] = []
    if addedFloors > 0 { parts.append("新增 \(addedFloors) 楼") }
    if addedSubPosts > 0 { parts.append("新增 \(addedSubPosts) 条楼中楼") }
    if newlyDeletedFloors > 0 { parts.append("保留 \(newlyDeletedFloors) 层新删楼") }
    if newlyDeletedSubPosts > 0 { parts.append("保留 \(newlyDeletedSubPosts) 条新删楼中楼") }
    if parts.isEmpty {
      var text = "存档已是最新（共 \(totalFloors) 楼"
      if totalSubPosts > 0 { text += " · \(totalSubPosts) 条楼中楼" }
      let totalDel = totalDeletedFloors + totalDeletedSubPosts
      if totalDel > 0 { text += " · 保留 \(totalDel) 条已删" }
      text += "）"
      return text
    }
    var text = "已更新：" + parts.joined(separator: "，")
    if subpostSyncFailedFloors > 0 {
      text += "（\(subpostSyncFailedFloors) 层楼中楼同步未完成）"
    }
    return text
  }
}

struct TiebaThreadArchiveProgress: Sendable {
  enum Stage: Sendable {
    case fetchingPages
    case fetchingSubPosts
    case saving
  }

  var threadId: String
  var stage: Stage
  var completed: Int
  var total: Int

  var text: String {
    switch stage {
    case .fetchingPages:
      if total > 0 {
        return "正在存档正文 \(completed)/\(total) 页…"
      }
      return "正在抓取帖子第 \(max(completed, 1)) 页…"
    case .fetchingSubPosts:
      if total > 0 {
        return "正在同步楼中楼 \(completed)/\(total) 层…"
      }
      return "正在同步楼中楼…"
    case .saving:
      return "正在写入本地存档…"
    }
  }

  var fraction: Double? {
    switch stage {
    case .fetchingPages:
      guard total > 0 else { return nil }
      return min(0.45, 0.45 * Double(completed) / Double(total))
    case .fetchingSubPosts:
      guard total > 0 else { return 0.5 }
      return 0.45 + 0.50 * Double(min(completed, total)) / Double(total)
    case .saving:
      return 0.98
    }
  }
}

// MARK: - SQLite 仓库

final class TiebaThreadArchiveStore: Sendable {
  static let shared = TiebaThreadArchiveStore()
  static let didChangeNotification = Notification.Name("TiebaThreadArchiveDidChange")

  let databaseName: String

  init(databaseName: String = TiebaSQLite.mainDatabase) {
    self.databaseName = databaseName
  }

  private var db: TiebaSQLite { TiebaSQLite.shared }

  private func ensureTables() throws {
    if databaseName != TiebaSQLite.mainDatabase {
      try db.exec(database: databaseName, sql: TiebaDatabaseSchema.threadArchiveDDL)
    }
  }

  // MARK: - 读操作

  func isArchived(threadId: String) -> Bool {
    guard !threadId.isEmpty else { return false }
    let sql = "SELECT 1 AS hit FROM \(TiebaDatabaseSchema.threadArchivesTable) WHERE thread_id = ? LIMIT 1;"
    let row = try? db.queryFirst(database: databaseName, sql: sql, params: [["v": threadId]])
    return row != nil
  }

  func archiveCount() -> Int {
    let sql = "SELECT COUNT(*) AS cnt FROM \(TiebaDatabaseSchema.threadArchivesTable);"
    guard let row = try? db.queryFirst(database: databaseName, sql: sql, params: []) else { return 0 }
    return Self.intValue(row["cnt"])
  }

  func listSummaries() -> [TiebaArchivedThreadSummary] {
    let sql = """
      SELECT * FROM \(TiebaDatabaseSchema.threadArchivesTable)
      ORDER BY updated_at_ms DESC, archived_at_ms DESC;
      """
    guard let rows = try? db.query(database: databaseName, sql: sql, params: []) else { return [] }
    return rows.compactMap(Self.decodeSummary)
  }

  func summary(threadId: String) -> TiebaArchivedThreadSummary? {
    guard !threadId.isEmpty else { return nil }
    let sql = "SELECT * FROM \(TiebaDatabaseSchema.threadArchivesTable) WHERE thread_id = ? LIMIT 1;"
    guard let row = try? db.queryFirst(database: databaseName, sql: sql, params: [["v": threadId]]) else {
      return nil
    }
    return Self.decodeSummary(row)
  }

  /// 返回该帖所有已有楼中楼存档记录的父楼 post_id 集合（含已删楼中楼），
  /// 这样即使线上某楼的楼中楼被全部删光（线上 subPostNum 掉回 0），更新时仍会核查并标为已删除。
  func existingSubPostParentIds(threadId: String) -> Set<String> {
    guard !threadId.isEmpty else { return [] }
    let sql = "SELECT DISTINCT post_id FROM \(TiebaDatabaseSchema.threadArchiveSubPostsTable) WHERE thread_id = ?;"
    guard let rows = try? db.query(database: databaseName, sql: sql, params: [["v": threadId]]) else {
      return []
    }
    return Set(rows.compactMap { $0["post_id"] as? String }.filter { !$0.isEmpty })
  }

  /// 加载整帖离线存档（含所有楼层 + 每层前 3 条楼中楼预览及真实归档楼中楼总数）。
  func loadThread(threadId: String) -> TiebaArchivedThreadSnapshot? {
    guard let summary = summary(threadId: threadId) else { return nil }
    let postSql = """
      SELECT * FROM \(TiebaDatabaseSchema.threadArchivePostsTable)
      WHERE thread_id = ?
      ORDER BY floor ASC, create_time_ms ASC, post_id ASC;
      """
    let subSql = """
      SELECT * FROM \(TiebaDatabaseSchema.threadArchiveSubPostsTable)
      WHERE thread_id = ?
      ORDER BY post_id ASC, create_time_ms ASC, subpost_id ASC;
      """
    guard let postRows = try? db.query(database: databaseName, sql: postSql, params: [["v": threadId]]) else {
      return nil
    }
    let subRows = (try? db.query(database: databaseName, sql: subSql, params: [["v": threadId]])) ?? []

    var subPostsByParent: [String: [TiebaThreadSubPost]] = [:]
    var subPostCountByParent: [String: Int] = [:]
    for row in subRows {
      guard let postId = row["post_id"] as? String, !postId.isEmpty else { continue }
      subPostCountByParent[postId, default: 0] += 1
      if (subPostsByParent[postId]?.count ?? 0) < 3, let preview = Self.decodeSubPostPreview(row) {
        subPostsByParent[postId, default: []].append(preview)
      }
    }

    var allPosts: [TiebaThreadPost] = []
    allPosts.reserveCapacity(postRows.count)
    for row in postRows {
      guard var post = Self.decodePost(row) else { continue }
      let archivedSubCount = subPostCountByParent[post.id] ?? 0
      if archivedSubCount > 0 {
        post.subPosts = subPostsByParent[post.id] ?? []
        post.subPostNum = max(post.subPostNum, archivedSubCount)
      }
      allPosts.append(post)
    }

    let mainPost = allPosts.first(where: { $0.floor == 1 })
      ?? (!summary.firstPostId.isEmpty ? allPosts.first(where: { $0.id == summary.firstPostId }) : nil)
      ?? allPosts.first
    let replies = allPosts.filter { $0.id != mainPost?.id }
    return TiebaArchivedThreadSnapshot(summary: summary, mainPost: mainPost, posts: replies)
  }

  /// 加载单楼完整离线楼中楼（含父楼 + 全部保留的已删楼中楼）。
  func loadSubPosts(threadId: String, postId: String) -> TiebaArchivedFloorSubPosts? {
    guard let summary = summary(threadId: threadId) else { return nil }
    let parentSql = """
      SELECT * FROM \(TiebaDatabaseSchema.threadArchivePostsTable)
      WHERE thread_id = ? AND post_id = ?
      LIMIT 1;
      """
    let subSql = """
      SELECT * FROM \(TiebaDatabaseSchema.threadArchiveSubPostsTable)
      WHERE thread_id = ? AND post_id = ?
      ORDER BY create_time_ms ASC, subpost_id ASC;
      """
    let floorPost = (try? db.queryFirst(
      database: databaseName,
      sql: parentSql,
      params: [["v": threadId], ["v": postId]]
    )).flatMap(Self.decodePost)

    let subRows = (try? db.query(
      database: databaseName,
      sql: subSql,
      params: [["v": threadId], ["v": postId]]
    )) ?? []
    let subPosts = subRows.compactMap(Self.decodeSubPostAsRow)
    return TiebaArchivedFloorSubPosts(summary: summary, floorPost: floorPost, subPosts: subPosts)
  }

  // MARK: - 写操作（增量合并 / 删帖标记 / 删除存档）

  /// 整帖在百度侧被删/屏蔽时的安全落盘：绝不清除任何已存档楼层与楼中楼，仅标记 is_thread_deleted = 1。
  func markThreadDeleted(threadId: String, nowMs: Double = Date().timeIntervalSince1970 * 1000) throws -> TiebaThreadArchiveSyncReport? {
    try ensureTables()
    guard let existing = summary(threadId: threadId) else { return nil }
    try db.begin(database: databaseName)
    do {
      _ = try db.run(
        database: databaseName,
        sql: """
          UPDATE \(TiebaDatabaseSchema.threadArchivesTable)
          SET is_thread_deleted = 1, updated_at_ms = ?
          WHERE thread_id = ?;
          """,
        params: [["v": nowMs], ["v": threadId]]
      )
      try db.commit(database: databaseName)
    } catch {
      try? db.rollback(database: databaseName)
      throw error
    }
    postDidChange(threadId: threadId)
    return TiebaThreadArchiveSyncReport(
      threadId: threadId,
      isNewArchive: false,
      threadDeleted: true,
      addedFloors: 0,
      updatedFloors: 0,
      newlyDeletedFloors: 0,
      totalFloors: existing.floorCount,
      totalDeletedFloors: existing.deletedFloorCount,
      addedSubPosts: 0,
      newlyDeletedSubPosts: 0,
      totalSubPosts: existing.subpostCount,
      totalDeletedSubPosts: existing.deletedSubpostCount,
      subpostSyncFailedFloors: 0
    )
  }

  /// 原子增量合并一次抓取结果：
  /// - 线上存在的楼层/楼中楼 → 插入或更新，is_deleted = 0；
  /// - 全帖抓取无错且线上消失的旧楼 → 保留整行，置 is_deleted = 1，同时将其名下未标记的楼中楼置 is_deleted = 1；
  /// - 单楼楼中楼全页抓取无错且线上消失的旧楼中楼 → 保留整行，置 is_deleted = 1；
  /// - 抓取未完成/网络失败的楼中楼仅做预览补充，绝不误标已删。
  func mergeSync(
    threadId: String,
    threadInfo: TiebaThreadInfo?,
    livePosts: [TiebaThreadPost],
    fullThreadCrawlCompleted: Bool,
    fullSubPostsByPostId: [String: [TiebaThreadPost]],
    previewSubPostsByPostId: [String: [TiebaThreadSubPost]],
    subpostSyncFailedFloors: Int,
    nowMs: Double = Date().timeIntervalSince1970 * 1000
  ) throws -> TiebaThreadArchiveSyncReport {
    try ensureTables()
    guard !threadId.isEmpty else {
      throw TiebaSQLiteError.statementFailed("missing threadId")
    }

    let existingSummary = summary(threadId: threadId)
    let isNewArchive = (existingSummary == nil)
    let archivedAtMs = existingSummary?.archivedAtMs ?? nowMs

    // 去重线上楼层（按 post.id 保留最新一份）。
    var dedupedPostsById: [String: TiebaThreadPost] = [:]
    var orderedPostIds: [String] = []
    for post in livePosts where !post.id.isEmpty {
      if dedupedPostsById[post.id] == nil {
        orderedPostIds.append(post.id)
      }
      dedupedPostsById[post.id] = post
    }
    let uniqueLivePosts = orderedPostIds.compactMap { dedupedPostsById[$0] }
    let livePostIdSet = Set(dedupedPostsById.keys)

    var addedFloors = 0
    var updatedFloors = 0
    var newlyDeletedFloors = 0
    var addedSubPosts = 0
    var newlyDeletedSubPosts = 0
    var totalFloors = 0
    var totalDeletedFloors = 0
    var totalSubPosts = 0
    var totalDeletedSubPosts = 0

    try db.begin(database: databaseName)
    do {
      // 1. 读取已有楼层与楼中楼状态，用于精准增量统计与保留。
      let existingPostRows = try db.query(
        database: databaseName,
        sql: """
          SELECT post_id, is_deleted, first_seen_at_ms, deleted_at_ms
          FROM \(TiebaDatabaseSchema.threadArchivePostsTable)
          WHERE thread_id = ?;
          """,
        params: [["v": threadId]]
      )
      var existingPosts: [String: (isDeleted: Bool, firstSeenAtMs: Double, deletedAtMs: Double)] = [:]
      for row in existingPostRows {
        guard let pid = row["post_id"] as? String, !pid.isEmpty else { continue }
        existingPosts[pid] = (
          isDeleted: Self.intValue(row["is_deleted"]) != 0,
          firstSeenAtMs: Self.doubleValue(row["first_seen_at_ms"]),
          deletedAtMs: Self.doubleValue(row["deleted_at_ms"])
        )
      }

      let existingSubRows = try db.query(
        database: databaseName,
        sql: """
          SELECT post_id, subpost_id, is_deleted, first_seen_at_ms, deleted_at_ms
          FROM \(TiebaDatabaseSchema.threadArchiveSubPostsTable)
          WHERE thread_id = ?;
          """,
        params: [["v": threadId]]
      )
      var existingSubPosts: [String: [String: (isDeleted: Bool, firstSeenAtMs: Double, deletedAtMs: Double)]] = [:]
      for row in existingSubRows {
        guard let pid = row["post_id"] as? String, !pid.isEmpty,
              let spid = row["subpost_id"] as? String, !spid.isEmpty else { continue }
        existingSubPosts[pid, default: [:]][spid] = (
          isDeleted: Self.intValue(row["is_deleted"]) != 0,
          firstSeenAtMs: Self.doubleValue(row["first_seen_at_ms"]),
          deletedAtMs: Self.doubleValue(row["deleted_at_ms"])
        )
      }

      // 2. Upsert 全部线上可见楼层。
      let upsertPostSql = """
        INSERT INTO \(TiebaDatabaseSchema.threadArchivePostsTable) (
          thread_id, post_id, floor, author_id, author_name, author_name_show,
          author_portrait, author_level, author_level_name, ip_location,
          create_time_ms, agree_num, subpost_num, content_json, plain_text,
          is_deleted, first_seen_at_ms, last_seen_at_ms, deleted_at_ms
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, 0)
        ON CONFLICT(thread_id, post_id) DO UPDATE SET
          floor = CASE WHEN excluded.floor > 0 THEN excluded.floor ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).floor END,
          author_id = CASE WHEN excluded.author_id != '' THEN excluded.author_id ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).author_id END,
          author_name = CASE WHEN excluded.author_name != '' THEN excluded.author_name ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).author_name END,
          author_name_show = CASE WHEN excluded.author_name_show != '' THEN excluded.author_name_show ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).author_name_show END,
          author_portrait = CASE WHEN excluded.author_portrait != '' THEN excluded.author_portrait ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).author_portrait END,
          author_level = CASE WHEN excluded.author_level > 0 THEN excluded.author_level ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).author_level END,
          author_level_name = CASE WHEN excluded.author_level_name != '' THEN excluded.author_level_name ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).author_level_name END,
          ip_location = CASE WHEN excluded.ip_location != '' THEN excluded.ip_location ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).ip_location END,
          create_time_ms = CASE WHEN excluded.create_time_ms > 0 THEN excluded.create_time_ms ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).create_time_ms END,
          agree_num = excluded.agree_num,
          subpost_num = MAX(excluded.subpost_num, \(TiebaDatabaseSchema.threadArchivePostsTable).subpost_num),
          content_json = CASE WHEN excluded.content_json != '[]' THEN excluded.content_json ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).content_json END,
          plain_text = CASE WHEN excluded.plain_text != '' THEN excluded.plain_text ELSE \(TiebaDatabaseSchema.threadArchivePostsTable).plain_text END,
          is_deleted = 0,
          last_seen_at_ms = excluded.last_seen_at_ms,
          deleted_at_ms = 0;
        """

      for post in uniqueLivePosts {
        let prev = existingPosts[post.id]
        if prev == nil {
          addedFloors += 1
        } else {
          updatedFloors += 1
        }
        let firstSeen = (prev?.firstSeenAtMs ?? 0) > 0 ? prev!.firstSeenAtMs : nowMs
        let contentJson = Self.encodeContent(post.content)
        _ = try db.run(
          database: databaseName,
          sql: upsertPostSql,
          params: [
            ["v": threadId],
            ["v": post.id],
            ["v": post.floor],
            ["v": post.authorId],
            ["v": post.authorName],
            ["v": post.authorNameShow],
            ["v": post.authorPortrait],
            ["v": post.authorLevel],
            ["v": post.authorLevelName],
            ["v": post.ipLocation],
            ["v": post.createTimeMs],
            ["v": post.agreeNum],
            ["v": max(post.subPostNum, post.subPosts.count)],
            ["v": contentJson],
            ["v": post.plainText],
            ["v": firstSeen],
            ["v": nowMs],
          ]
        )
      }

      // 3. 若整帖全量抓取无错，把线上消失的旧楼标记 is_deleted = 1 并保留原样（绝不删除）。
      if fullThreadCrawlCompleted {
        let markPostDeletedSql = """
          UPDATE \(TiebaDatabaseSchema.threadArchivePostsTable)
          SET is_deleted = 1,
              deleted_at_ms = CASE WHEN deleted_at_ms > 0 THEN deleted_at_ms ELSE ? END
          WHERE thread_id = ? AND post_id = ?;
          """
        let markSubDeletedSql = """
          UPDATE \(TiebaDatabaseSchema.threadArchiveSubPostsTable)
          SET is_deleted = 1,
              deleted_at_ms = CASE WHEN deleted_at_ms > 0 THEN deleted_at_ms ELSE ? END
          WHERE thread_id = ? AND post_id = ? AND subpost_id = ?;
          """
        for (pid, state) in existingPosts where !livePostIdSet.contains(pid) {
          if !state.isDeleted {
            newlyDeletedFloors += 1
            _ = try db.run(
              database: databaseName,
              sql: markPostDeletedSql,
              params: [["v": nowMs], ["v": threadId], ["v": pid]]
            )
          }
          if let children = existingSubPosts[pid] {
            for (spid, childState) in children where !childState.isDeleted {
              newlyDeletedSubPosts += 1
              _ = try db.run(
                database: databaseName,
                sql: markSubDeletedSql,
                params: [["v": nowMs], ["v": threadId], ["v": pid], ["v": spid]]
              )
            }
          }
        }
      }

      // 4. Upsert 楼中楼（全量抓取完成的楼层同步检测已删除楼中楼；仅预览的楼层只增不删）。
      let upsertSubSql = """
        INSERT INTO \(TiebaDatabaseSchema.threadArchiveSubPostsTable) (
          thread_id, post_id, subpost_id, author_id, author_name, author_name_show,
          author_portrait, author_level, author_level_name, create_time_ms,
          agree_num, content_json, plain_text,
          is_deleted, first_seen_at_ms, last_seen_at_ms, deleted_at_ms
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, 0)
        ON CONFLICT(thread_id, post_id, subpost_id) DO UPDATE SET
          author_id = CASE WHEN excluded.author_id != '' THEN excluded.author_id ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).author_id END,
          author_name = CASE WHEN excluded.author_name != '' THEN excluded.author_name ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).author_name END,
          author_name_show = CASE WHEN excluded.author_name_show != '' THEN excluded.author_name_show ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).author_name_show END,
          author_portrait = CASE WHEN excluded.author_portrait != '' THEN excluded.author_portrait ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).author_portrait END,
          author_level = CASE WHEN excluded.author_level > 0 THEN excluded.author_level ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).author_level END,
          author_level_name = CASE WHEN excluded.author_level_name != '' THEN excluded.author_level_name ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).author_level_name END,
          create_time_ms = CASE WHEN excluded.create_time_ms > 0 THEN excluded.create_time_ms ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).create_time_ms END,
          agree_num = MAX(excluded.agree_num, \(TiebaDatabaseSchema.threadArchiveSubPostsTable).agree_num),
          content_json = CASE WHEN excluded.content_json != '[]' THEN excluded.content_json ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).content_json END,
          plain_text = CASE WHEN excluded.plain_text != '' THEN excluded.plain_text ELSE \(TiebaDatabaseSchema.threadArchiveSubPostsTable).plain_text END,
          is_deleted = 0,
          last_seen_at_ms = excluded.last_seen_at_ms,
          deleted_at_ms = 0;
        """

      let markSingleSubDeletedSql = """
        UPDATE \(TiebaDatabaseSchema.threadArchiveSubPostsTable)
        SET is_deleted = 1,
            deleted_at_ms = CASE WHEN deleted_at_ms > 0 THEN deleted_at_ms ELSE ? END
        WHERE thread_id = ? AND post_id = ? AND subpost_id = ?;
        """

      for (postId, liveSubPosts) in fullSubPostsByPostId where !postId.isEmpty {
        var seenSubIds = Set<String>()
        let existingChildren = existingSubPosts[postId] ?? [:]
        for sub in liveSubPosts where !sub.id.isEmpty {
          guard seenSubIds.insert(sub.id).inserted else { continue }
          let prev = existingChildren[sub.id]
          if prev == nil { addedSubPosts += 1 }
          let firstSeen = (prev?.firstSeenAtMs ?? 0) > 0 ? prev!.firstSeenAtMs : nowMs
          let contentJson = Self.encodeContent(sub.content)
          _ = try db.run(
            database: databaseName,
            sql: upsertSubSql,
            params: [
              ["v": threadId],
              ["v": postId],
              ["v": sub.id],
              ["v": sub.authorId],
              ["v": sub.authorName],
              ["v": sub.authorNameShow],
              ["v": sub.authorPortrait],
              ["v": sub.authorLevel],
              ["v": sub.authorLevelName],
              ["v": sub.createTimeMs],
              ["v": sub.agreeNum],
              ["v": contentJson],
              ["v": sub.plainText],
              ["v": firstSeen],
              ["v": nowMs],
            ]
          )
        }
        // 该楼已全量拉完楼中楼：消失的旧楼中楼标为已删除并保留。
        for (spid, state) in existingChildren where !seenSubIds.contains(spid) {
          if !state.isDeleted {
            newlyDeletedSubPosts += 1
            _ = try db.run(
              database: databaseName,
              sql: markSingleSubDeletedSql,
              params: [["v": nowMs], ["v": threadId], ["v": postId], ["v": spid]]
            )
          }
        }
      }

      // 预览兜底：若某些楼层 pbFloor 拉取失败，仍把 pbPage 自带的预览楼中楼先入库（不标已删）。
      for (postId, previews) in previewSubPostsByPostId where !postId.isEmpty && fullSubPostsByPostId[postId] == nil {
        let existingChildren = existingSubPosts[postId] ?? [:]
        var seenPreviewIds = Set<String>()
        for sub in previews where !sub.id.isEmpty {
          guard seenPreviewIds.insert(sub.id).inserted else { continue }
          let prev = existingChildren[sub.id]
          if prev == nil { addedSubPosts += 1 }
          let firstSeen = (prev?.firstSeenAtMs ?? 0) > 0 ? prev!.firstSeenAtMs : nowMs
          let contentJson = Self.encodeContent(sub.content)
          let plain = TiebaThreadPost(content: sub.content).plainText
          _ = try db.run(
            database: databaseName,
            sql: upsertSubSql,
            params: [
              ["v": threadId],
              ["v": postId],
              ["v": sub.id],
              ["v": sub.authorId],
              ["v": sub.authorName],
              ["v": sub.authorNameShow],
              ["v": sub.authorPortrait],
              ["v": sub.authorLevel],
              ["v": ""],
              ["v": sub.createTimeMs],
              ["v": 0],
              ["v": contentJson],
              ["v": plain],
              ["v": firstSeen],
              ["v": nowMs],
            ]
          )
        }
      }

      // 5. 同步回写每层的归档楼中楼总数（保证即便全删也能在列表点进楼中楼查看）。
      _ = try db.run(
        database: databaseName,
        sql: """
          UPDATE \(TiebaDatabaseSchema.threadArchivePostsTable)
          SET subpost_num = MAX(
            subpost_num,
            (SELECT COUNT(*) FROM \(TiebaDatabaseSchema.threadArchiveSubPostsTable) s
             WHERE s.thread_id = \(TiebaDatabaseSchema.threadArchivePostsTable).thread_id
               AND s.post_id = \(TiebaDatabaseSchema.threadArchivePostsTable).post_id)
          )
          WHERE thread_id = ?;
          """,
        params: [["v": threadId]]
      )

      // 6. 统计该帖权威汇总计数。
      if let postAgg = try db.queryFirst(
        database: databaseName,
        sql: """
          SELECT COUNT(*) AS total_cnt,
                 SUM(CASE WHEN is_deleted = 1 THEN 1 ELSE 0 END) AS del_cnt
          FROM \(TiebaDatabaseSchema.threadArchivePostsTable)
          WHERE thread_id = ?;
          """,
        params: [["v": threadId]]
      ) {
        totalFloors = Self.intValue(postAgg["total_cnt"])
        totalDeletedFloors = Self.intValue(postAgg["del_cnt"])
      }
      if let subAgg = try db.queryFirst(
        database: databaseName,
        sql: """
          SELECT COUNT(*) AS total_cnt,
                 SUM(CASE WHEN is_deleted = 1 THEN 1 ELSE 0 END) AS del_cnt
          FROM \(TiebaDatabaseSchema.threadArchiveSubPostsTable)
          WHERE thread_id = ?;
          """,
        params: [["v": threadId]]
      ) {
        totalSubPosts = Self.intValue(subAgg["total_cnt"])
        totalDeletedSubPosts = Self.intValue(subAgg["del_cnt"])
      }

      // 7. Upsert thread_archives 主表。
      let opPost = uniqueLivePosts.first(where: { $0.floor == 1 }) ?? uniqueLivePosts.first
      let mergedTitle = Self.pickNonEmpty(threadInfo?.title, existingSummary?.title, opPost?.plainText)
      let mergedForumId = Self.pickNonEmpty(threadInfo?.forumId, existingSummary?.forumId)
      let mergedForumName = Self.pickNonEmpty(threadInfo?.forumName, existingSummary?.forumName)
      let mergedForumAvatar = Self.pickNonEmpty(threadInfo?.forumAvatar, existingSummary?.forumAvatar)
      let mergedAuthorId = Self.pickNonEmpty(threadInfo?.authorId, opPost?.authorId, existingSummary?.authorId)
      let mergedAuthorName = Self.pickNonEmpty(threadInfo?.authorName, opPost?.authorName, existingSummary?.authorName)
      let mergedAuthorNameShow = Self.pickNonEmpty(
        threadInfo?.authorNameShow,
        opPost?.authorNameShow,
        existingSummary?.authorNameShow,
        mergedAuthorName
      )
      let mergedAuthorPortrait = Self.pickNonEmpty(
        threadInfo?.authorPortrait,
        opPost?.authorPortrait,
        existingSummary?.authorPortrait
      )
      let mergedAuthorLevel = (threadInfo?.authorLevel ?? 0) > 0
        ? (threadInfo?.authorLevel ?? 0)
        : ((opPost?.authorLevel ?? 0) > 0 ? (opPost?.authorLevel ?? 0) : (existingSummary?.authorLevel ?? 0))
      let mergedAuthorIp = Self.pickNonEmpty(threadInfo?.authorIp, opPost?.ipLocation, existingSummary?.authorIp)
      let candidateFirstPostId = (opPost?.floor == 1) ? opPost?.id : threadInfo?.firstPostId
      let mergedFirstPostId = Self.pickNonEmpty(candidateFirstPostId, existingSummary?.firstPostId)
      let mergedReplyNum = max(threadInfo?.replyNum ?? 0, max(existingSummary?.replyNum ?? 0, max(0, totalFloors - 1)))
      let mergedViewNum = max(threadInfo?.viewNum ?? 0, existingSummary?.viewNum ?? 0)
      let mergedZanNum = max(threadInfo?.zanNum ?? 0, existingSummary?.zanNum ?? 0)
      let mergedCreateTimeMs = (threadInfo?.createTimeMs ?? 0) > 0
        ? (threadInfo?.createTimeMs ?? 0)
        : ((opPost?.createTimeMs ?? 0) > 0 ? (opPost?.createTimeMs ?? 0) : (existingSummary?.createTimeMs ?? 0))
      let mergedPoll = threadInfo?.poll ?? existingSummary?.poll
      let pollJson = mergedPoll.map(Self.encodePoll) ?? ""

      let upsertArchiveSql = """
        INSERT INTO \(TiebaDatabaseSchema.threadArchivesTable) (
          thread_id, title, forum_id, forum_name, forum_avatar,
          author_id, author_name, author_name_show, author_portrait, author_level, author_ip,
          first_post_id, reply_num, view_num, zan_num, create_time_ms, poll_json,
          archived_at_ms, updated_at_ms,
          floor_count, deleted_floor_count, subpost_count, deleted_subpost_count,
          is_thread_deleted
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
        ON CONFLICT(thread_id) DO UPDATE SET
          title = excluded.title,
          forum_id = excluded.forum_id,
          forum_name = excluded.forum_name,
          forum_avatar = excluded.forum_avatar,
          author_id = excluded.author_id,
          author_name = excluded.author_name,
          author_name_show = excluded.author_name_show,
          author_portrait = excluded.author_portrait,
          author_level = excluded.author_level,
          author_ip = excluded.author_ip,
          first_post_id = excluded.first_post_id,
          reply_num = excluded.reply_num,
          view_num = excluded.view_num,
          zan_num = excluded.zan_num,
          create_time_ms = excluded.create_time_ms,
          poll_json = excluded.poll_json,
          updated_at_ms = excluded.updated_at_ms,
          floor_count = excluded.floor_count,
          deleted_floor_count = excluded.deleted_floor_count,
          subpost_count = excluded.subpost_count,
          deleted_subpost_count = excluded.deleted_subpost_count,
          is_thread_deleted = 0;
        """

      _ = try db.run(
        database: databaseName,
        sql: upsertArchiveSql,
        params: [
          ["v": threadId],
          ["v": mergedTitle],
          ["v": mergedForumId],
          ["v": mergedForumName],
          ["v": mergedForumAvatar],
          ["v": mergedAuthorId],
          ["v": mergedAuthorName],
          ["v": mergedAuthorNameShow],
          ["v": mergedAuthorPortrait],
          ["v": mergedAuthorLevel],
          ["v": mergedAuthorIp],
          ["v": mergedFirstPostId],
          ["v": mergedReplyNum],
          ["v": mergedViewNum],
          ["v": mergedZanNum],
          ["v": mergedCreateTimeMs],
          ["v": pollJson],
          ["v": archivedAtMs],
          ["v": nowMs],
          ["v": totalFloors],
          ["v": totalDeletedFloors],
          ["v": totalSubPosts],
          ["v": totalDeletedSubPosts],
        ]
      )

      try db.commit(database: databaseName)
    } catch {
      try? db.rollback(database: databaseName)
      throw error
    }

    postDidChange(threadId: threadId)
    return TiebaThreadArchiveSyncReport(
      threadId: threadId,
      isNewArchive: isNewArchive,
      threadDeleted: false,
      addedFloors: addedFloors,
      updatedFloors: updatedFloors,
      newlyDeletedFloors: newlyDeletedFloors,
      totalFloors: totalFloors,
      totalDeletedFloors: totalDeletedFloors,
      addedSubPosts: addedSubPosts,
      newlyDeletedSubPosts: newlyDeletedSubPosts,
      totalSubPosts: totalSubPosts,
      totalDeletedSubPosts: totalDeletedSubPosts,
      subpostSyncFailedFloors: subpostSyncFailedFloors
    )
  }

  func deleteArchive(threadId: String) throws {
    guard !threadId.isEmpty else { return }
    try db.begin(database: databaseName)
    do {
      _ = try db.run(
        database: databaseName,
        sql: "DELETE FROM \(TiebaDatabaseSchema.threadArchiveSubPostsTable) WHERE thread_id = ?;",
        params: [["v": threadId]]
      )
      _ = try db.run(
        database: databaseName,
        sql: "DELETE FROM \(TiebaDatabaseSchema.threadArchivePostsTable) WHERE thread_id = ?;",
        params: [["v": threadId]]
      )
      _ = try db.run(
        database: databaseName,
        sql: "DELETE FROM \(TiebaDatabaseSchema.threadArchivesTable) WHERE thread_id = ?;",
        params: [["v": threadId]]
      )
      try db.commit(database: databaseName)
    } catch {
      try? db.rollback(database: databaseName)
      throw error
    }
    postDidChange(threadId: threadId)
  }

  func clearAll() throws {
    try db.begin(database: databaseName)
    do {
      try db.exec(
        database: databaseName,
        sql: """
          DELETE FROM \(TiebaDatabaseSchema.threadArchiveSubPostsTable);
          DELETE FROM \(TiebaDatabaseSchema.threadArchivePostsTable);
          DELETE FROM \(TiebaDatabaseSchema.threadArchivesTable);
          """
      )
      try db.commit(database: databaseName)
    } catch {
      try? db.rollback(database: databaseName)
      throw error
    }
    postDidChange(threadId: nil)
  }

  // MARK: - 通知与编解码

  private func postDidChange(threadId: String?) {
    DispatchQueue.main.async {
      var userInfo: [AnyHashable: Any] = [:]
      if let threadId { userInfo["threadId"] = threadId }
      NotificationCenter.default.post(name: Self.didChangeNotification, object: nil, userInfo: userInfo)
    }
  }

  private static func encodeContent(_ segments: [TiebaThreadContentSegment]) -> String {
    guard let data = try? JSONEncoder().encode(segments),
          let json = String(data: data, encoding: .utf8) else {
      return "[]"
    }
    return json
  }

  private static func decodeContent(_ json: String) -> [TiebaThreadContentSegment] {
    guard !json.isEmpty,
          let data = json.data(using: .utf8),
          let decoded = try? JSONDecoder().decode([TiebaThreadContentSegment].self, from: data) else {
      return []
    }
    return decoded
  }

  private static func encodePoll(_ poll: TiebaThreadPoll) -> String {
    guard let data = try? JSONEncoder().encode(poll),
          let json = String(data: data, encoding: .utf8) else {
      return ""
    }
    return json
  }

  private static func decodePoll(_ json: String) -> TiebaThreadPoll? {
    guard !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(TiebaThreadPoll.self, from: data)
  }

  private static func decodeSummary(_ row: [String: Any]) -> TiebaArchivedThreadSummary? {
    guard let threadId = row["thread_id"] as? String, !threadId.isEmpty else { return nil }
    return TiebaArchivedThreadSummary(
      threadId: threadId,
      title: stringValue(row["title"]),
      forumId: stringValue(row["forum_id"]),
      forumName: stringValue(row["forum_name"]),
      forumAvatar: stringValue(row["forum_avatar"]),
      authorId: stringValue(row["author_id"]),
      authorName: stringValue(row["author_name"]),
      authorNameShow: stringValue(row["author_name_show"]),
      authorPortrait: stringValue(row["author_portrait"]),
      authorLevel: intValue(row["author_level"]),
      authorIp: stringValue(row["author_ip"]),
      firstPostId: stringValue(row["first_post_id"]),
      replyNum: intValue(row["reply_num"]),
      viewNum: intValue(row["view_num"]),
      zanNum: intValue(row["zan_num"]),
      createTimeMs: doubleValue(row["create_time_ms"]),
      poll: decodePoll(stringValue(row["poll_json"])),
      archivedAtMs: doubleValue(row["archived_at_ms"]),
      updatedAtMs: doubleValue(row["updated_at_ms"]),
      floorCount: intValue(row["floor_count"]),
      deletedFloorCount: intValue(row["deleted_floor_count"]),
      subpostCount: intValue(row["subpost_count"]),
      deletedSubpostCount: intValue(row["deleted_subpost_count"]),
      isThreadDeleted: intValue(row["is_thread_deleted"]) != 0
    )
  }

  private static func decodePost(_ row: [String: Any]) -> TiebaThreadPost? {
    guard let postId = row["post_id"] as? String, !postId.isEmpty else { return nil }
    var post = TiebaThreadPost()
    post.id = postId
    post.floor = intValue(row["floor"])
    post.authorId = stringValue(row["author_id"])
    post.authorName = stringValue(row["author_name"])
    post.authorNameShow = stringValue(row["author_name_show"])
    post.authorPortrait = stringValue(row["author_portrait"])
    post.authorLevel = intValue(row["author_level"])
    post.authorLevelName = stringValue(row["author_level_name"])
    post.ipLocation = stringValue(row["ip_location"])
    post.createTimeMs = doubleValue(row["create_time_ms"])
    post.agreeNum = intValue(row["agree_num"])
    post.subPostNum = intValue(row["subpost_num"])
    post.content = decodeContent(stringValue(row["content_json"]))
    post.isArchivedDeleted = intValue(row["is_deleted"]) != 0
    return post
  }

  private static func decodeSubPostPreview(_ row: [String: Any]) -> TiebaThreadSubPost? {
    guard let subId = row["subpost_id"] as? String, !subId.isEmpty else { return nil }
    return TiebaThreadSubPost(
      id: subId,
      authorId: stringValue(row["author_id"]),
      authorName: stringValue(row["author_name"]),
      authorNameShow: stringValue(row["author_name_show"]),
      authorPortrait: stringValue(row["author_portrait"]),
      authorLevel: intValue(row["author_level"]),
      content: decodeContent(stringValue(row["content_json"])),
      createTimeMs: doubleValue(row["create_time_ms"]),
      isArchivedDeleted: intValue(row["is_deleted"]) != 0
    )
  }

  private static func decodeSubPostAsRow(_ row: [String: Any]) -> TiebaThreadPost? {
    guard let subId = row["subpost_id"] as? String, !subId.isEmpty else { return nil }
    var post = TiebaThreadPost()
    post.id = subId
    post.authorId = stringValue(row["author_id"])
    post.authorName = stringValue(row["author_name"])
    post.authorNameShow = stringValue(row["author_name_show"])
    post.authorPortrait = stringValue(row["author_portrait"])
    post.authorLevel = intValue(row["author_level"])
    post.authorLevelName = stringValue(row["author_level_name"])
    post.createTimeMs = doubleValue(row["create_time_ms"])
    post.agreeNum = intValue(row["agree_num"])
    post.content = decodeContent(stringValue(row["content_json"]))
    post.isArchivedDeleted = intValue(row["is_deleted"]) != 0
    return post
  }

  private static func stringValue(_ raw: Any?) -> String {
    raw as? String ?? ""
  }

  private static func doubleValue(_ raw: Any?) -> Double {
    if let value = raw as? Double { return value }
    if let value = raw as? Int { return Double(value) }
    if let value = raw as? Int64 { return Double(value) }
    if let value = raw as? NSNumber { return value.doubleValue }
    return 0
  }

  private static func intValue(_ raw: Any?) -> Int {
    Int(doubleValue(raw))
  }

  private static func pickNonEmpty(_ candidates: String?...) -> String {
    for candidate in candidates {
      if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
        return value
      }
    }
    return ""
  }
}
