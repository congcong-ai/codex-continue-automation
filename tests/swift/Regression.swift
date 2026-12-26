import Foundation

func regressionTests() throws {
  func check(_ ok: Bool, _ name: String) throws {
    guard ok else { throw Failure("测试失败：\(name)") }
    log("测试通过", ["项目": name])
  }
  for args in [
    ["--run-now", "--expect-title", "甲"], ["--run-now", "--self-test"],
    ["--test", "--current-only"], ["--preflight", "--expect-title", "甲"],
    ["--inspect", "--pinned-title", "甲"],
  ] {
    try check((try? Arguments(args)) == nil, "拒绝非法参数 " + args.joined(separator: " "))
  }
  let unpin = Node("AXButton", "取消置顶聊天")
  let direct = Node("AXGroup", children: [Node("AXButton", "甲"), unpin])
  try check(pinnedTarget(direct) == nil, "不能将取消置顶按钮作为会话入口")
  let hist = [digest("旧消息")]
  try check(
    !appendedContinue(hist, [digest("继续")] + hist) && appendedContinue(hist, hist + [digest("继续")]),
    "只接受历史尾部追加")
  try check(history(Node("AXGroup", "对话", sub: "AXLandmarkRegion")) == nil, "空历史不能确认身份")
  var batch = Batch(["甲", "乙"])
  batch.complete("甲", .waiting)
  try batch.begin("乙")
  batch.complete("乙", .confirmed)
  try check(batch.pending == ["甲"] && (try? batch.begin("乙")) == nil, "等待目标独立轮询且不能重复提交")

  let sidebarTitle = Node("AXButton", "甲", selected: false)
  let busy = Node("AXGroup", "处理中", sub: "AXApplicationStatus")
  let grouped = Node("AXGroup", "甲", children: [sidebarTitle, busy, Node("AXButton", "取消置顶聊天")])
  let row = Node("AXGroup", children: [grouped])
  let section = Node(
    "AXGroup", children: [Node("AXButton", "置顶"), Node("AXList", children: [row])])
  let side = Node(
    "AXGroup", sub: "AXLandmarkComplementary",
    children: [Node("AXGroup", "应用导航", sub: "AXLandmarkNavigation"), section])
  let toolbar = Node("AXToolbar", "聊天工具栏", children: [Node("AXPopUpButton", "甲")])
  let web = Node("AXWebArea", "甲", children: [toolbar, side])
  web.trustedWeb = true
  let page = Node("AXWindow", "ChatGPT", children: [web])
  try check(try identity(page) == "甲", "固定应用窗口名按唯一内嵌应用页面及工具栏确认")
  let verified = try matchingRow(page, "甲", pinned: true)
  try check(isBusy(verified), "识别标题按钮兄弟节点中的运行状态")
  let old = try Target(page, row: verified, messages: hist, pinned: true)
  let changed = try Target(page, row: verified, messages: [digest("新消息")], pinned: true)
  try check(old != changed, "同名会话历史变化拒绝复用")
  let uuid = UUID().uuidString
  verified.stableID = conversationID("app://-/local/" + uuid)
  let withID = try Target(page, row: verified, messages: hist, pinned: true)
  try check(withID.id == uuid && withID != old && conversationID("普通控件") == nil, "优先核验明确的会话标识")
  web.stableID = UUID().uuidString
  try check(
    (try? Target(page, row: verified, messages: hist, pinned: true)) == nil, "窗口与行的会话标识冲突时拒绝")
  side.children.append(Node("AXButton", "甲", selected: true))
  try check((try? matchingRow(page, "甲", pinned: true)) == nil, "不能将选中的同名非置顶会话当成目标")
  side.children.removeLast()
  side.children.removeLast()
  try check((try? matchingRow(page, "甲", pinned: true)) == nil, "置顶分组消失时绝不降级")
  for (now, elapsed, unchanged) in [
    (99.0, 0.0, true), (400, 1, true), (101, 300, true), (110, 10, false),
  ] {
    try check(
      (try? checkWindow(
        epoch: 100, deadline: 400, now: now, elapsed: elapsed, start: 100, unchanged: unchanged))
        == nil, "拒绝超时、回拨或用户介入的执行")
  }
  try check(
    (try? checkWindow(
      epoch: 100, deadline: 400, now: 399, elapsed: 299, start: 100, unchanged: true)) != nil,
    "有效期内且用户没有操作可以继续")
  let unknown = Node(
    "AXGroup", "对话", sub: "AXLandmarkRegion",
    children: [
      Node("AXHeading", "你说："), Node("AXGroup", children: [Node("AXButton", "未知操作")]),
      Node("AXGroup", children: [Node("AXStaticText", "", "继续")]),
    ])
  try check(history(unknown) == nil, "禁止绕过未知正文控件匹配后续消息组")
}
