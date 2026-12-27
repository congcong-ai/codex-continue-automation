import ApplicationServices
import Cocoa

struct Ready {
  let input: Node
  let button: Node
  let scope: Node
}
func ready(_ root: Node, allowDisabledSend: Bool = false) throws -> Ready {
  let mains = root.all.filter { $0.sub == "AXLandmarkMain" }
  guard mains.count == 1 else { throw Failure("主内容区域不唯一") }
  let main = mains[0]
  let input = try one(
    main.all.filter { $0.role == "AXTextArea" && composerNames.contains($0.title) },
    "消息 composer 不唯一")
  guard exact(input.value) else { throw Failure("composer 草稿不是恰好为继续") }
  guard input.enabled else { throw Failure("composer 被禁用或状态无法读取") }
  if let element = input.e, !liveDraftMatches(element, expected: input.value) {
    throw Failure("输入框的草稿读取结果不一致")
  }
  var parent = input.parent
  var scope: Node?
  while let p = parent, p !== main {
    if p.all.contains(where: {
      $0.role == "AXButton" && (sendNames.contains($0.title) || stopNames.contains($0.title))
    }) {
      scope = p
      break
    }
    parent = p.parent
  }
  guard let scope = scope else { throw Failure("composer 周围没有可确认的发送按钮") }
  guard !scope.all.contains(where: hasAttachment) else { throw Failure("发送区域包含附件，跳过") }
  guard !scope.all.contains(where: { $0.role == "AXButton" && stopNames.contains($0.title) }) else {
    throw Failure("会话正在执行或显示排队按钮")
  }
  guard scope.all.filter({ $0.role == "AXTextArea" }).count == 1 else {
    throw Failure("发送区域有多个文本框")
  }
  let button = try one(
    scope.all.filter { $0.role == "AXButton" && sendNames.contains($0.title) }, "发送按钮不唯一")
  guard button.enabledKnown else { throw Failure("发送按钮状态无法读取") }
  guard allowDisabledSend || button.enabled else { throw Failure("发送按钮不可用") }
  return Ready(input: input, button: button, scope: scope)
}
// 标题先更新不代表该会话的草稿与发送区域已经恢复。诊断和执行共用相同的重读逻辑。
func settledComposerPage(
  _ title: String, initial: Node,
  capture: () throws -> Node, wait: (TimeInterval) -> Void = { pause($0) }
) throws -> Node {
  var page = initial
  // 部分版本将输入框放在“对话”区域内，轻量快照会剪掉整个区域。
  // 仅在未找到输入框时补取完整快照，保留身份、唯一性和草稿检查。
  if !page.all.contains(where: { $0.role == "AXTextArea" && composerNames.contains($0.title) }) {
    guard try identity(page) == title else { throw Failure("等待输入框恢复期间会话身份改变，禁止操作") }
    page = try capture()
  }
  // 这里只等待切换时的空输入框和占位文字。禁用按钮由整轮队列处理。
  for delay in [0.25, 0.5, 1.0] {
    guard try identity(page) == title else { throw Failure("等待输入框恢复期间会话身份改变，禁止操作") }
    let inputs = page.all.filter { $0.role == "AXTextArea" && composerNames.contains($0.title) }
    guard inputs.count == 1 else { break }
    let text = inputs[0].value.trimmingCharacters(in: .whitespacesAndNewlines)
    if !text.isEmpty && !composerNames.contains(text) { break }
    wait(delay)
    page = try capture()
  }
  guard try identity(page) == title else { throw Failure("等待输入框恢复期间会话身份改变，禁止操作") }
  return page
}

func waitForReadyTarget(
  _ title: String, initial: Node, allowDisabledSend: Bool = false,
  capture: () throws -> Node, wait: (TimeInterval) -> Void = { pause($0) }
) throws -> Ready {
  let page = try settledComposerPage(title, initial: initial, capture: capture, wait: wait)
  return try ready(page, allowDisabledSend: allowDisabledSend)
}

func hasAttachment(_ node: Node) -> Bool {
  if node.role == "AXAttachment" { return true }
  guard node.role == "AXButton" else { return false }
  let name = node.title.lowercased()
  return ["移除附件", "删除附件", "移除文件", "移除图片", "remove attachment", "remove file", "remove image"]
    .contains(where: { name.hasPrefix($0) })
}

// 范围接口只用于否决冲突，不能用它替代 AXValue，也不记录正文。
func textInRange(_ element: AXUIElement, length: Int) -> String? {
  guard length > 0, length <= 32 else { return nil }
  var range = CFRange(location: 0, length: length)
  var raw: CFTypeRef?
  guard let value = AXValueCreate(.cfRange, &range),
    AXUIElementCopyParameterizedAttributeValue(
      element, kAXStringForRangeParameterizedAttribute as CFString, value, &raw) == .success
  else { return nil }
  return raw as? String
}

func draftMatches(_ text: String, expected: String, length: Int?, rangeText: String?) -> Bool {
  exact(text) && text == expected && (length == nil || length == text.utf16.count)
    && (rangeText == nil || rangeText == text)
}

func liveDraftMatches(_ input: AXUIElement, expected: String) -> Bool {
  guard let text = read(input, "AXValue") as? String else { return false }
  let length = read(input, "AXNumberOfCharacters") as? Int
  return draftMatches(
    text, expected: expected, length: length,
    rangeText: length.flatMap { textInRange(input, length: $0) })
}

func draftState(_ text: String) -> String {
  if text.isEmpty { return "空字符串" }
  if text.allSatisfy({ $0.isNewline }) { return "仅换行" }
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  if trimmed.isEmpty { return "仅空白" }
  if composerNames.contains(trimmed) { return "占位文字" }
  return exact(text) ? "匹配" : "其他内容"
}

func composerDiagnostics(_ n: Node) -> [String: Any] {
  var fields: [String: Any] = [
    "标签": n.title, "恰好继续": exact(n.value), "可用": n.enabled, "字符数": n.value.count,
    "仅空白": n.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
    "值状态": draftState(n.value),
  ]
  guard let element = n.e, composerNames.contains(n.title) else { return fields }
  if let current = read(element, "AXValue") as? String {
    fields["值重读一致"] = current == n.value
  } else {
    fields["值状态"] = "无法读取"
  }
  guard let length = read(element, "AXNumberOfCharacters") as? Int, length >= 0 else {
    return fields
  }
  fields["系统字符数"] = length
  if let text = textInRange(element, length: length) {
    fields["范围状态"] = draftState(text)
    fields["范围与值一致"] = text == n.value
  }
  return fields
}
