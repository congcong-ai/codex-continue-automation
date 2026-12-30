import ApplicationServices
import Cocoa

func read(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
  var v: CFTypeRef?
  return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil
}
func readElement(_ e: AXUIElement, _ key: String) -> AXUIElement? {
  guard let value = read(e, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
  return (value as! AXUIElement)
}
// NSWorkspace 在没有常驻事件循环的 CLI 中可能缓存切换前的应用。
// 所有安全判断都直接查询系统 AX 焦点；读取失败时返回 nil，禁止猜测。
func frontmostApplication() -> NSRunningApplication? {
  guard let focused = readElement(AXUIElementCreateSystemWide(), "AXFocusedApplication") else { return nil }
  var pid: pid_t = 0
  guard AXUIElementGetPid(focused, &pid) == .success, pid > 0 else { return nil }
  return NSRunningApplication(processIdentifier: pid)
}

func windowFocusProblem(_ role: String?, listed: Bool) -> String? {
  switch role {
  case "AXWindow":
    return listed ? nil : "无法在 Codex 窗口列表中核验焦点窗口，请关闭临时面板后重试"
  case "AXApplication":
    return "macOS 辅助功能返回了应用对象（AXApplication），无法读取 Codex 窗口。请保存工作后重新登录 macOS，再重试"
  default:
    return "无法读取 Codex 焦点窗口，请打开主窗口、退出临时面板后重试"
  }
}

func reportedWindowLists(_ app: AXUIElement) -> [[AXUIElement]] {
  ["AXWindows", "AXChildren"].map {
    read(app, $0) as? [AXUIElement] ?? []
  }
}

func windowIsListed(_ focused: AXUIElement, in lists: [[AXUIElement]]) -> Bool {
  lists.joined().contains { CFEqual($0, focused) }
}

// CLI 在等待期间也处理系统事件，避免激活通知积压。
func pause(_ seconds: TimeInterval) {
  RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
}
// AX 在窗口切换时可能短暂读不到系统焦点。仅对读取失败有限重读；
// 一旦确认其它应用在前台，立即拒绝，不通过再次激活抢回焦点。
func requireFrontmost(
  _ expected: pid_t, probe: () -> pid_t? = { frontmostApplication()?.processIdentifier },
  wait: (TimeInterval) -> Void = pause
) throws {
  for attempt in 0..<11 {
    if let actual = probe() {
      guard actual == expected else {
        throw Failure("Codex 不在前台；当前前台进程 \(actual)，目标进程 \(expected)；为避免抢焦点未发送")
      }
      return
    }
    if attempt < 10 { wait(0.3) }
  }
  throw Failure("系统 AX 前台焦点连续读取失败（已重读 10 次）；未发送，请保持桌面解锁后重试")
}
func desktopProblem(_ session: [String: Any]?) -> String? {
  guard let session = session else { return "无法读取 macOS 图形会话状态" }
  if session["CGSSessionScreenIsLocked"] as? Bool == true { return "桌面已锁屏，请在本机解锁" }
  guard session[kCGSessionLoginDoneKey as String] as? Bool == true else {
    return "本机桌面尚未完成登录或已退出登录"
  }
  guard session[kCGSessionOnConsoleKey as String] as? Bool == true else {
    return "当前用户不在控制台图形会话，可能切换了用户或通过远程会话启动"
  }
  return nil
}
func requireInteractiveDesktop() throws {
  if let problem = desktopProblem(CGSessionCopyCurrentDictionary() as? [String: Any]) {
    throw Failure(problem)
  }
}
// 权限预检只查询系统信任状态，不读取聊天、不激活目标应用。
func checkAccessibilityPermission(prompt: Bool) throws {
  let trusted =
    prompt
    ? AXIsProcessTrustedWithOptions(
      [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    : AXIsProcessTrusted()
  let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
  log(
    "辅助功能权限检查",
    [
      "已授权": trusted, "程序路径": executable,
      "启动终端": ProcessInfo.processInfo.environment["TERM_PROGRAM"] ?? "未提供终端标识",
    ])
  guard trusted else {
    if prompt,
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      let opened = NSWorkspace.shared.open(url)
      log("辅助功能授权引导", ["已打开系统设置": opened])
    }
    print("请在 系统设置 → 隐私与安全性 → 辅助功能 中，开启实际运行命令的终端（例如 Terminal、iTerm 或 Codex）。")
    print("若系统列出 codex-continue，请开启它；需要手动添加时按 +、Command+Shift+G，输入：\(executable)")
    print("如果已经开启但仍失败，请移除对应旧条目后重新添加；重新编译或移动程序后可能需要重新授权。")
    print("授权后请回到同一个终端，重新运行 codex-continue.sh --check-permissions，通过后再预约。")
    throw Failure("缺少辅助功能权限；尚未建立预约，也未发送消息。授权必须由你在系统设置中完成")
  }
}
extension ProcessInfo {
  var machineArchitecture: String {
    var info = utsname()
    uname(&info)
    return withUnsafePointer(to: &info.machine) {
      $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }
  }
}

let inputEvents: [CGEventType] = [
  .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
  .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged,
  .otherMouseDragged, .scrollWheel,
]
func idleSeconds() -> Double {
  // 按住鼠标或修饰键不一定持续产生新事件，仍属于正在操作。
  let flags = CGEventSource.flagsState(.hidSystemState)
  let held = !flags.intersection([.maskCommand, .maskControl, .maskShift, .maskAlternate]).isEmpty
    || [CGMouseButton.left, .right, .center].contains {
      CGEventSource.buttonState(.hidSystemState, button: $0)
    }
  let times = inputEvents.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
  return measuredIdle(times, held: held)
}
func measuredIdle(_ times: [Double], held: Bool) -> Double {
  guard !held, times.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return 0 }
  return times.min() ?? 0
}
func activity() -> [UInt32] {
  inputEvents.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) }
}
