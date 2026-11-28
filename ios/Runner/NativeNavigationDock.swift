import Flutter
import UIKit

@available(iOS 26.0, *)
@MainActor
final class NativeNavigationDockFactory: NSObject, @preconcurrency FlutterPlatformViewFactory {
  static let viewType = "venera/native_navigation_dock"
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?
  ) -> FlutterPlatformView {
    let channel = FlutterMethodChannel(
      name: "\(Self.viewType)/\(viewId)", binaryMessenger: messenger)
    return NativeNavigationDock(frame: frame, channel: channel, arguments: args)
  }
}

@available(iOS 26.0, *)
private final class NativeNavigationDock: UIView, @preconcurrency FlutterPlatformView, UITabBarDelegate {
  private let tabBar = UITabBar()
  private let channel: FlutterMethodChannel
  private var labels: [String] = []
  private var bottomInset: CGFloat = 0
  private var reportsHeight = false
  private var reportedHeight: CGFloat?

  init(frame: CGRect, channel: FlutterMethodChannel, arguments: Any?) {
    self.channel = channel
    super.init(frame: frame)
    isOpaque = false
    backgroundColor = .clear
    tabBar.delegate = self
    addSubview(tabBar)
    apply(arguments)

    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "update" else {
        result(FlutterMethodNotImplemented)
        return
      }
      // Dart installs its channel handler before sending the first update.
      self?.reportsHeight = true
      self?.apply(call.arguments)
      result(nil)
    }
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  deinit {
    channel.setMethodCallHandler(nil)
  }

  func view() -> UIView { self }

  private func apply(_ arguments: Any?) {
    guard let state = arguments as? [String: Any] else { return }
    if let titles = state["labels"] as? [String], titles != labels {
      labels = titles
      // The destinations in MainPage are Home, Favorites, Explore, and Categories.
      let symbols = ["house", "heart", "safari", "square.grid.2x2"]
      let items = titles.enumerated().map { index, title in
        let symbol = symbols.indices.contains(index) ? symbols[index] : "circle"
        let item = UITabBarItem(
          title: title, image: UIImage(systemName: symbol),
          selectedImage: UIImage(systemName: "\(symbol).fill"))
        item.tag = index
        return item
      }
      tabBar.setItems(items, animated: false)
    }
    if let index = state["selectedIndex"] as? Int,
       let items = tabBar.items, items.indices.contains(index),
       tabBar.selectedItem !== items[index] {
      tabBar.selectedItem = items[index]
    }
    if let brightness = state["brightness"] as? String {
      overrideUserInterfaceStyle = brightness == "dark" ? .dark : .light
    }
    if let tint = state["tintColor"] as? NSNumber {
      let argb = tint.uint32Value
      tabBar.tintColor = UIColor(
        red: CGFloat((argb >> 16) & 0xff) / 255, green: CGFloat((argb >> 8) & 0xff) / 255,
        blue: CGFloat(argb & 0xff) / 255, alpha: CGFloat(argb >> 24) / 255)
    }
    if let inset = state["bottomInset"] as? NSNumber {
      bottomInset = CGFloat(inset.doubleValue)
    }
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    // Place the control above the device inset, so UIKit measures the bar alone.
    tabBar.frame = CGRect(
      x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - bottomInset))
    guard reportsHeight else { return }
    let size = tabBar.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
    let height = ceil(size.height + bottomInset)
    guard size.height > 0, height != reportedHeight else { return }
    reportedHeight = height
    channel.invokeMethod("heightChanged", arguments: Double(height))
  }

  func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
    channel.invokeMethod("select", arguments: item.tag)
  }
}
