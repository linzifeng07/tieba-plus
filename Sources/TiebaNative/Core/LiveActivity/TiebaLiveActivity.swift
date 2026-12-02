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

/// Live Activity 结束时的撤除策略。
enum TiebaLiveActivityDismissalPolicy: Sendable {
  case immediate
  case `default`
}

/// ios14 专用包不附带 iOS 17 Live Activity Widget 扩展（`PlugIns/TiebaLiveActivity.appex`），
/// 也不链接 `ActivityKit.framework`；签到进度自动降级为应用内 Toast/通知提示。
@MainActor
final class TiebaLiveActivityManager {
  static let shared = TiebaLiveActivityManager()

  private init() {}

  nonisolated static func areActivitiesEnabled() -> Bool {
    false
  }

  func start(payload: TiebaLiveActivityPayload) throws -> String {
    throw TiebaLiveActivityError.disabled
  }

  func update(activityId: String, state: TiebaLiveActivityContentState) async {}

  func end(
    activityId: String,
    state: TiebaLiveActivityContentState,
    dismissalPolicy: TiebaLiveActivityDismissalPolicy,
    alert: TiebaLiveActivityAlert? = nil
  ) async {}

  func endAllInterrupted() async {}

  func endAll(
    state: TiebaLiveActivityContentState,
    dismissalPolicy: TiebaLiveActivityDismissalPolicy
  ) async {}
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
