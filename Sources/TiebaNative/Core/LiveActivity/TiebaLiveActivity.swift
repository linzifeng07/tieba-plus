import ActivityKit
import Foundation

/// start 的完整载荷投影：模块侧 AsyncFunction 收到的是自由字典 [String: Any]
/// （非 Sendable），而管理器在主 actor——跨域前先在调用队列把字典归一成值类型，
/// 字典一个字段都不进主 actor（否则 Swift 6 判 sending 'state'）。
struct TiebaLiveActivityPayload: Sendable {
  let name: String
  let extra: [String: String]?
  let state: TiebaLiveActivityContentState

  init(raw: [String: Any]) {
    self.name = raw["name"] as? String ?? "TiebaLiteSign"
    self.extra = raw["extra"] as? [String: String]
    self.state = TiebaLiveActivityContentState(raw: raw)
  }
}

/// 结束时的锁屏/灵动岛通知（AlertConfiguration 值类型：标题 + 正文 + 声音）。
struct TiebaLiveActivityAlert: Sendable {
  let title: String
  let body: String
}

/// Live Activity 结束时的撤除策略。原 JS 侧传 "immediate"/"default" 字符串，
/// 字符串在类型上无处可查（写错的串静默落成 .default），这里封闭成枚举。
enum TiebaLiveActivityDismissalPolicy: Sendable {
  /// 立刻从锁屏与通知中心撤掉（中断残留清理用）。
  case immediate
  /// 系统默认（结束后仍短暂留在锁屏，由系统决定撤除时机）。
  case `default`
}

@available(iOS 16.2, *)
private struct TiebaLiveActivityHandle: @unchecked Sendable {
  let activity: Activity<TiebaLiveActivityKitAttributes>
}

@available(iOS 16.2, *)
@MainActor
private final class TiebaLiveActivityEngine {
  private var activities: [String: TiebaLiveActivityHandle] = [:]

  func start(payload: TiebaLiveActivityPayload) throws -> String {
    guard ActivityAuthorizationInfo().areActivitiesEnabled else {
      throw TiebaLiveActivityError.disabled
    }
    let attributes = TiebaLiveActivityKitAttributes(name: payload.name, extra: payload.extra)
    let content = ActivityContent(
      state: payload.state,
      staleDate: nil,
      relevanceScore: 0
    )
    let activity = try Activity<TiebaLiveActivityKitAttributes>.request(
      attributes: attributes,
      content: content,
      pushType: nil
    )
    activities[activity.id] = TiebaLiveActivityHandle(activity: activity)
    return activity.id
  }

  func update(activityId: String, state: TiebaLiveActivityContentState) async {
    guard let handle = cachedOrLiveActivity(activityId) else { return }
    let content = ActivityContent(
      state: state,
      staleDate: nil,
      relevanceScore: 0
    )
    await handle.activity.update(content, alertConfiguration: nil)
  }

  func end(
    activityId: String,
    state: TiebaLiveActivityContentState,
    dismissalPolicy: TiebaLiveActivityDismissalPolicy,
    alert: TiebaLiveActivityAlert? = nil
  ) async {
    guard let handle = cachedOrLiveActivity(activityId) else { return }
    let content = ActivityContent(
      state: state,
      staleDate: nil,
      relevanceScore: 0
    )
    if let alert {
      await handle.activity.update(
        content,
        alertConfiguration: AlertConfiguration(
          title: LocalizedStringResource(stringLiteral: alert.title),
          body: LocalizedStringResource(stringLiteral: alert.body),
          sound: .default
        )
      )
    }
    await handle.activity.end(content, dismissalPolicy: Self.endPolicy(dismissalPolicy))
    activities.removeValue(forKey: activityId)
  }

  private func cachedOrLiveActivity(_ activityId: String) -> TiebaLiveActivityHandle? {
    if let cached = activities[activityId] {
      if cached.activity.activityState == .dismissed || cached.activity.activityState == .ended {
        activities.removeValue(forKey: activityId)
      } else {
        return cached
      }
    }
    guard let live = Activity<TiebaLiveActivityKitAttributes>.activities.first(where: { $0.id == activityId }) else {
      return nil
    }
    let handle = TiebaLiveActivityHandle(activity: live)
    activities[activityId] = handle
    return handle
  }

  func endAll(
    state: TiebaLiveActivityContentState,
    dismissalPolicy: TiebaLiveActivityDismissalPolicy
  ) async {
    let content = ActivityContent(
      state: state,
      staleDate: nil,
      relevanceScore: 0
    )
    let policy = Self.endPolicy(dismissalPolicy)
    for activity in Activity<TiebaLiveActivityKitAttributes>.activities {
      await activity.end(content, dismissalPolicy: policy)
    }
    activities.removeAll()
  }

  private static func endPolicy(_ policy: TiebaLiveActivityDismissalPolicy) -> ActivityUIDismissalPolicy {
    switch policy {
    case .immediate: return .immediate
    case .default: return .default
    }
  }
}

@MainActor
final class TiebaLiveActivityManager {
  static let shared = TiebaLiveActivityManager()

  private var engineBox: AnyObject?

  private init() {}

  @available(iOS 16.2, *)
  private var engine: TiebaLiveActivityEngine {
    if let existing = engineBox as? TiebaLiveActivityEngine {
      return existing
    }
    let created = TiebaLiveActivityEngine()
    engineBox = created
    return created
  }

  nonisolated static func areActivitiesEnabled() -> Bool {
    guard #available(iOS 16.2, *) else { return false }
    return ActivityAuthorizationInfo().areActivitiesEnabled
  }

  func start(payload: TiebaLiveActivityPayload) throws -> String {
    guard #available(iOS 16.2, *) else {
      throw TiebaLiveActivityError.disabled
    }
    return try engine.start(payload: payload)
  }

  func update(activityId: String, state: TiebaLiveActivityContentState) async {
    guard #available(iOS 16.2, *) else { return }
    await engine.update(activityId: activityId, state: state)
  }

  func end(
    activityId: String,
    state: TiebaLiveActivityContentState,
    dismissalPolicy: TiebaLiveActivityDismissalPolicy,
    alert: TiebaLiveActivityAlert? = nil
  ) async {
    guard #available(iOS 16.2, *) else { return }
    await engine.end(
      activityId: activityId,
      state: state,
      dismissalPolicy: dismissalPolicy,
      alert: alert
    )
  }

  /// 结束「签到」类中断残留的活动（切换展示位 / 上次中途退出）：文案与旧页
  /// 的「签到已中断」一致，immediate = 立刻从锁屏与通知中心撤掉。
  func endAllInterrupted() async {
    guard #available(iOS 16.2, *) else { return }
    let state: [String: Any] = [
      "title": "签到已中断", "subtitle": "签到进程已停止", "status": "中断", "pill": "中断",
      "progress": 0.0, "imageName": "xmark.circle.fill",
      "tintColorHex": "#3B82F6", "accent": "#FF6B5E",
    ]
    await endAll(
      state: TiebaLiveActivityContentState(raw: state),
      dismissalPolicy: .immediate
    )
  }

  func endAll(
    state: TiebaLiveActivityContentState,
    dismissalPolicy: TiebaLiveActivityDismissalPolicy
  ) async {
    guard #available(iOS 16.2, *) else { return }
    await engine.endAll(state: state, dismissalPolicy: dismissalPolicy)
  }
}

enum TiebaLiveActivityError: LocalizedError {
  case disabled

  var errorDescription: String? {
    switch self {
    case .disabled:
      return "Live Activities are not enabled for this app."
    }
  }
}
