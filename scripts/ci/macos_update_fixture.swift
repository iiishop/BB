import Foundation

@main
struct MacosUpdateFixture {
  static func main() throws {
    let args = CommandLine.arguments
    let update = MacosUpdate(
      archive: URL(fileURLWithPath: args[1]), size: Int(args[2])!, sha256: args[3],
      version: args[4])
    do {
      try update.install(over: URL(fileURLWithPath: args[5]), runningVersion: args[6])
    } catch {
      FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
      exit(1)
    }
  }
}
