import Foundation

/// Live Activity 状态载荷（ios14 专用包不附带 iOS 17 Live Activity 扩展，
/// 保持纯 Foundation 值类型、零 ActivityKit 链接依赖，避免老系统符号与扩展校验问题）。
public struct TiebaLiveActivityContentState: Codable, Hashable, Sendable {
  public var title: String
  public var subtitle: String?
  public var body: String?
  public var currentForum: String?
  public var status: String?
  public var progress: Double?
  public var date: Double?
  public var imageName: String?
  public var tintColorHex: String?
  public var leading: String?
  public var trailing: String?
  public var extra: [String: String]?

  public init(
    title: String,
    subtitle: String? = nil,
    body: String? = nil,
    currentForum: String? = nil,
    status: String? = nil,
    progress: Double? = nil,
    date: Double? = nil,
    imageName: String? = nil,
    tintColorHex: String? = nil,
    leading: String? = nil,
    trailing: String? = nil,
    extra: [String: String]? = nil
  ) {
    self.title = title
    self.subtitle = subtitle
    self.body = body
    self.currentForum = currentForum
    self.status = status
    self.progress = progress
    self.date = date
    self.imageName = imageName
    self.tintColorHex = tintColorHex
    self.leading = leading
    self.trailing = trailing
    self.extra = extra
  }

  /// 自由字典 → 值类型（原 TiebaLiveActivityManager.makeState 的语义，原样搬移）。
  /// 必须存在于非隔离上下文：模块侧 AsyncFunction 收到 [String: Any]（非 Sendable），
  /// 要在跨到主 actor 之前先归一，否则 Swift 6 报 "sending 'state'"。
  init(raw: [String: Any]) {
    self.init(
      title: raw["title"] as? String ?? "",
      subtitle: raw["subtitle"] as? String,
      body: raw["body"] as? String,
      currentForum: raw["currentForum"] as? String,
      status: raw["status"] as? String,
      progress: raw["progress"] as? Double,
      date: raw["date"] as? Double,
      imageName: raw["imageName"] as? String,
      tintColorHex: raw["tintColorHex"] as? String,
      leading: raw["leading"] as? String,
      trailing: raw["trailing"] as? String,
      extra: raw["extra"] as? [String: String]
    )
  }
}
