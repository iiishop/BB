import Cocoa
import CoreFoundation
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let badgeChannel = FlutterMethodChannel(
      name: "bb/desktop_badge",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    badgeChannel.setMethodCallHandler { call, result in
      guard call.method == "setCount" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let number = call.arguments as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID(),
        !["f", "d"].contains(String(cString: number.objCType)),
        let count = number as? Int, count >= 0
      else {
        result(FlutterError(
          code: "invalid_count", message: "Expected a non-negative integer.", details: nil))
        return
      }

      let tile = NSApplication.shared.dockTile
      tile.badgeLabel = count == 0 ? nil : (count > 99 ? "99+" : String(count))
      tile.display()
      result(nil)
    }

    super.awakeFromNib()
  }
}
