import Foundation

@main
struct MacosUpdateFixture {
  static func main() throws {
    let args = CommandLine.arguments
    do {
      if args[1] == "--cache" || args[1] == "--validate-stage" {
        let cache = try MacosUpdate.cacheDirectory(in: URL(fileURLWithPath: args[2]))
        if args[1] == "--cache" {
          print(cache.path)
        } else {
          let payload = try JSONSerialization.jsonObject(with: Data(args[3].utf8))
          _ = try MacosUpdate.stagedUpdate(payload, in: cache)
        }
        return
      }
      let update = MacosUpdate(
        archive: URL(fileURLWithPath: args[1]), size: Int(args[2])!, sha256: args[3],
        version: args[4])
      try update.install(over: URL(fileURLWithPath: args[5]), runningVersion: args[6])
    } catch {
      FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
      exit(1)
    }
  }
}
