import ApplicationServices
import Cocoa

final class Session {
  let args: Arguments
  let gate: Guardrail
  let app: NSRunningApplication
  let ax: AXUIElement
  let caller: NSRunningApplication?
  var window: AXUIElement!
  var original: Target?
  var canRestore = false

  init(_ args: Arguments) throws {
    self.args = args
    gate = Guardrail(job: args.job)
    try gate.check()
    try requireInteractiveDesktop()
    guard AXIsProcessTrusted() else { throw Stop("缺少辅助功能权限") }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
    guard apps.count == 1 else { throw Stop("未找到唯一的 com.openai.codex 进程") }
    app = apps[0]
    caller = NSWorkspace.shared.frontmostApplication
    ax = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 1)
  }
  func hasBoundWindowFocus() -> Bool {
    guard let window, let focused = readElement(ax, "AXFocusedWindow"),
      CFEqual(focused, window)
    else { return false }
    return read(focused, "AXRole") as? String == "AXWindow"
  }

  func safety() throws {
    try gate.check()
    do {
      try requireInteractiveDesktop()
      guard !app.isTerminated, AXIsProcessTrusted() else { throw Stop("应用退出或权限失效") }
      if !args.inspect {
        try requireFrontmost(app.processIdentifier)
        if window != nil, !hasBoundWindowFocus() {
          throw Stop("焦点窗口已变化或无法读取")
        }
      }
    } catch { throw Stop("\(error)") }
    try gate.check()
  }
  func capture(_ history: Bool) throws -> Node {
    for attempt in 0..<3 {
      try safety()
      do { return try snapshot(window, includeHistory: history) } catch {
        if attempt == 2 { throw Stop("无法读取窗口快照：\(error)") }
        pause(0.2)
      }
    }
    throw Stop("窗口不可读")
  }
  func press(_ node: Node, expand: Bool = false) throws {
    guard !args.inspect, let e = node.e, read(e, "AXRole") as? String == "AXButton",
      read(e, "AXTitle") as? String == node.title,
      read(e, "AXEnabled") as? Bool == true
    else { throw Failure("按钮已变化或禁用") }
    if expand {
      if pinnedSectionNames.contains(node.title) {
        guard read(e, "AXExpanded") as? Bool == false else { throw Stop("无法确认折叠状态") }
      } else if !["显示侧边栏", "Show sidebar"].contains(node.title) {
        throw Stop("未知展开操作")
      }
    } else {
      guard isConversationName(node.title), node.rowContainer != nil else {
        throw Stop("禁止点击未绑定的会话控件")
      }
    }
    try safety()
    guard AXUIElementPerformAction(e, kAXPressAction as CFString) == .success else {
      throw Failure("界面操作失败")
    }
  }

  func bindWindow() throws -> AXUIElement {
    var retries = 6
    while true {
      try safety()
      let focused = readElement(ax, "AXFocusedWindow")
      let role = focused.flatMap { read($0, "AXRole") as? String }
      let lists = reportedWindowLists(ax)
      let listed = focused.map { windowIsListed($0, in: lists) } ?? false
      let problem = windowFocusProblem(role, listed: listed)
      if let focused, problem == nil { return focused }
      guard retries > 0 else {
        log("焦点窗口诊断", [
          "焦点角色": role ?? "不可读",
          "AXWindows 条目数": lists[0].count, "AXChildren 条目数": lists[1].count,
        ])
        throw Stop(problem ?? "无法读取 Codex 焦点窗口")
      }
      retries -= 1
      pause(0.3)
    }
  }

  func open() throws -> Node {
    if let job = args.job, job.mode == "schedule" {
      let idle = idleSeconds()
      guard idle.isFinite, idle >= Double(job.idle) else { throw Stop("桌面不再空闲，停止执行") }
    }
    try gate.check()
    for key in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
      _ = AXUIElementSetAttributeValue(ax, key as CFString, kCFBooleanTrue)
    }
    try gate.check()
    if !args.inspect { app.activate() }
    pause(1)
    window = try bindWindow()
    log("运行环境", ["架构": ProcessInfo.processInfo.machineArchitecture])
    var page = try capture(false)
    for _ in 0..<4 where !page.all.contains(where: { $0.sub == "AXLandmarkMain" }) {
      pause(0.4)
      page = try capture(false)
    }
    guard !args.inspect else { return page }
    let expanded = try revealSidebar(
      page, capture: { try self.capture(false) }, perform: { try self.press($0, expand: true) })
    if args.current { return expanded }
    let (loaded, _) = try readPinnedPage(
      expanded, retries: 5, capture: { try self.capture(false) },
      expand: { try self.press($0, expand: true) })
    _ = try checkedPins(loaded)
    return loaded
  }
  func restore() {
    guard !args.inspect, canRestore, (try? safety()) != nil else { return }
    if let original = original, let page = try? capture(false),
      (try? identity(page)) != original.title,
      let row = try? matchingRow(page, original.title, pinned: true),
      row.stableID == original.id
    {
      try? press(row)
    }
    if let caller = caller, caller.processIdentifier != app.processIdentifier, !caller.isTerminated,
      (try? safety()) != nil
    {
      _ = caller.activate()
      for _ in 0..<10 where frontmostApplication()?.processIdentifier != caller.processIdentifier {
        pause(0.1)
      }
      log("返回启动应用", ["成功": frontmostApplication()?.processIdentifier == caller.processIdentifier])
    }
  }
  func inspect(_ page: Node) throws -> Int32 {
    let p = pins(page)
    log(
      "置顶识别",
      ["原因": p.reason, "数量": p.rows.count, "含稳定标识": p.rows.filter { $0.stableID != nil }.count])
    var full = try capture(true)
    if let title = try? identity(full) {
      if let expected = args.expected {
        guard title == expected else { throw Failure("当前会话不符合限定标题") }
        _ = try matchingRow(full, title, pinned: false)
        full = try settledComposerPage(title, initial: full, capture: { try self.capture(true) })
        _ = try matchingRow(full, title, pinned: false)
      }
      log("当前活动会话", ["标题": title, "用户继续消息数": userMessages(full)])
      if args.preflight { log("检查通过", ["项目": "只读诊断目标", "详情": "当前会话可可靠识别"], code: "inspect_ready") }
    } else if args.preflight || args.current {
      throw Failure("无法确认当前会话")
    }
    for n in full.all where n.role == "AXTextArea" {
      log("输入框", composerDiagnostics(n))
    }
    do {
      _ = try ready(full)
      log("当前提交条件满足，未发送")
    } catch { log("当前提交条件不满足", ["原因": "\(error)"]) }
    return 0
  }

  func select(_ title: String, expected: Target?) throws -> Node {
    var page = try capture(false)
    let row = try matchingRow(page, title, pinned: !args.current)
    guard !isBusy(row) else { throw Failure("侧边栏显示任务运行中") }
    if let id = expected?.id, let actual = row.stableID, id != actual { throw Failure("会话 ID 已变化") }
    if (try? identity(page)) != title {
      guard !args.current else { throw Failure("当前会话已变化") }
      try press(row)
      var checkedBanner = false
      for _ in 0..<5 {
        pause(0.35)
        page = try capture(false)
        if !checkedBanner, hasConversationBanner(page, title) {
          checkedBanner = true
          page = try capture(true)
          if isOrdinaryChat(page, title) { throw Failure(ordinaryChatReason) }
        }
        if (try? identity(page)) == title { break }
      }
    }
    guard try identity(page) == title else { throw Failure("切换后未能确认会话") }
    _ = try matchingRow(page, title, pinned: !args.current)
    return page
  }

  func verify(_ page: Node, _ title: String, expected: Target?) throws -> (Target, Ready, [String])
  {
    let row = try matchingRow(page, title, pinned: !args.current)
    guard !isBusy(row) else { throw Failure("侧边栏显示任务运行中") }
    let composer = try ready(page, allowDisabledSend: args.mode != "--test")
    guard let messages = history(page) else { throw Failure("用户消息历史为空或存在无法确认的正文") }
    let actual = try Target(page, row: row, messages: messages, pinned: !args.current)
    guard expected == nil || expected == actual else { throw Failure("目标 ID、置顶状态或历史摘要发生变化") }
    try safety()
    return (actual, composer, messages)
  }

  func process(_ title: String, expected: Target?, batch: inout Batch) throws -> Outcome {
    let lightweight = try select(title, expected: expected)
    _ = try waitForReadyTarget(
      title, initial: lightweight, allowDisabledSend: args.mode != "--test",
      capture: { try self.capture(true) })
    let (actual, first, baseline) = try verify(capture(true), title, expected: expected)
    guard let job = args.job else {
      log(
        "目标识别通过，未发送", ["会话": title, "目标": actual.record, "发送按钮可用": first.button.enabled],
        code: "target_ready")
      return .ready
    }
    if !first.button.enabled { return .waiting }
    pause(0.2)
    let finalPage = try capture(true)
    let (bound, composer, before) = try verify(finalPage, title, expected: actual)
    guard before == baseline, bound == actual else { throw Failure("历史基线不稳定") }
    if !composer.button.enabled { return .waiting }
    try safety()
    guard let input = composer.input.e, let button = composer.button.e,
      read(input, "AXRole") as? String == "AXTextArea", read(input, "AXEnabled") as? Bool == true,
      liveDraftMatches(input, expected: composer.input.value),
      read(button, "AXRole") as? String == "AXButton",
      read(button, "AXTitle") as? String == composer.button.title,
      read(button, "AXEnabled") as? Bool == true, let source = try titleSource(finalPage).e,
      read(source, "AXTitle") as? String == title
    else { throw Failure("提交前最后检查失败") }
    try safety()
    try batch.begin(title)
    try job.requireReceipt(title)
    let refreshed = try capture(true)
    let (_, current, messages) = try verify(refreshed, title, expected: bound)
    guard before == messages, let currentButton = current.button.e, CFEqual(button, currentButton),
      let currentInput = current.input.e, CFEqual(input, currentInput)
    else { throw Stop("提交前会话历史或输入区域已变化") }
    try safety()
    guard liveDraftMatches(input, expected: composer.input.value),
      read(input, "AXEnabled") as? Bool == true,
      read(button, "AXTitle") as? String == composer.button.title,
      read(button, "AXEnabled") as? Bool == true, read(source, "AXTitle") as? String == title
    else { throw Stop("提交瞬间界面已变化，停止操作") }
    let result = try gate.submit {
      guard frontmostApplication()?.processIdentifier == app.processIdentifier,
        hasBoundWindowFocus(),
        read(source, "AXTitle") as? String == title,
        read(input, "AXValue") as? String == composer.input.value,
        read(button, "AXTitle") as? String == composer.button.title,
        read(button, "AXEnabled") as? Bool == true
      else { throw Stop("提交时焦点或会话发生变化，停止操作") }
      try gate.check()
      return AXUIElementPerformAction(button, kAXPressAction as CFString)
    }
    log("操作已触发", ["会话": title, "AX返回码": result.rawValue])
    for _ in 0..<12 {
      pause(0.25)
      let after = try capture(true)
      guard (try? identity(after)) == title else { break }
      let row = try matchingRow(after, title, pinned: actual.pinned)
      guard
        let messages = history(after),
        let updated = try? Target(after, row: row, messages: messages, pinned: actual.pinned),
        updated.id == actual.id
      else { break }
      if result == .success, appendedContinue(before, messages) {
        log("已确认界面历史末尾新增用户消息", ["会话": title], code: "confirmed")
        return .confirmed
      }
    }
    log("结果不确定，不重发", ["会话": title], code: "uncertain")
    return .uncertain
  }
  func run() throws -> Int32 {
    defer { restore() }
    canRestore = true
    let initial = try open()
    if args.inspect { return try inspect(initial) }
    if !args.current, let name = try? identity(initial),
      let row = try? matchingRow(initial, name, pinned: true),
      let full = try? capture(true), let messages = history(full)
    {
      original = try? Target(full, row: row, messages: messages, pinned: true)
    }
    let targets: [String]
    if let job = args.job {
      targets = job.targets.map { $0.title }
    } else if let expected = args.expected {
      targets = [expected]
    } else if !args.pinned.isEmpty {
      targets = args.pinned
    } else {
      targets = try checkedPins(initial).rows.map { $0.title }.reduce(into: []) {
        if !$0.contains($1) { $0.append($1) }
      }
    }
    var batch = Batch(targets)
    var failure: String?
    do {
      while !batch.pending.isEmpty {
        let round = batch.pending
        for (index, title) in round.enumerated() {
          try safety()
          log("正在检查", ["序号": index + 1, "数量": round.count, "会话": title], code: "progress")
          do {
            let expected = args.job?.targets.first { $0.title == title }
            let result = try process(title, expected: expected, batch: &batch)
            batch.complete(title, result)
            if result == .waiting { log("等待发送按钮恢复", ["会话": title], code: "waiting") }
          } catch let error as Failure {
            try safety()
            if batch.attempts.contains(title) {
              batch.complete(title, .uncertain)
              log("结果不确定，不重发", ["会话": title], code: "uncertain")
            } else {
              batch.complete(title, .skipped)
              let reason = error.description == ordinaryChatReason ? "non_codex"
                : (error.description == "composer 草稿不是恰好为继续" ? "draft" : "ineligible")
              log(
                "跳过",
                [
                  "会话": title, "原因": error.description,
                  "reason": reason,
                ], code: "skipped")
            }
          }
        }
        guard !batch.pending.isEmpty, let job = args.job else { break }
        let next = ProcessInfo.processInfo.systemUptime + Double(job.interval)
        while ProcessInfo.processInfo.systemUptime < next {
          try safety()
          pause(0.25)
        }
      }
    } catch {
      canRestore = false
      failure = "\(error)"
      log("停止整轮", ["原因": failure!], code: "fatal")
    }
    let uncertain = batch.count(.uncertain)
    let confirmed = batch.count(.confirmed)
    let checked = batch.count(.ready)
    let skipped = targets.count - confirmed - uncertain - checked
    log(
      "一次执行结束",
      [
        "总数": targets.count, "已尝试数": batch.attempts.count, "已确认提交数": confirmed, "不确定数": uncertain,
        "跳过数": skipped, "预检通过数": checked,
      ], code: "summary")
    if uncertain > 0 { return 4 }
    if failure != nil { return 2 }
    if args.job == nil { return checked > 0 ? 0 : 3 }
    return confirmed == 0 ? 3 : (skipped > 0 ? 6 : 0)
  }
}
