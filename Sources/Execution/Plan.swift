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

struct Job: Decodable, Equatable {
  let id: String
  let boot: String
  let phase: String
  let pid: Int32
  let mode: String
  let epoch: Double
  let deadline: Double
  let interval: Int
  let idle: Int
  let submissionProtocol: Int
  let targets: [Target]

  static func read() throws -> Job {
    try JSONDecoder().decode(
      Job.self, from: Data(contentsOf: home.appendingPathComponent("state/active.json")))
  }

  // 父进程先持久化本目标的“不确定”状态。管道断开、超时或回执不匹配均禁止点击。
  func requireReceipt(_ title: String) throws {
    let nonce = UUID().uuidString
    log("准备单次提交", ["会话": title, "nonce": nonce], code: "attempt")
    var channel = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    guard poll(&channel, 1, 5000) == 1, readLine() == "\(id) \(nonce)" else {
      throw Stop("未收到本次提交的持久化回执，停止操作")
    }
  }

  func validate(_ token: String) throws {
    let ids = targets.compactMap { $0.id?.lowercased() }
    guard id == token, UUID(uuidString: id) != nil, phase == "执行中", pid == getppid(),
      pid > 1, submissionProtocol == 1, ["now", "schedule"].contains(mode),
      (1...86400).contains(interval), (1...86400).contains(idle),
      deadline > epoch, deadline - epoch <= 86400, !targets.isEmpty,
      Set(targets.map { $0.title }).count == targets.count,
      ids.allSatisfy({ UUID(uuidString: $0) != nil }), Set(ids).count == ids.count,
      targets.allSatisfy({
        isConversationName($0.title) && $0.fingerprint.count == 64
          && $0.fingerprint.allSatisfy({ $0.isHexDigit })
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
    guard let live = try? Job.read(), live == job, live.pid == getppid()
    else { throw Stop("预约已取消或执行凭据失效") }
    try checkWindow(
      epoch: job.epoch, deadline: job.deadline, now: Date().timeIntervalSince1970,
      elapsed: ProcessInfo.processInfo.systemUptime - start, start: startWall,
      unchanged: baseline == activity())
  }

  // 与 Python 的取消操作使用同一把锁，已落盘的取消必须先于点击生效。
  func submit<T>(_ action: () throws -> T) throws -> T {
    guard job != nil else { throw Stop("非执行模式禁止提交") }
    let fd = open(home.appendingPathComponent("state/state.lock").path, O_RDONLY)
    guard fd >= 0 else { throw Stop("无法打开预约状态锁") }
    defer { close(fd) }
    // 跟踪终端也会瞬时持锁。只重试取锁，绝不重试操作本身。
    for _ in 0..<5 {
      if flock(fd, LOCK_SH | LOCK_NB) == 0 {
        try check()
        return try action()
      }
      guard errno == EWOULDBLOCK else { break }
      usleep(10000)
    }
    throw Stop("预约状态正在变更，已停止提交")
  }
}

enum Outcome { case ready, waiting, confirmed, uncertain, skipped }

struct Batch {
  var pending: [String]
  var results: [String: Outcome] = [:]
  var attempts = Set<String>()
  init(_ titles: [String]) { pending = titles }
  mutating func begin(_ title: String) throws {
    guard pending.contains(title), attempts.insert(title).inserted else { throw Stop("禁止重复或越界发送") }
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
  guard now >= epoch, now < deadline, elapsed >= 0, elapsed < deadline - start,
    now >= start + elapsed - 1
  else {
    throw Stop("已到截止时间或时钟异常，停止剩余发送")
  }
  guard unchanged else { throw Stop("检测到用户操作，停止剩余发送") }
}
