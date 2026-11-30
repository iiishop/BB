import CryptoKit
import Darwin
import Foundation
import Security

struct MacosUpdateError: LocalizedError {
  let errorDescription: String?

  init(_ message: String) {
    errorDescription = message
  }
}

struct MacosUpdate {
  static let bundleIdentifier = "ai.bb.bbClient"
  static let archiveBundleName = "bb_client.app"
  let archive: URL
  let size: Int
  let sha256: String
  let version: String

  static func cacheDirectory(
    in caches: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
  ) throws -> URL {
    guard let caches else {
      throw MacosUpdateError("无法读取 BB 的 macOS 更新暂存目录。")
    }
    return caches.appendingPathComponent(bundleIdentifier, isDirectory: true)
      .appendingPathComponent("dea479-updates", isDirectory: true)
      .resolvingSymlinksInPath()
  }

  static func stagedUpdate(_ rawArguments: Any?, in cacheDirectory: URL) throws -> MacosUpdate {
    guard let args = rawArguments as? [String: Any],
      let path = args["archive"] as? String, path.hasPrefix("/"),
      let size = args["size"] as? Int, size > 0,
      let sha256 = args["sha256"] as? String,
      sha256.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil,
      let version = args["version"] as? String,
      version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil
    else {
      throw MacosUpdateError("macOS 更新包元数据不正确。")
    }
    let archive = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    let stage = archive.deletingLastPathComponent()
    guard archive.lastPathComponent == "bb-\(version)-macos.zip",
      stage.lastPathComponent.hasPrefix("update-"),
      stage.deletingLastPathComponent().path == cacheDirectory.path
    else {
      throw MacosUpdateError("macOS 更新包不在 BB 的下载暂存目录。")
    }
    return MacosUpdate(archive: archive, size: size, sha256: sha256, version: version)
  }

  func install(over installedApp: URL, runningVersion: String) throws {
    let files = FileManager.default
    // Decompress in the process's own temporary area before touching the install directory.
    let work = try makePrivateDirectory(in: files.temporaryDirectory)
    defer { try? files.removeItem(at: work) }
    let verifiedArchive = work.appendingPathComponent("update.zip")
    try copyAndVerifyArchive(to: verifiedArchive)

    let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
    try files.createDirectory(at: unpacked, withIntermediateDirectories: false)
    let tar = Process()
    tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tar.arguments = ["-xf", verifiedArchive.path, "-C", unpacked.path, "--no-same-owner"]
    tar.environment = ["LC_ALL": "C"]
    tar.standardInput = FileHandle.nullDevice
    tar.standardOutput = FileHandle.nullDevice
    tar.standardError = FileHandle.nullDevice
    try tar.run()
    tar.waitUntilExit()
    // BSD tar's default extraction checks reject ".." and symlink traversal.
    let entries = try files.contentsOfDirectory(atPath: unpacked.path)
    guard tar.terminationStatus == 0,
      entries.filter({ $0 != "__MACOSX" }) == [Self.archiveBundleName]
    else {
      throw MacosUpdateError("无法解压 macOS 更新，安装包结构不正确。")
    }
    let candidate = unpacked.appendingPathComponent(Self.archiveBundleName)
    guard try Self.isRealDirectory(candidate) else {
      throw MacosUpdateError("macOS 更新包缺少 BB 应用。")
    }

    let parent = installedApp.deletingLastPathComponent()
    let lock = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard lock >= 0 else { throw Self.permissionError() }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
      throw MacosUpdateError("当前安装目录正在更新或无法锁定，请稍后重试。")
    }
    let infoURL = installedApp.appendingPathComponent("Contents/Info.plist")
    let current = try PropertyListSerialization.propertyList(
      from: Data(contentsOf: infoURL), format: nil) as? [String: Any]
    guard try Self.isRealDirectory(installedApp),
      current?["CFBundleIdentifier"] as? String == Self.bundleIdentifier,
      current?["CFBundleShortVersionString"] as? String == runningVersion,
      version.compare(runningVersion, options: .numeric) == .orderedDescending
    else {
      throw MacosUpdateError("当前安装已变更，请重新打开 BB 后检查更新。")
    }

    // Stage next to the installed app so the commit is a single same-volume swap.
    let transaction: URL
    do {
      transaction = try makePrivateDirectory(in: parent)
    } catch {
      throw Self.permissionError()
    }
    var committed = false
    defer { if !committed { try? files.removeItem(at: transaction) } }
    let staged = transaction.appendingPathComponent(installedApp.lastPathComponent)
    try files.copyItem(at: candidate, to: staged)
    try verifyBundle(staged, against: installedApp)
    let stageFD = open(transaction.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard stageFD >= 0 else { throw Self.permissionError() }
    defer { close(stageFD) }
    let name = installedApp.lastPathComponent
    guard renameatx_np(stageFD, name, lock, name, UInt32(RENAME_SWAP)) == 0 else {
      throw Self.permissionError()
    }
    // The old complete app is now the recovery copy in the private transaction directory.
    committed = true
  }

  private func copyAndVerifyArchive(to destination: URL) throws {
    let input = try FileHandle(forReadingFrom: archive)
    defer { try? input.close() }
    guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
      throw MacosUpdateError("无法创建 macOS 更新暂存文件。")
    }
    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }
    var digest = SHA256()
    var remaining = size
    while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
      remaining -= data.count
      guard remaining >= 0 else { break }
      digest.update(data: data)
      try output.write(contentsOf: data)
    }
    guard remaining == 0,
      digest.finalize().map({ String(format: "%02x", $0) }).joined() == sha256
    else {
      throw MacosUpdateError("macOS 安装包在校验后发生变化，请重新下载。")
    }
  }

  private func verifyBundle(_ candidate: URL, against installed: URL) throws {
    guard let bundle = Bundle(url: candidate), bundle.bundleIdentifier == Self.bundleIdentifier,
      bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
      let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      let buildNumber = Int(build), buildNumber > 0,
      let architectures = bundle.executableArchitectures?.map({ $0.intValue }),
      architectures.contains(NSBundleExecutableArchitectureARM64),
      architectures.contains(NSBundleExecutableArchitectureX86_64)
    else {
      throw MacosUpdateError("更新包的应用标识、版本或 CPU 架构不符合预期。")
    }

    let oldCode = try Self.staticCode(at: installed)
    let newCode = try Self.staticCode(at: candidate)
    let oldInfo = try Self.signingInfo(oldCode)
    let oldAdHoc = Self.isAdHoc(oldInfo)
    var requirement: SecRequirement?
    if !oldAdHoc {
      guard SecCodeCopyDesignatedRequirement(oldCode, [], &requirement) == errSecSuccess,
        requirement != nil
      else { throw MacosUpdateError("更新包与已安装应用的签名不匹配。") }
    }

    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
      | kSecCSStrictValidate | kSecCSRestrictSymlinks)
    guard SecStaticCodeCheckValidity(newCode, flags, requirement) == errSecSuccess else {
      throw MacosUpdateError("macOS 更新包的代码签名未通过校验。")
    }
    let newInfo = try Self.signingInfo(newCode)
    guard newInfo[kSecCodeInfoIdentifier as String] as? String == Self.bundleIdentifier,
      Self.isAdHoc(newInfo) == oldAdHoc
    else {
      throw MacosUpdateError("签名方式已变更，请通过正式发布包手动升级。")
    }
  }

  private static func staticCode(at url: URL) throws -> SecStaticCode {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
      throw MacosUpdateError("无法读取 BB 的 macOS 代码签名。")
    }
    return code
  }

  private static func signingInfo(_ code: SecStaticCode) throws -> [String: Any] {
    var info: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
    guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess,
      let info = info as? [String: Any]
    else {
      throw MacosUpdateError("无法读取 BB 的 macOS 代码签名信息。")
    }
    return info
  }

  private static func isAdHoc(_ info: [String: Any]) -> Bool {
    let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
    return SecCodeSignatureFlags(rawValue: flags).contains(.adhoc)
  }

  private static func isRealDirectory(_ url: URL) throws -> Bool {
    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    return values.isDirectory == true && values.isSymbolicLink == false
  }

  private func makePrivateDirectory(in parent: URL) throws -> URL {
    let url = parent.appendingPathComponent(".bb-update-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return url
  }

  private static func permissionError() -> MacosUpdateError {
    MacosUpdateError("无法替换当前安装的 BB。请确认安装目录可写，然后重试。")
  }
}
