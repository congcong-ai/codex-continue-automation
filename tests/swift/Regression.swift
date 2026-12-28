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
  try check((try? batch.begin("未选中")) == nil, "不在本轮目标中的会话不能提交")
  batch.complete("甲", .waiting)
  try batch.begin("乙")
  try check((try? batch.begin("乙")) == nil, "结果尚未确认也不能再次提交")
  batch.complete("乙", .confirmed)
  try check(batch.pending == ["甲"] && (try? batch.begin("乙")) == nil, "等待目标独立轮询且不能重复提交")
  try check(measuredIdle([120, 61], held: false) == 61, "空闲时间以最近一次操作为准")
  try check(measuredIdle([120], held: true) == 0, "按住按键或鼠标时禁止认定空闲")
  try check(measuredIdle([120, .nan], held: false) == 0, "部分空闲数据无效时不放行")
  try check(!draftMatches("继续", expected: "继续", length: 3, rangeText: "继续吧"), "草稿长度冲突禁止发送")
  try check(!draftMatches("继续", expected: "继续", length: 2, rangeText: "停止"), "草稿范围冲突禁止发送")
  try check(!draftMatches("\n", expected: "继续", length: 2, rangeText: "继续"), "范围值不能替代空白草稿")
  try check(draftMatches("继续", expected: "继续", length: 2, rangeText: "继续"), "双重读取匹配")
  let attached = Node("AXWindow", children: [
    Node("AXGroup", sub: "AXLandmarkMain", children: [
      Node("AXGroup", children: [
        Node("AXTextArea", "随心输入", "继续"), Node("AXButton", "发送"), Node("AXButton", "移除附件")
      ])
    ])
  ])
  try check((try? ready(attached)) == nil, "纯文字匹配但有附件时拒绝发送")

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
  let banner = Node(
    "AXGroup", sub: "AXLandmarkBanner",
    children: [Node("AXGroup", children: [Node("AXPopUpButton", "普通对话")])])
  let chat = Node("AXWebArea", "普通对话", children: [
    banner, Node("AXTextArea", "主题"), Node("AXTextArea", "开始写作"),
    Node("AXTextArea", "询问 ChatGPT", "继续"),
  ])
  chat.trustedWeb = true
  let chatPage = Node("AXWindow", "ChatGPT", children: [chat])
  try check(isOrdinaryChat(chatPage, "普通对话"), "识别普通 ChatGPT 的横幅和输入区")
  try check(!isOrdinaryChat(chatPage, "其他会话"), "切换期间不能借用上个页面的横幅")
  try check((try? identity(chatPage)) == nil, "普通聊天横幅不能替代 Codex 工具栏")
  chat.children.append(Node("AXTextArea", "和 Codex 一起工作", "继续"))
  try check(!isOrdinaryChat(chatPage, "普通对话"), "混合输入区不能判定为普通对话")
  try check((try? identity(chatPage)) == nil, "即使出现 Codex 输入框也不降低身份要求")
  try check(try identity(page) == "甲", "固定应用窗口名按唯一内嵌应用页面及工具栏确认")
  let verified = try matchingRow(page, "甲", pinned: true)
  try check(isBusy(verified), "识别标题按钮兄弟节点中的运行状态")
  verified.rowContainer = nil
  try check(isBusy(try matchingRow(page, "甲", pinned: false)), "当前会话模式也检查同一行的运行标记")
  side.children.append(Node("AXButton", "乙", selected: true))
  try check((try? identity(page)) == nil, "拒绝与侧栏选中项冲突的当前标题")
  side.children.removeLast()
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
    (99.0, 0.0, true), (400, 1, true), (101, 300, true), (110, 10, false), (115, 20, true),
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
