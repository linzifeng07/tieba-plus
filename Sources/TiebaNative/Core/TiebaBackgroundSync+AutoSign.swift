import Foundation
import UserNotifications

/// Baidu Tieba returns error_code 1101 for a forum that is already signed
/// today. Both /c/c/forum/msign and /c/c/forum/sign use it. It is a
/// successful state, never a failure.
private let alreadySignedErrorCode = 1101

// 与 commonParams 同款：固定 en_US_POSIX + Gregorian，签到"今天"判定
// 不受地区/日历设置影响。
private let autoSignDayFormatter: DateFormatter = TiebaDateFormats.fixed("yyyyMdd")

/// 自动签到：BGProcessingTask 工作体、签到协调状态（day-scoped、uid 命名空间）、
/// 签到提醒本地通知。
extension TiebaBackgroundSync {
  func performAutoSign() async throws {
    let snapshot = TiebaBackgroundSnapshot.shared
    guard !snapshot.tbs.isEmpty, !snapshot.forumIds.isEmpty else { return }

    let day = dayKey()

    // Coordination with the foreground sign channel:
    // 1. Forums a native auto-sign already completed today are persisted under
    //    `autoSignSuccessKey(uid)`. Skip them so a re-run (or a run that fires
    //    after the user signed manually in the foreground) does not re-hit the
    //    server.
    // 2. The server is idempotent: msign returns error_code 1101 for forums
    //    already signed today (by this app or another client). Those are
    //    classified as "已签到" (successful state), NOT as failures, so the
    //    completion notification never misreports "失败 N".
    var targets = snapshot.forumIds
    let alreadySignedToday = loadAutoSignSuccessIds(uid: snapshot.uid, day: day)
    if !alreadySignedToday.isEmpty {
      targets = targets.filter { !alreadySignedToday.contains($0) }
    }
    if targets.isEmpty {
      return
    }

    var forumNameById: [String: String] = [:]
    for (idx, forumId) in snapshot.forumIds.enumerated() where idx < snapshot.forumNames.count {
      let name = snapshot.forumNames[idx]
      if !forumId.isEmpty, !name.isEmpty { forumNameById[forumId] = name }
    }

    var success = 0
    var fail = 0
    var alreadySigned = 0
    var exp = 0
    var successIds = Set(alreadySignedToday)
    var handledIds = Set<String>()

    let useOfficial = TiebaPreferenceSnapshot.bool("useOfficialSign", default: true)
      && !TiebaPreferenceSnapshot.bool("slowSignMode", default: false)
    let failAutoStop = TiebaPreferenceSnapshot.bool("failAutoStop", default: false)

    if useOfficial {
      let chunkSize = 5
      var offset = 0
      while offset < targets.count {
        let chunk = Array(targets[offset..<min(offset + chunkSize, targets.count)])
        if let list = try? await TiebaSignAPI.msign(forumIds: chunk) {
          for item in list {
            let code = int(item["error_code"])
            let fid = string(item["forum_id"] ?? item["forumId"])
            if code == alreadySignedErrorCode {
              alreadySigned += 1
              if !fid.isEmpty {
                handledIds.insert(fid)
                successIds.insert(fid)
              }
            } else if code == 0 {
              success += 1
              exp += int(item["exp"])
              if !fid.isEmpty {
                handledIds.insert(fid)
                successIds.insert(fid)
              }
            }
          }
        }
        offset += chunkSize
      }
    }

    // 批量 msign 未覆盖或失败的吧，逐吧签到兜底；单吧失败（如被封禁）默认跳过继续签后续贴吧。
    let remaining = targets.filter { !handledIds.contains($0) }
    for (index, forumId) in remaining.enumerated() {
      guard let forumName = forumNameById[forumId], !forumName.isEmpty else {
        fail += 1
        if failAutoStop { break }
        continue
      }
      let result = try? await TiebaForumFeedAPI.sign(
        forumName: forumName,
        tbs: snapshot.tbs,
        forumId: forumId
      )
      if let result, result.isSuccess {
        success += 1
        exp += result.exp
        successIds.insert(forumId)
      } else if let result, result.errorCode == alreadySignedErrorCode {
        alreadySigned += 1
        successIds.insert(forumId)
      } else {
        fail += 1
        if failAutoStop { break }
      }
      if index < remaining.count - 1 {
        try? await Task.sleep(nanoseconds: 800_000_000)
      }
    }

    saveAutoSignSuccessIds(uid: snapshot.uid, day: day, ids: Array(successIds))
    saveLastAutoSignSummary(
      uid: snapshot.uid,
      day: day,
      success: success,
      fail: fail,
      alreadySigned: alreadySigned,
      exp: exp
    )

    if success + alreadySigned + fail > 0 {
      let body: String
      if alreadySigned > 0 {
        body = "成功签到 \(success) 个吧，已签到 \(alreadySigned) 个，失败跳过 \(fail) 个，获得 \(exp) 经验"
      } else if fail > 0 {
        body = "成功签到 \(success) 个吧，失败跳过 \(fail) 个，获得 \(exp) 经验"
      } else {
        body = "成功签到 \(success) 个吧，获得 \(exp) 经验"
      }
      sendNotification(
        "一键签到完成", body, identifier: "sign_complete",
        silent: TiebaPreferenceSnapshot.bool("signSilent", default: false)
      )
    }
  }

  // Auto-sign coordination state (day-scoped, uid-namespaced)

  // getLastAutoSignSummary / clearAutoSignSummary 已于 2026-08-25 删除：
  // 全仓零引用（JS 侧从未接桥，前台签到走自己的协调状态），保留
  // saveLastAutoSignSummary / clearBackgroundSnapshot 的写路径。
  private func dayKey(_ date: Date = Date()) -> String {
    autoSignDayFormatter.string(from: date)
  }

  private func loadAutoSignSuccessIds(uid: String, day: String) -> [String] {
    guard let raw = defaults.string(forKey: autoSignSuccessKey(uid)),
          let json = decodeJSON(raw) as? [String: Any],
          json["day"] as? String == day
    else {
      return []
    }
    return json["ids"] as? [String] ?? []
  }

  private func saveAutoSignSuccessIds(uid: String, day: String, ids: [String]) {
    saveJSON(["day": day, "ids": ids], forKey: autoSignSuccessKey(uid))
  }

  private func saveLastAutoSignSummary(
    uid: String,
    day: String,
    success: Int,
    fail: Int,
    alreadySigned: Int,
    exp: Int
  ) {
    let payload: [String: Any] = [
      "day": day,
      "success": success,
      "fail": fail,
      "alreadySigned": alreadySigned,
      "exp": exp,
      "timestamp": Int(Date().timeIntervalSince1970 * 1000)
    ]
    saveJSON(payload, forKey: autoSignSummaryKey(uid))
  }

  func scheduleSignReminder(hour: Int, minute: Int) {
    var date = DateComponents()
    date.hour = hour
    date.minute = minute
    // 固定 id 重排即覆盖（同 id 的 pending 请求被替换），无需先 remove。
    TiebaNotificationCenter.shared.deliver(
      identifier: "auto_sign_reminder",
      title: "一键签到",
      body: "已安排，将在系统空闲时尝试",
      playSound: true,
      badge: 1,
      dataType: "auto_sign_reminder",
      trigger: UNCalendarNotificationTrigger(dateMatching: date, repeats: true)
    )
  }

  func cancelSignReminder() {
    TiebaNotificationCenter.shared.cancel(identifier: "auto_sign_reminder")
  }
}
