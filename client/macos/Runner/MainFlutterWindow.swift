import Cocoa
import CoreFoundation
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var installingUpdate = false

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerUpdater(with: flutterViewController.engine.binaryMessenger)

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

  private func registerUpdater(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "bb/macos_update", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      let bundle = Bundle.main
      guard bundle.bundleIdentifier == MacosUpdate.bundleIdentifier,
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        let buildNumber = Int(build), buildNumber > 0
      else {
        result(Self.updateError("无法读取已安装 BB 的 macOS 版本。"))
        return
      }
      switch call.method {
      case "platformInfo":
        #if arch(arm64)
          let architecture = "arm64"
        #elseif arch(x86_64)
          let architecture = "x64"
        #else
          let architecture = "unsupported"
        #endif
        let info: [String: Any] = [
          "architecture": architecture, "version": version, "buildNumber": buildNumber,
        ]
        result(info)
      case "install":
        guard let self else {
          result(Self.updateError("更新窗口已关闭，请重新打开 BB 后重试。"))
          return
        }
        self.installUpdate(call.arguments, runningVersion: version, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func installUpdate(
    _ rawArguments: Any?, runningVersion: String, result: @escaping FlutterResult
  ) {
    guard !installingUpdate else {
      result(Self.updateError("已有 macOS 更新正在安装。"))
      return
    }
    guard let args = rawArguments as? [String: Any],
      let path = args["archive"] as? String, path.hasPrefix("/"),
      let size = args["size"] as? Int, size > 0,
      let sha256 = args["sha256"] as? String,
      sha256.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil,
      let version = args["version"] as? String,
      version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
      let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    else {
      result(Self.updateError("macOS 更新包元数据不正确。"))
      return
    }
    let archive = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    let downloadStage = archive.deletingLastPathComponent()
    let updateCache = cache.appendingPathComponent("dea479-updates").resolvingSymlinksInPath()
    guard archive.lastPathComponent == "bb-\(version)-macos.zip",
      downloadStage.lastPathComponent.hasPrefix("update-"),
      downloadStage.deletingLastPathComponent().path == updateCache.path
    else {
      result(Self.updateError("macOS 更新包不在 BB 的下载暂存目录。"))
      return
    }

    let installedApp = Bundle.main.bundleURL.resolvingSymlinksInPath()
    guard installedApp.pathExtension == "app",
      !installedApp.pathComponents.contains("AppTranslocation")
    else {
      result(Self.updateError("请将 BB 移到可写的安装目录后重新打开，再重试更新。"))
      return
    }
    let parent = installedApp.deletingLastPathComponent()
    let update = MacosUpdate(archive: archive, size: size, sha256: sha256, version: version)
    installingUpdate = true
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.directoryURL = parent
    panel.prompt = "授权并安装"
    panel.message = "请选择当前 BB 的所在目录：\(parent.path)。更新后 BB 将退出，请重新打开。"
    panel.beginSheetModal(for: self) { response in
      guard response == .OK, let selected = panel.url else {
        self.installingUpdate = false
        result(Self.updateError("已取消安装，当前版本已保留。"))
        return
      }
      let scoped = selected.startAccessingSecurityScopedResource()
      guard selected.resolvingSymlinksInPath().path == parent.path else {
        if scoped { selected.stopAccessingSecurityScopedResource() }
        self.installingUpdate = false
        result(Self.updateError("请选择当前 BB 的所在目录后重试。"))
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let failure: Error?
        do {
          try update.install(over: installedApp, runningVersion: runningVersion)
          try? FileManager.default.removeItem(at: archive)
          failure = nil
        } catch {
          failure = error
        }
        if scoped { selected.stopAccessingSecurityScopedResource() }
        DispatchQueue.main.async {
          self.installingUpdate = false
          if let failure {
            result(Self.updateError(failure.localizedDescription))
          } else {
            result(true)
          }
        }
      }
    }
  }

  private static func updateError(_ message: String) -> FlutterError {
    FlutterError(code: "macos_update", message: message, details: nil)
  }
}
