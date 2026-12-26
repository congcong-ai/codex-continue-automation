import Foundation

struct Arguments {
  let mode: String
  var pinned: [String] = []
  var expected: String?
  var job: Job?
  var current: Bool { expected != nil }
  var inspect: Bool { ["--inspect", "--preflight-inspect"].contains(mode) }
  var preflight: Bool { ["--preflight", "--preflight-inspect"].contains(mode) }
  init(_ args: [String]) throws {
    guard let first = args.first else { throw Failure("请使用 codex-continue.sh 入口") }
    mode = first
    if first == "--execute" && args.count == 2 {
      let active = try Job.read()
      try active.validate(args[1])
      job = active
      if !active.targets[0].pinned { expected = active.targets[0].title }
      return
    }
    if [
      "--check-desktop", "--self-test", "--request-permissions", "--check-permissions",
      "--preflight-inspect", "--idle",
    ].contains(mode), args.count == 1 {
      return
    }
    guard ["--inspect", "--test", "--preflight"].contains(mode) else {
      throw Failure("模式无效或冲突。立即执行须通过 codex-continue.sh --run-now")
    }
    var rest = args.dropFirst()
    if rest.count == 3, rest.first == "--current-only", rest.dropFirst().first == "--expect-title",
      let name = rest.last, isConversationName(name), !name.hasPrefix("--")
    {
      expected = name
      return
    }
    while !rest.isEmpty {
      guard !inspect, rest.removeFirst() == "--pinned-title", let name = rest.popFirst(),
        !name.hasPrefix("--"), isConversationName(name)
      else { throw Failure("无效或冲突的会话参数") }
      if !pinned.contains(name) { pinned.append(name) }
    }
  }
}
