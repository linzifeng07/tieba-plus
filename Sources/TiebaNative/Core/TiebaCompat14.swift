// iOS 14 兼容适配层：集中封装 iOS 15/16/17 新增 API 的运行时降级逻辑，
// 确保 iOS 15–27 继续走系统原生 API，iOS 14 走安全等价的 UIKit / Foundation 回落。
import UIKit
import UserNotifications

// MARK: - 异步休眠（替代 iOS 16 Task.sleep(for:)）

nonisolated func tiebaSleep(seconds: Double) async throws {
  let ns = UInt64(max(seconds, 0) * 1_000_000_000)
  try await Task.sleep(nanoseconds: ns)
}

nonisolated func tiebaSleep(milliseconds: Int) async throws {
  let ns = UInt64(max(milliseconds, 0)) * 1_000_000
  try await Task.sleep(nanoseconds: ns)
}

// MARK: - URLSession 异步数据请求（替代 iOS 15+ URLSession.data(for:/from:)）

private final class TiebaURLSessionTaskBox: @unchecked Sendable {
  private let lock = NSLock()
  private var task: URLSessionDataTask?
  private var cancelled = false

  func store(_ task: URLSessionDataTask) {
    let shouldCancel: Bool
    lock.lock()
    if cancelled {
      shouldCancel = true
    } else {
      self.task = task
      shouldCancel = false
    }
    lock.unlock()
    if shouldCancel {
      task.cancel()
    }
  }

  func cancel() {
    let toCancel: URLSessionDataTask?
    lock.lock()
    cancelled = true
    toCancel = task
    task = nil
    lock.unlock()
    toCancel?.cancel()
  }
}

extension URLSession {
  /// 原生基于 `dataTask(with:completionHandler:)` 的 async 封装：
  /// iOS 14 起原生可用，不依赖高版本 SDK 的 `@_backDeploy` `NSURLSession.data(for:)` 桥接层。
  nonisolated func tiebaData(for request: URLRequest) async throws -> (Data, URLResponse) {
    let box = TiebaURLSessionTaskBox()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let task = dataTask(with: request) { data, response, error in
          if let error {
            continuation.resume(throwing: error)
            return
          }
          guard let data, let response else {
            continuation.resume(throwing: URLError(.badServerResponse))
            return
          }
          continuation.resume(returning: (data, response))
        }
        box.store(task)
        task.resume()
      }
    } onCancel: {
      box.cancel()
    }
  }

  nonisolated func tiebaData(from url: URL) async throws -> (Data, URLResponse) {
    try await tiebaData(for: URLRequest(url: url))
  }
}

// MARK: - UIWindowScene.keyWindow（iOS 15+）

extension UIWindowScene {
  @MainActor
  var tiebaKeyWindow: UIWindow? {
    if #available(iOS 15.0, *) {
      return keyWindow
    }
    return windows.first(where: \.isKeyWindow)
  }
}

// MARK: - UNUserNotificationCenter.setBadgeCount（iOS 16+）

extension UNUserNotificationCenter {
  nonisolated func tiebaSetBadgeCount(_ count: Int) async {
    if #available(iOS 16.0, *) {
      try? await setBadgeCount(count)
    } else {
      await MainActor.run {
        UIApplication.shared.applicationIconBadgeNumber = count
      }
    }
  }
}

// MARK: - UIMenu.Options.singleSelection（iOS 15+）

extension UIMenu.Options {
  static var tiebaSingleSelection: UIMenu.Options {
    if #available(iOS 15.0, *) {
      return .singleSelection
    }
    return []
  }
}

// MARK: - UISheetPresentationController（iOS 15+ / custom detent iOS 16+）

enum TiebaSheetDetent {
  case medium
  case large
  case customHeight(CGFloat)
  case customFraction(CGFloat)
}

extension UIViewController {
  func tiebaConfigureSheet(
    detents: [TiebaSheetDetent],
    prefersGrabberVisible: Bool = true,
    preferredCornerRadius: CGFloat? = nil,
    prefersScrollingExpandsWhenScrolledToEdge: Bool? = nil,
    prefersEdgeAttachedInCompactHeight: Bool? = nil,
    widthFollowsPreferredContentSizeWhenEdgeAttached: Bool? = nil
  ) {
    guard #available(iOS 15.0, *), let sheet = sheetPresentationController else { return }
    var resolved: [UISheetPresentationController.Detent] = []
    for item in detents {
      switch item {
      case .medium:
        resolved.append(.medium())
      case .large:
        resolved.append(.large())
      case .customHeight(let h):
        if #available(iOS 16.0, *) {
          resolved.append(.custom { _ in h })
        } else {
          resolved.append(.medium())
        }
      case .customFraction(let f):
        if #available(iOS 16.0, *) {
          resolved.append(.custom { context in context.maximumDetentValue * f })
        } else {
          resolved.append(f >= 0.75 ? .large() : .medium())
        }
      }
    }
    if !resolved.isEmpty {
      sheet.detents = resolved
    }
    sheet.prefersGrabberVisible = prefersGrabberVisible
    if let preferredCornerRadius {
      sheet.preferredCornerRadius = preferredCornerRadius
    }
    if let prefersScrollingExpandsWhenScrolledToEdge {
      sheet.prefersScrollingExpandsWhenScrolledToEdge = prefersScrollingExpandsWhenScrolledToEdge
    }
    if let prefersEdgeAttachedInCompactHeight {
      sheet.prefersEdgeAttachedInCompactHeight = prefersEdgeAttachedInCompactHeight
    }
    if let widthFollowsPreferredContentSizeWhenEdgeAttached {
      sheet.widthFollowsPreferredContentSizeWhenEdgeAttached = widthFollowsPreferredContentSizeWhenEdgeAttached
    }
  }

  func tiebaSetContentScrollView(_ scrollView: UIScrollView?, for edge: NSDirectionalRectEdge) {
    if #available(iOS 15.0, *) {
      setContentScrollView(scrollView, for: edge)
    }
  }
}

// MARK: - 列表增量重配兼容（iOS 15+）

extension UITableView {
  func tiebaReconfigureRows(at indexPaths: [IndexPath]) {
    guard !indexPaths.isEmpty else { return }
    if #available(iOS 15.0, *) {
      reconfigureRows(at: indexPaths)
    } else {
      UIView.performWithoutAnimation {
        reloadRows(at: indexPaths, with: .none)
      }
    }
  }
}

extension UICollectionViewDiffableDataSource {
  func tiebaApplyReloadData(
    _ snapshot: NSDiffableDataSourceSnapshot<SectionIdentifierType, ItemIdentifierType>
  ) {
    if #available(iOS 15.0, *) {
      applySnapshotUsingReloadData(snapshot)
    } else {
      apply(snapshot, animatingDifferences: false)
    }
  }
}

// MARK: - UIButton iOS 14 降级样式

extension UIButton {
  /// iOS 14 无 UIButton.Configuration 时统一设置标题、图标、色板、圆角与内边距。
  /// iOS 15+ 调用方应优先使用原 UIButton.Configuration 路径。
  func tiebaApplyLegacyStyle(
    title: String? = nil,
    image: UIImage? = nil,
    font: UIFont? = nil,
    foregroundColor: UIColor? = nil,
    backgroundColor: UIColor? = nil,
    cornerRadius: CGFloat? = nil,
    insets: UIEdgeInsets? = nil,
    imagePadding: CGFloat = 0,
    imageTrailing: Bool = false,
    lineBreakMode: NSLineBreakMode? = nil
  ) {
    setTitle(title, for: .normal)
    setImage(image, for: .normal)
    if let font {
      titleLabel?.font = font
    }
    if let lineBreakMode {
      titleLabel?.lineBreakMode = lineBreakMode
    }
    if let foregroundColor {
      setTitleColor(foregroundColor, for: .normal)
      setTitleColor(foregroundColor.withAlphaComponent(0.45), for: .highlighted)
      setTitleColor(foregroundColor.withAlphaComponent(0.35), for: .disabled)
      tintColor = foregroundColor
    }
    if let backgroundColor {
      self.backgroundColor = backgroundColor
    }
    if let cornerRadius {
      layer.cornerRadius = cornerRadius
      layer.cornerCurve = .continuous
      clipsToBounds = true
    }
    semanticContentAttribute = imageTrailing ? .forceRightToLeft : .unspecified
    if let insets {
      let hasBoth = (title != nil && !(title?.isEmpty ?? true)) && image != nil
      let half = hasBoth ? imagePadding / 2 : 0
      contentEdgeInsets = UIEdgeInsets(
        top: insets.top,
        left: insets.left + half,
        bottom: insets.bottom,
        right: insets.right + half
      )
      if half > 0 {
        if imageTrailing {
          imageEdgeInsets = UIEdgeInsets(top: 0, left: half, bottom: 0, right: -half)
          titleEdgeInsets = UIEdgeInsets(top: 0, left: -half, bottom: 0, right: half)
        } else {
          imageEdgeInsets = UIEdgeInsets(top: 0, left: -half, bottom: 0, right: half)
          titleEdgeInsets = UIEdgeInsets(top: 0, left: half, bottom: 0, right: -half)
        }
      } else {
        imageEdgeInsets = .zero
        titleEdgeInsets = .zero
      }
    }
  }
}
