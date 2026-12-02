// 顶栏搜索栏容器（TiebaSearchFieldBox）
//
// - iOS 26+ 液态玻璃顶栏：直接 `navigationItem.titleView = searchBar` 会让搜索框与返回键错行
//   （UISearchBar 内在高度 56 大于顶栏内容高且内容靠顶绘制）；外包无内在宽度的容器时，
//   液态玻璃顶栏会自动把 `intrinsicContentSize.width == noIntrinsicMetric` 的 titleView 拉满。
// - iOS 17/18 经典顶栏（无液态玻璃布局引擎）：`frame == .zero` + `noIntrinsicMetric(-1)`
//   会被 `_UINavigationBarContentViewLayout` 折叠成 `width == 0` 导致搜索框完全不可见。
//   经典顶栏必须返回 `UIView.layoutFittingExpandedSize`（苹果 iOS 11–18 撑满 titleView
//   的标准契约）并四边贴满容器，在 iPhone 竖屏/横屏与 iPad 上都自动铺满可用宽度。

import UIKit

/// 顶栏搜索栏容器。用法：`host.navigationItem.titleView = box`，之后照常设
/// `box.searchBar.delegate` / placeholder。
public final class TiebaSearchFieldBox: UIView {
  public let searchBar = UISearchBar()

  private let fieldHeight: CGFloat

  /// - Parameter fieldHeight: iOS 26+ 搜索框高度（对齐旧页 `TiebaSearchBar` 的 36pt，
  ///   也是系统搜索框的自然高度）。
  public init(fieldHeight: CGFloat = 36) {
    self.fieldHeight = fieldHeight
    if #available(iOS 26.0, *) {
      super.init(frame: .zero)
      addSubview(searchBar)
      searchBar.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        searchBar.leadingAnchor.constraint(equalTo: leadingAnchor),
        searchBar.trailingAnchor.constraint(equalTo: trailingAnchor),
        searchBar.centerYAnchor.constraint(equalTo: centerYAnchor),
        searchBar.heightAnchor.constraint(equalToConstant: fieldHeight),
      ])
    } else {
      super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
      autoresizingMask = [.flexibleWidth, .flexibleHeight]
      setContentHuggingPriority(.defaultLow, for: .horizontal)
      setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      searchBar.searchBarStyle = .minimal
      searchBar.backgroundImage = UIImage()
      searchBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
      searchBar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      addSubview(searchBar)
      searchBar.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        searchBar.leadingAnchor.constraint(equalTo: leadingAnchor),
        searchBar.trailingAnchor.constraint(equalTo: trailingAnchor),
        searchBar.topAnchor.constraint(equalTo: topAnchor),
        searchBar.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// ⚠️ iOS 26+：容器必须自己报出高度（顶栏只拉伸宽度，高度取自视图自身，否则 bounds 高 0
  /// 导致"看得见点不到"）。
  /// ⚠️ iOS 17/18：必须返回 `UIView.layoutFittingExpandedSize`，否则经典导航栏把
  /// `noIntrinsicMetric` 宽度的 titleView 压缩成 0pt，搜索框完全消失。
  public override var intrinsicContentSize: CGSize {
    if #available(iOS 26.0, *) {
      return CGSize(width: UIView.noIntrinsicMetric, height: fieldHeight)
    }
    return UIView.layoutFittingExpandedSize
  }

  public override func sizeThatFits(_ size: CGSize) -> CGSize {
    if #available(iOS 26.0, *) {
      return super.sizeThatFits(size)
    }
    let width = size.width > 0 ? size.width : 320
    let height = size.height > 0 ? size.height : 44
    return CGSize(width: width, height: height)
  }
}
