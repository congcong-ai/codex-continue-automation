import Cocoa

struct Stop: Error, CustomStringConvertible {
  let description: String
  init(_ reason: String) { description = reason }
}

struct Target: Codable, Equatable {
  let title: String
  let id: String?
  let fingerprint: String
  let pinned: Bool

  init(_ page: Node, row: Node, messages: [String], pinned: Bool) throws {
    title = try identity(page)
    guard row.title == title, !messages.isEmpty else { throw Failure("会话身份或历史不完整") }
    let source = try titleSource(page)
    let ids = Set([source.stableID, page.stableID, row.stableID].compactMap { $0 })
    guard ids.count <= 1 else { throw Failure("窗口与侧栏的会话 ID 冲突") }
    id = ids.first
    fingerprint = digest(messages.joined(separator: "/"))
    self.pinned = pinned
  }
  var record: [String: Any] {
    var value: [String: Any] = ["title": title, "fingerprint": fingerprint, "pinned": pinned]
    if let id = id { value["id"] = id }
    return value
  }
}

struct Job: Decodable {
  let id: String
  let phase: String
  let pid: Int32
  let mode: String
  let epoch: Double
  let deadline: Double
  let interval: Int
  let idle: Int
  let targets: [Target]

  static func read() throws -> Job {
    try JSONDecoder().decode(
      Job.self, from: Data(contentsOf: home.appendingPathComponent("state/active.json")))
  }
  func validate(_ token: String) throws {
    guard id == token, UUID(uuidString: id) != nil, phase == "执行中", pid == getppid(),
      ["now", "schedule"].contains(mode),
      interval > 0, idle > 0, deadline > epoch, !targets.isEmpty,
      Set(targets.map { $0.title }).count == targets.count,
      targets.allSatisfy({
        isConversationName($0.title) && $0.fingerprint.count == 64
          && ($0.pinned || (mode == "now" && targets.count == 1))
      })
    else { throw Stop("预约凭据不匹配，禁止执行") }
  }
}

// 每次界面操作都重新检查授权本轮执行的进程、状态文件和时间。
struct Guardrail {
  let job: Job?
  let start = ProcessInfo.processInfo.systemUptime
  let startWall = Date().timeIntervalSince1970
  let baseline = activity()
  func check() throws {
    guard let job = job else { return }
    guard let live = try? Job.read(), live.id == job.id, live.pid == getppid(), live.phase == "执行中",
      live.targets == job.targets, live.deadline == job.deadline
    else { throw Stop("预约已取消或执行凭据失效") }
    try checkWindow(
      epoch: job.epoch, deadline: job.deadline, now: Date().timeIntervalSince1970,
      elapsed: ProcessInfo.processInfo.systemUptime - start, start: startWall,
      unchanged: baseline == activity())
  }
}

enum Outcome { case ready, waiting, confirmed, uncertain, skipped }

struct Batch {
  var pending: [String]
  var results: [String: Outcome] = [:]
  var attempts = Set<String>()
  init(_ titles: [String]) { pending = titles }
  mutating func begin(_ title: String) throws {
    guard attempts.insert(title).inserted else { throw Stop("禁止重复发送") }
    results[title] = .uncertain
  }
  mutating func complete(_ title: String, _ result: Outcome) {
    results[title] = result
    if result != .waiting { pending.removeAll { $0 == title } }
  }
  func count(_ state: Outcome) -> Int { results.values.filter { $0 == state }.count }
}

func checkWindow(
  epoch: Double, deadline: Double, now: Double, elapsed: Double, start: Double, unchanged: Bool
) throws {
  guard now >= epoch, now < deadline, elapsed < deadline - start else {
    throw Stop("已到截止时间或时钟异常，停止剩余发送")
  }
  guard unchanged else { throw Stop("检测到用户操作，停止剩余发送") }
}
