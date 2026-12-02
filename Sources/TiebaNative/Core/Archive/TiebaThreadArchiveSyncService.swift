// 贴子存档抓取与增量同步服务：
// - 按正序完整抓取主贴及所有楼层（preferCache: false，拿最新线上态）；
// - 同步抓取全部含楼中楼的楼层 + 历史已存楼中楼的楼层（即使线上被删光也要核查），
//   限流并发 3 路拉取 pbFloor 全部页；
// - 整帖被删时自动保留原本地存档并标 is_thread_deleted = 1；
// - 单楼/楼中楼网络抖动自动重试，失败绝不误标已删除；
// - 同帖并发请求单飞去重，向所有监听页实时回传进度。
import Foundation

@MainActor
final class TiebaThreadArchiveSyncService {
  static let shared = TiebaThreadArchiveSyncService()

  private nonisolated static let maxThreadPages = 300
  private nonisolated static let maxSubPostPages = 100
  private nonisolated static let subPostConcurrency = 3

  private let store: TiebaThreadArchiveStore
  private var activeTasks: [String: Task<TiebaThreadArchiveSyncReport, Error>] = [:]
  private var progressObservers: [String: [UUID: (TiebaThreadArchiveProgress) -> Void]] = [:]
  private var lastProgress: [String: TiebaThreadArchiveProgress] = [:]

  init(store: TiebaThreadArchiveStore = .shared) {
    self.store = store
  }

  func isSyncing(threadId: String) -> Bool {
    activeTasks[threadId] != nil
  }

  var isSyncingAny: Bool {
    !activeTasks.isEmpty
  }

  func currentProgress(threadId: String) -> TiebaThreadArchiveProgress? {
    lastProgress[threadId]
  }

  func cancel(threadId: String) {
    activeTasks[threadId]?.cancel()
  }

  /// 存档或增量更新指定帖子（同一 threadId 若已在同步中则复用同一个在飞任务）。
  @discardableResult
  func syncThread(
    threadId: String,
    fallbackInfo: TiebaThreadInfo? = nil,
    onProgress: ((TiebaThreadArchiveProgress) -> Void)? = nil
  ) async throws -> TiebaThreadArchiveSyncReport {
    guard !threadId.isEmpty else {
      throw TiebaForumAPIError.invalidURL
    }
    let observerId = UUID()
    if let onProgress {
      progressObservers[threadId, default: [:]][observerId] = onProgress
      if let current = lastProgress[threadId] {
        onProgress(current)
      }
    }
    defer {
      progressObservers[threadId]?[observerId] = nil
      if progressObservers[threadId]?.isEmpty == true {
        progressObservers.removeValue(forKey: threadId)
      }
    }

    if let existing = activeTasks[threadId] {
      return try await existing.value
    }

    let store = self.store
    let task = Task<TiebaThreadArchiveSyncReport, Error> { [weak self] in
      try await Self.performSync(
        threadId: threadId,
        fallbackInfo: fallbackInfo,
        store: store,
        reportProgress: { progress in
          await MainActor.run {
            self?.publishProgress(progress)
          }
        }
      )
    }
    activeTasks[threadId] = task
    defer {
      if activeTasks[threadId] == task {
        activeTasks.removeValue(forKey: threadId)
        lastProgress.removeValue(forKey: threadId)
      }
    }
    return try await task.value
  }

  private func publishProgress(_ progress: TiebaThreadArchiveProgress) {
    lastProgress[progress.threadId] = progress
    if let listeners = progressObservers[progress.threadId] {
      for callback in listeners.values {
        callback(progress)
      }
    }
  }

  // MARK: - 核心抓取与落盘流程

  private enum SubPostFetchOutcome: Sendable {
    case full(postId: String, subPosts: [TiebaThreadPost])
    case failed(postId: String)
  }

  private nonisolated static func performSync(
    threadId: String,
    fallbackInfo: TiebaThreadInfo?,
    store: TiebaThreadArchiveStore,
    reportProgress: @escaping @Sendable (TiebaThreadArchiveProgress) async -> Void
  ) async throws -> TiebaThreadArchiveSyncReport {
    try Task.checkCancellation()

    let alreadyArchived = await Task.detached(priority: .userInitiated) {
      store.isArchived(threadId: threadId)
    }.value

    // 1. 顺序抓取全帖所有页（正序、非只看楼主、绕过缓存拿线上实时状态）。
    var mergedThreadInfo = fallbackInfo
    var livePostsById: [String: TiebaThreadPost] = [:]
    var orderedPostIds: [String] = []
    var page = 1
    var totalPages = 0
    var fullThreadCrawlCompleted = false

    while page <= maxThreadPages {
      try Task.checkCancellation()
      await reportProgress(TiebaThreadArchiveProgress(
        threadId: threadId,
        stage: .fetchingPages,
        completed: page,
        total: totalPages
      ))

      let pageResult: TiebaThreadPage
      do {
        pageResult = try await fetchThreadPageWithRetry(threadId: threadId, page: page)
      } catch {
        // 第 1 页明确报百度「帖子已删除/不存在」且本地已有存档：完整保留旧存档，仅打删帖标。
        if page == 1, alreadyArchived, isBaiduDeletedError(error) {
          let report = try await Task.detached(priority: .userInitiated) {
            try store.markThreadDeleted(threadId: threadId)
          }.value
          if let report { return report }
        }
        throw error
      }

      if let fetchedInfo = pageResult.thread {
        mergedThreadInfo = mergeThreadInfo(primary: fetchedInfo, fallback: mergedThreadInfo)
      }

      var addedOnPage = 0
      for post in pageResult.posts where !post.id.isEmpty {
        if livePostsById[post.id] == nil {
          orderedPostIds.append(post.id)
          addedOnPage += 1
        }
        livePostsById[post.id] = post
      }

      if pageResult.total > totalPages {
        totalPages = pageResult.total
      }

      await reportProgress(TiebaThreadArchiveProgress(
        threadId: threadId,
        stage: .fetchingPages,
        completed: page,
        total: max(totalPages, page)
      ))

      if !pageResult.hasMore {
        fullThreadCrawlCompleted = true
        break
      }
      if page > 1, addedOnPage == 0, pageResult.total == 0 || page >= pageResult.total {
        fullThreadCrawlCompleted = true
        break
      }
      page += 1
    }

    let livePosts = orderedPostIds.compactMap { livePostsById[$0] }
    guard !livePosts.isEmpty else {
      if alreadyArchived {
        let deletedReport = try await Task.detached(priority: .userInitiated) {
          try store.markThreadDeleted(threadId: threadId)
        }.value
        if let deletedReport {
          return deletedReport
        }
      }
      throw TiebaForumAPIError.invalidResponse
    }

    // 2. 筛选需要同步楼中楼的楼层：线上有楼中楼 OR 本地曾归档过该楼的楼中楼。
    let existingSubParents = await Task.detached(priority: .userInitiated) {
      store.existingSubPostParentIds(threadId: threadId)
    }.value

    let forumId = mergedThreadInfo?.forumId ?? ""
    let subPostTargets = livePosts.filter { post in
      post.subPostNum > 0 || !post.subPosts.isEmpty || existingSubParents.contains(post.id)
    }

    var fullSubPostsByPostId: [String: [TiebaThreadPost]] = [:]
    var previewSubPostsByPostId: [String: [TiebaThreadSubPost]] = [:]
    var subpostSyncFailedFloors = 0

    for post in livePosts where !post.subPosts.isEmpty {
      previewSubPostsByPostId[post.id] = post.subPosts
    }

    if !subPostTargets.isEmpty {
      let totalTargets = subPostTargets.count
      var completedTargets = 0
      await reportProgress(TiebaThreadArchiveProgress(
        threadId: threadId,
        stage: .fetchingSubPosts,
        completed: 0,
        total: totalTargets
      ))

      try await withThrowingTaskGroup(of: SubPostFetchOutcome.self) { group in
        var nextIndex = 0

        func enqueueNext() {
          guard nextIndex < totalTargets else { return }
          let targetPost = subPostTargets[nextIndex]
          nextIndex += 1
          group.addTask {
            try await Self.fetchAllSubPosts(
              threadId: threadId,
              postId: targetPost.id,
              forumId: forumId
            )
          }
        }

        for _ in 0..<min(subPostConcurrency, totalTargets) {
          enqueueNext()
        }

        while let outcome = try await group.next() {
          try Task.checkCancellation()
          switch outcome {
          case .full(let postId, let subPosts):
            fullSubPostsByPostId[postId] = subPosts
          case .failed:
            subpostSyncFailedFloors += 1
          }
          completedTargets += 1
          await reportProgress(TiebaThreadArchiveProgress(
            threadId: threadId,
            stage: .fetchingSubPosts,
            completed: completedTargets,
            total: totalTargets
          ))
          enqueueNext()
        }
      }
    }

    // 3. 事务合并写入本地 SQLite（被删除楼层与楼中楼全部保留）。
    try Task.checkCancellation()
    await reportProgress(TiebaThreadArchiveProgress(
      threadId: threadId,
      stage: .saving,
      completed: 1,
      total: 1
    ))

    let finalThreadInfo = mergedThreadInfo
    let finalFullSubPosts = fullSubPostsByPostId
    let finalPreviewSubPosts = previewSubPostsByPostId
    let finalFailedCount = subpostSyncFailedFloors
    let finalFullCrawl = fullThreadCrawlCompleted

    return try await Task.detached(priority: .userInitiated) {
      try store.mergeSync(
        threadId: threadId,
        threadInfo: finalThreadInfo,
        livePosts: livePosts,
        fullThreadCrawlCompleted: finalFullCrawl,
        fullSubPostsByPostId: finalFullSubPosts,
        previewSubPostsByPostId: finalPreviewSubPosts,
        subpostSyncFailedFloors: finalFailedCount
      )
    }.value
  }

  private nonisolated static func fetchThreadPageWithRetry(
    threadId: String,
    page: Int
  ) async throws -> TiebaThreadPage {
    var lastError: Error?
    for attempt in 0..<3 {
      try Task.checkCancellation()
      do {
        return try await TiebaThreadAPI.page(
          threadId: threadId,
          page: page,
          postId: nil,
          seeLz: false,
          sort: .asc,
          preferCache: false
        )
      } catch {
        lastError = error
        if isBaiduDeletedError(error) || error is CancellationError {
          throw error
        }
        if attempt < 2 {
          try await Task.sleep(nanoseconds: UInt64(350 * (attempt + 1)) * 1_000_000)
        }
      }
    }
    throw lastError ?? TiebaForumAPIError.invalidResponse
  }

  private nonisolated static func fetchAllSubPosts(
    threadId: String,
    postId: String,
    forumId: String
  ) async throws -> SubPostFetchOutcome {
    var allSubPosts: [TiebaThreadPost] = []
    var seenIds = Set<String>()
    var page = 1

    while page <= maxSubPostPages {
      try Task.checkCancellation()
      let floorPage: TiebaThreadFloorPage
      do {
        floorPage = try await fetchFloorPageWithRetry(
          threadId: threadId,
          postId: postId,
          forumId: forumId,
          page: page
        )
      } catch {
        if error is CancellationError { throw error }
        if page == 1, isBaiduDeletedError(error) {
          // 该楼或其楼中楼已被百度删除：按空集合回写，让本地既有楼中楼标为已删除并保留。
          return .full(postId: postId, subPosts: [])
        }
        return .failed(postId: postId)
      }

      var addedOnPage = 0
      for sub in floorPage.subPosts where !sub.id.isEmpty {
        if seenIds.insert(sub.id).inserted {
          allSubPosts.append(sub)
          addedOnPage += 1
        }
      }

      if !floorPage.hasMore {
        return .full(postId: postId, subPosts: allSubPosts)
      }
      if page > 1, addedOnPage == 0 {
        return .full(postId: postId, subPosts: allSubPosts)
      }
      page += 1
    }

    // 触及页数上限时不标已删除，防止超大楼中楼误判尾部已删。
    return .failed(postId: postId)
  }

  private nonisolated static func fetchFloorPageWithRetry(
    threadId: String,
    postId: String,
    forumId: String,
    page: Int
  ) async throws -> TiebaThreadFloorPage {
    var lastError: Error?
    for attempt in 0..<2 {
      try Task.checkCancellation()
      do {
        return try await TiebaThreadAPI.floor(
          threadId: threadId,
          postId: postId,
          forumId: forumId,
          page: page
        )
      } catch {
        lastError = error
        if isBaiduDeletedError(error) || error is CancellationError {
          throw error
        }
        if attempt == 0 {
          try await Task.sleep(nanoseconds: 300_000_000)
        }
      }
    }
    throw lastError ?? TiebaForumAPIError.invalidResponse
  }

  private nonisolated static func mergeThreadInfo(
    primary: TiebaThreadInfo,
    fallback: TiebaThreadInfo?
  ) -> TiebaThreadInfo {
    guard let fallback else { return primary }
    var merged = primary
    if merged.id.isEmpty { merged.id = fallback.id }
    if merged.title.isEmpty { merged.title = fallback.title }
    if merged.forumId.isEmpty { merged.forumId = fallback.forumId }
    if merged.forumName.isEmpty { merged.forumName = fallback.forumName }
    if merged.forumAvatar.isEmpty { merged.forumAvatar = fallback.forumAvatar }
    if merged.authorId.isEmpty { merged.authorId = fallback.authorId }
    if merged.authorName.isEmpty { merged.authorName = fallback.authorName }
    if merged.authorNameShow.isEmpty { merged.authorNameShow = fallback.authorNameShow }
    if merged.authorPortrait.isEmpty { merged.authorPortrait = fallback.authorPortrait }
    if merged.authorLevel == 0 { merged.authorLevel = fallback.authorLevel }
    if merged.authorIp.isEmpty { merged.authorIp = fallback.authorIp }
    if merged.firstPostId.isEmpty { merged.firstPostId = fallback.firstPostId }
    if merged.createTimeMs == 0 { merged.createTimeMs = fallback.createTimeMs }
    if merged.poll == nil { merged.poll = fallback.poll }
    return merged
  }

  /// 识别百度明确返回的「帖子/楼层已删除或不存在」业务错误（与超时/断网严格区分）。
  private nonisolated static func isBaiduDeletedError(_ error: Error) -> Bool {
    guard let vmError = error as? TiebaViewModelError else { return false }
    let code = Int(vmError.code)
    let knownDeletedCodes: Set<Int> = [4, 404, 110001, 220034, 1989004, 200001, 230001]
    if knownDeletedCodes.contains(code) { return true }
    let msg = vmError.message
    let keywords = ["删除", "已删", "不存在", "屏蔽", "隐藏", "审核", "无法查看", "已被移"]
    return keywords.contains { msg.contains($0) }
  }
}
