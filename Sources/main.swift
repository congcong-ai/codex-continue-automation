import ApplicationServices
import Cocoa
import Darwin

let fm = FileManager.default
let base = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
  .deletingLastPathComponent().deletingLastPathComponent()
let logDir = base.appendingPathComponent("logs")
struct Failure: Error, CustomStringConvertible {
  let description: String
  init(_ s: String) { description = s }
}

let home = URL(
  fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_CONTINUE_HOME"] ?? NSHomeDirectory()
    + "/Library/Application Support/CodexContinue", isDirectory: true)
let runID = ProcessInfo.processInfo.environment["CODEX_CONTINUE_RUN"] ?? UUID().uuidString
let stamp = ISO8601DateFormatter()
func log(_ event: String, _ info: [String: Any] = [:], code: String = "info") {
  var row = info
  row["事件"] = event
  row["event"] = code
  row["version"] = 1
  row["run"] = runID
  row["时间"] = stamp.string(from: Date())
  guard
    var data = try? JSONSerialization.data(
      withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
  else { return }
  print(String(decoding: data, as: UTF8.self))
  fflush(stdout)
  data.append(10)
  let url = logDir.appendingPathComponent("执行.jsonl")
  let fd = open(url.path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
  if fd >= 0 {
    defer { close(fd) }
    let bytes = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
    if bytes == data.count { return }
  }
  fputs("执行日志写入失败\n", stderr)
}
func main() throws -> Int32 {
  umask(0o077)
  try fm.createDirectory(at: logDir, withIntermediateDirectories: true)
  let args = try Arguments(Array(CommandLine.arguments.dropFirst()))
  switch args.mode {
  case "--self-test":
    try selfTest()
    try regressionTests()
    return 0
  case "--check-permissions", "--request-permissions":
    try checkAccessibilityPermission(prompt: args.mode == "--request-permissions")
    return 0
  case "--idle":
    print(idleSeconds())
    return 0
  case "--check-desktop":
    if let error = desktopProblem(CGSessionCopyCurrentDictionary() as? [String: Any]) {
      print(error)
      return 5
    }
    print("本机桌面已登录且未锁屏")
    return 0
  default: break
  }
  try fm.createDirectory(
    at: home.appendingPathComponent("state"), withIntermediateDirectories: true)
  let fd = open(home.appendingPathComponent("state/interface.lock").path, O_CREAT | O_RDWR, 0o600)
  guard fd >= 0 else { throw Failure("执行锁不可写") }
  defer { close(fd) }
  guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure("另一个实例正在操作界面") }
  if args.preflight { try checkAccessibilityPermission(prompt: true) }
  let session = try Session(args)
  return try session.run()
}
do { exit(try main()) } catch {
  log("失败", ["原因": "\(error)"], code: "fatal")
  exit(2)
}
