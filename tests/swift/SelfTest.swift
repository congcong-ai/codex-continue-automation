import ApplicationServices
import Cocoa

func selfTest() throws {
  func check(_ ok: Bool, _ name: String) throws {
    guard ok else { throw Failure("测试失败：\(name)") }
    log("测试通过", ["项目": name])
  }
  let desktop: [String: Any] = [
    kCGSessionOnConsoleKey as String: true, kCGSessionLoginDoneKey as String: true,
    "CGSSessionScreenIsLocked": false,
  ]
  try check(desktopProblem(desktop) == nil, "已登录未锁屏的控制台桌面可用")
  var locked = desktop
  locked["CGSSessionScreenIsLocked"] = true
  try check(desktopProblem(locked)?.contains("已锁屏") == true, "锁屏原因单独报告")
  var loggedOut = desktop
  loggedOut[kCGSessionLoginDoneKey as String] = false
  try check(desktopProblem(loggedOut)?.contains("退出登录") == true, "未完成登录原因单独报告")
  var remote = desktop
  remote[kCGSessionOnConsoleKey as String] = false
  try check(
    desktopProblem(remote)?.contains("控制台") == true && desktopProblem(nil) != nil, "非控制台或会话不可读拒绝操作")
  var focusReads = 0
  var focusWaits = 0
  try requireFrontmost(
    42,
    probe: {
      focusReads += 1
      return focusReads < 3 ? nil : 42
    }, wait: { _ in focusWaits += 1 })
  try check(focusReads == 3 && focusWaits == 2, "系统焦点短暂不可读时有限重读后通过")
  focusReads = 0
  focusWaits = 0
  do {
    try requireFrontmost(
      42,
      probe: {
        focusReads += 1
        return 99
      }, wait: { _ in focusWaits += 1 })
    throw Failure("测试失败：其它应用在前台仍通过")
  } catch let e as Failure {
    try check(
      !e.description.hasPrefix("测试失败") && focusReads == 1 && focusWaits == 0, "真实切换到其它应用立即拒绝，不抢焦点")
  }
  focusReads = 0
  focusWaits = 0
  do {
    try requireFrontmost(
      42,
      probe: {
        focusReads += 1
        return nil
      }, wait: { _ in focusWaits += 1 })
    throw Failure("测试失败：持续无法读取焦点仍通过")
  } catch let e as Failure {
    try check(
      e.description.contains("连续读取失败") && focusReads == 11 && focusWaits == 10,
      "持续无法读取系统焦点时明确拒绝且有界退出")
  }
  focusReads = 0
  do {
    try requireFrontmost(
      42,
      probe: {
        focusReads += 1
        return focusReads == 1 ? nil : 99
      }, wait: { _ in })
    throw Failure("测试失败：重读时切到其它应用仍通过")
  } catch let e as Failure {
    try check(!e.description.hasPrefix("测试失败") && focusReads == 2, "重读期间确认其它前台应用时立即拒绝")
  }
  let focusedReference = AXUIElementCreateApplication(42)
  let otherReference = AXUIElementCreateApplication(99)
  try check(
    windowFocusProblem("AXWindow", listed: windowIsListed(focusedReference, in: [[focusedReference], []])) == nil
      && windowFocusProblem("AXWindow", listed: windowIsListed(focusedReference, in: [[], [focusedReference]])) == nil,
    "焦点确认为窗口时可由任一窗口列表核验")
  try check(
    windowFocusProblem("AXWindow", listed: windowIsListed(focusedReference, in: [[otherReference], []])) != nil,
    "窗口列表只有其它窗口时拒绝选择")
  try check(
    windowFocusProblem("AXApplication", listed: true)?.contains("重新登录 macOS") == true
      && windowFocusProblem(nil, listed: false) != nil,
    "应用对象重复出现在窗口列表时仍拒绝并报告系统异常")
  try check(exact(" \n继续\t") && !exact("继续吧") && !exact(""), "草稿精确匹配")
  let history = Node("AXGroup", "", children: [Node("AXStaticText", "", "继续")])
  do {
    _ = try ready(history)
    throw Failure("测试失败：历史误识别")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "历史继续不能作为草稿") }
  let row = Node("AXButton", "测试会话", children: [Node("AXButton", "取消置顶聊天")])
  let list = Node("AXList", children: [Node("AXGroup", children: [row])])
  let section = Node("AXGroup", children: [Node("AXButton", "置顶"), list])
  let root = Node(
    "AXWindow",
    children: [
      Node(
        "AXGroup", sub: "AXLandmarkComplementary",
        children: [Node("AXGroup", "应用导航", sub: "AXLandmarkNavigation"), section])
    ])
  try check(pins(root).reliable && pins(root).rows.count == 1, "明确置顶状态")
  let outlineRow = Node(
    "AXGroup", children: [Node("AXButton", "升级会话", children: [Node("AXButton", "取消置顶聊天")])])
  let outline = Node("AXOutline", children: [outlineRow])
  let renamedSection = Node("AXGroup", children: [Node("AXButton", "Pinned"), outline])
  let renamedSidebar = Node(
    "AXGroup", sub: "AXLandmarkComplementary",
    children: [Node("AXGroup", "Codex 导航", sub: "AXLandmarkNavigation"), renamedSection])
  let renamedRoot = Node("AXWindow", children: [renamedSidebar])
  try check(
    sidebars(renamedRoot).count == 1 && pins(renamedRoot).reliable
      && pins(renamedRoot).rows.first?.title == "升级会话", "升级后导航标题变化及 AXOutline 置顶列表仍可识别")
  let tableRow = Node(
    "AXGroup", children: [Node("AXButton", "表格目标", children: [Node("AXButton", "取消置顶聊天")])])
  let tableSection = Node(
    "AXGroup", children: [Node("AXButton", "Pinned"), Node("AXTable", children: [tableRow])])
  let tableRoot = Node(
    "AXWindow",
    children: [
      Node(
        "AXGroup", sub: "AXLandmarkComplementary",
        children: [Node("AXGroup", "主导航", sub: "AXLandmarkNavigation"), tableSection])
    ])
  try check(
    pins(tableRoot).reliable && pins(tableRoot).rows.first?.title == "表格目标",
    "AXTable 置顶列表仍逐行验证取消置顶标记")
  let unrelatedNavigation = Node(
    "AXGroup", sub: "AXLandmarkComplementary",
    children: [Node("AXGroup", "其它导航", sub: "AXLandmarkNavigation"), Node("AXButton", "首页")])
  let multipleRegions = Node("AXWindow", children: [unrelatedNavigation, renamedSidebar])
  try check(
    sidebars(multipleRegions).count == 1 && pins(multipleRegions).reliable, "多个导航区域中只选含明确置顶分组的侧栏")
  let landmarklessSidebar = Node(
    "AXGroup", sub: "AXLandmarkComplementary", children: [renamedSection])
  let landmarklessRoot = Node("AXWindow", children: [landmarklessSidebar])
  try check(
    sidebars(landmarklessRoot).count == 1 && pins(landmarklessRoot).reliable, "互补区域缺少导航标记时按唯一置顶分组识别"
  )
  let secondPinnedRow = Node("AXButton", "其它目标", children: [Node("AXButton", "取消置顶聊天")])
  let secondPinned = Node(
    "AXGroup", sub: "AXLandmarkComplementary",
    children: [
      Node("AXGroup", "另一个导航", sub: "AXLandmarkNavigation"),
      Node(
        "AXGroup",
        children: [
          Node("AXButton", "Pinned"),
          Node("AXList", children: [Node("AXGroup", children: [secondPinnedRow])]),
        ]),
    ])
  let ambiguousSidebar = Node("AXWindow", children: [renamedSidebar, secondPinned])
  try check(
    sidebars(ambiguousSidebar).count == 2 && !pins(ambiguousSidebar).reliable, "多个候选置顶侧栏仍拒绝自动选择")
  let groupedTitle = Node("AXButton", "新版会话")
  let groupedRow = Node(
    "AXGroup",
    children: [
      Node(
        "AXGroup", "新版会话",
        children: [
          groupedTitle,
          Node("AXGroup", children: [Node("AXButton", "取消置顶聊天"), Node("AXButton", "更多")]),
        ])
    ])
  let groupedList = Node("AXList", children: [groupedRow])
  let groupedRoot = Node(
    "AXWindow",
    children: [
      Node(
        "AXGroup", sub: "AXLandmarkComplementary",
        children: [
          Node("AXGroup", "应用导航", sub: "AXLandmarkNavigation"),
          Node("AXGroup", children: [Node("AXButton", "置顶"), groupedList]),
        ])
    ])
  try check(
    pins(groupedRoot).reliable && pins(groupedRoot).rows.first === groupedTitle, "新版分组置顶行可识别并绑定标题按钮"
  )
  let duplicateGroupedRow = Node(
    "AXGroup",
    children: [
      Node(
        "AXGroup", "新版会话",
        children: [
          Node("AXButton", "新版会话"), Node("AXGroup", children: [Node("AXButton", "取消置顶聊天")]),
        ])
    ])
  groupedList.children.append(duplicateGroupedRow)
  try check(!pins(groupedRoot).reliable && pins(groupedRoot).reason.contains("重名"), "新版置顶结构仍拒绝重名会话")
  groupedList.children.removeLast()
  func headingPage(expanded: Bool?, lists: [Node]) -> Node {
    let toggle = Node("AXButton", "置顶", expanded: expanded)
    let heading = Node("AXHeading", "置顶", children: [toggle])
    let section = Node("AXGroup", children: [heading, Node("AXGroup", children: lists)])
    let recent = Node("AXGroup", children: [Node("AXList", children: [Node("AXButton", "普通会话")])])
    return Node(
      "AXWindow",
      children: [Node("AXGroup", sub: "AXLandmarkComplementary", children: [section, recent])])
  }
  let headingList = Node(
    "AXList",
    children: [
      Node("AXGroup", children: [Node("AXButton", "预约会话", children: [Node("AXButton", "取消置顶聊天")])])
    ])
  let headingOpen = headingPage(expanded: true, lists: [headingList])
  try check(
    try limitedTargets(["预约会话"], pins(headingOpen)) == ["预约会话"], "新版标题内的置顶按钮关联同组列表，忽略普通会话列表")
  let ambiguousHeading = headingPage(expanded: true, lists: [Node("AXList"), Node("AXList")])
  try check(
    !pins(ambiguousHeading).reliable && pins(ambiguousHeading).collapsedToggle == nil,
    "新版置顶分组有多个列表时拒绝猜测")
  let headingClosed = headingPage(expanded: false, lists: [])
  var pinActions = 0
  var pinCaptures = 0
  let reopened = try readPinnedPage(
    headingClosed, retries: 5,
    capture: {
      pinCaptures += 1
      return pinCaptures == 1 ? headingClosed : headingOpen
    },
    expand: { toggle in
      try check(toggle.title == "置顶" && toggle.expanded == false, "只操作明确折叠的置顶按钮")
      pinActions += 1
    }, wait: {})
  try check(
    pinActions == 1 && pinCaptures == 2 && reopened.inventory.reliable, "展开置顶组后从最新快照核验且只点击一次")
  let readOnly = try readPinnedPage(
    headingClosed, retries: 1, capture: { headingClosed }, expand: nil, wait: {})
  try check(!readOnly.inventory.reliable && readOnly.inventory.reason == "置顶分组已折叠", "只读诊断准确报告折叠状态")
  let unknownHeading = headingPage(expanded: nil, lists: [])
  let unknown = try readPinnedPage(
    unknownHeading, retries: 1, capture: { unknownHeading }, expand: { _ in pinActions += 1 },
    wait: {})
  try check(!unknown.inventory.reliable && pinActions == 1, "展开状态未知且缺少列表时不点击")
  let show = Node("AXButton", "显示侧边栏")
  let banner = Node("AXGroup", sub: "AXLandmarkBanner", children: [show])
  let folded = Node(
    "AXWindow",
    children: [
      banner,
      Node(
        "AXGroup", sub: "AXLandmarkComplementary",
        children: [Node("AXGroup", "应用导航", sub: "AXLandmarkNavigation"), Node("AXButton", "首页")]),
    ])
  var actions = 0
  var captures = 0
  let expanded = try revealSidebar(
    folded,
    capture: {
      captures += 1
      return captures == 1 ? folded : root
    },
    perform: { node in
      try check(node === show, "折叠侧栏只点击顶部显示按钮，不点击首页")
      actions += 1
    }, wait: {})
  try check(actions == 1 && captures == 2 && pins(expanded).reliable, "展开后等待新快照，恢复可靠置顶识别")
  _ = try revealSidebar(
    expanded, capture: { throw Failure("展开状态不应重新读取") }, perform: { _ in actions += 1 }, wait: {})
  try check(actions == 1, "侧栏已展开时不重复切换")
  let hover = Node("AXWindow", children: [banner, root])
  _ = try revealSidebar(hover, capture: { root }, perform: { _ in actions += 1 }, wait: {})
  try check(actions == 2, "悬停列表已可读时仍固定展开侧栏")
  let spoof = Node(
    "AXWindow",
    children: [
      Node("AXGroup", sub: "AXLandmarkMain", children: [Node("AXButton", "显示侧边栏")]),
      Node("AXButton", "Show sidebar"),
    ])
  try check(try sidebarRevealButton(spoof) == nil, "正文及无顶部区域约束的同名按钮不能触发展开")
  banner.children.append(Node("AXButton", "Show sidebar"))
  banner.children.last?.parent = banner
  do {
    _ = try sidebarRevealButton(folded)
    throw Failure("测试失败：重复展开按钮")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "重复展开按钮拒绝操作") }
  banner.children.removeLast()
  let disabled = Node(
    "AXWindow",
    children: [
      Node(
        "AXGroup", sub: "AXLandmarkBanner", children: [Node("AXButton", "显示侧边栏", enabled: false)])
    ])
  do {
    _ = try sidebarRevealButton(disabled)
    throw Failure("测试失败：禁用展开按钮")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "禁用展开按钮拒绝操作") }
  actions = 0
  captures = 0
  do {
    _ = try revealSidebar(
      folded,
      capture: {
        captures += 1
        return folded
      }, perform: { _ in actions += 1 }, wait: {})
    throw Failure("测试失败：侧栏未展开")
  } catch let e as Failure {
    try check(!e.description.hasPrefix("测试失败") && actions == 1 && captures == 8, "展开超时有限重读且只点击一次")
  }
  let english = Node(
    "AXWindow",
    children: [
      Node("AXGroup", sub: "AXLandmarkBanner", children: [Node("AXButton", "Show sidebar")])
    ])
  try check(try sidebarRevealButton(english)?.title == "Show sidebar", "英文显示侧边栏按钮兼容")
  let multi = Pins(
    reliable: true,
    rows: [Node("AXButton", "你好"), Node("AXButton", "hello"), Node("AXButton", "其它会话")],
    reason: "测试")
  try check(try limitedTargets(["你好", "hello"], multi) == ["你好", "hello"], "批量限定只选择两条指定会话")
  try check(try limitedTargets(["你好", "hello", "你好"], multi) == ["你好", "hello"], "批量限定重复标题去重")
  do {
    _ = try limitedTargets(["你好", "未置顶"], multi)
    throw Failure("测试失败：无效限定目标")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "批量包含无效目标时整体拒绝") }

  list.children.append(Node("AXGroup", children: [Node("AXButton", "普通会话")]))
  try check(!pins(root).reliable, "不完整置顶扫描拒绝操作")
  let input = Node("AXTextArea", "和 Codex 一起工作", "继续")
  let button = Node("AXButton", "发送")
  let scope = Node("AXGroup", children: [input, button])
  let main = Node("AXGroup", sub: "AXLandmarkMain", children: [scope])
  let page = Node("AXWindow", children: [main])
  try check(try ready(page).input === input, "正确 composer 和发送按钮")
  func loadingPage(_ draft: String, _ title: String = "等待测试") -> Node {
    Node(
      "AXWindow", title,
      children: [
        Node("AXToolbar", "聊天工具栏", children: [Node("AXStaticText", "", title)]),
        Node(
          "AXGroup", sub: "AXLandmarkComplementary",
          children: [Node("AXGroup", "应用导航", sub: "AXLandmarkNavigation"), Node("AXButton", title)]),
        Node(
          "AXGroup", sub: "AXLandmarkMain",
          children: [
            Node(
              "AXGroup",
              children: [Node("AXTextArea", "和 Codex 一起工作", draft), Node("AXButton", "发送")])
          ]),
      ])
  }
  let loading = loadingPage("和 Codex 一起工作\n")
  let loaded = loadingPage("继续")
  let blank = loadingPage("\n")
  let settled = try settledComposerPage("等待测试", initial: blank, capture: { loaded }, wait: { _ in })
  try check(settled === loaded, "只读诊断等待单换行输入框恢复，使用最新页面")
  try check(draftState("\n") == "仅换行" && draftState("继续\n") == "匹配", "区分空编辑器和带换行的继续")
  let details = composerDiagnostics(Node("AXTextArea", "和 Codex 一起工作", "私人草稿"))
  try check(
    details["值状态"] as? String == "其他内容" && !String(describing: details).contains("私人草稿"),
    "诊断仅记录草稿状态，不输出正文")
  try check((try? ready(blank, allowDisabledSend: true)) == nil, "只有换行时严禁放行发送")
  var reads = 0
  let restored = try waitForReadyTarget(
    "等待测试", initial: loading,
    capture: {
      reads += 1
      return reads < 2 ? loading : loaded
    }, wait: { _ in })
  try check(exact(restored.input.value) && reads == 2, "标题已匹配后等待占位输入框恢复为真实继续草稿")
  _ = try waitForReadyTarget(
    "等待测试", initial: loaded, capture: { throw Failure("不应重读已就绪输入框") }, wait: { _ in })
  try check(true, "已就绪草稿不引入额外等待")
  let pruned = loadingPage("")
  pruned.children.last?.children = [Node("AXGroup", "对话", sub: "AXLandmarkRegion")]
  reads = 0
  let recovered = try waitForReadyTarget(
    "等待测试", initial: pruned, capture: { reads += 1; return loaded }, wait: { _ in })
  try check(exact(recovered.input.value) && reads == 1, "轻量快照缺失输入框时补取完整快照")
  do {
    _ = try waitForReadyTarget(
      "等待测试", initial: pruned, capture: { loadingPage("继续", "其它会话") }, wait: { _ in })
    throw Failure("测试失败：补取快照时会话变化")
  } catch let e as Failure {
    try check(e.description.contains("身份改变"), "补取完整快照后仍须重新验证身份")
  }
  reads = 0
  do {
    _ = try waitForReadyTarget(
      "等待测试", initial: loading,
      capture: {
        reads += 1
        return loadingPage("继续", "其它会话")
      }, wait: { _ in })
    throw Failure("测试失败：等待中身份变化")
  } catch let e as Failure {
    try check(!e.description.hasPrefix("测试失败") && reads == 1, "等待期间切换到其它会话时拒绝误用其继续草稿")
  }
  reads = 0
  do {
    _ = try waitForReadyTarget(
      "等待测试", initial: loading,
      capture: {
        reads += 1
        return loading
      }, wait: { _ in })
    throw Failure("测试失败：占位提示超时")
  } catch let e as Failure {
    try check(e.description == "composer 草稿不是恰好为继续" && reads == 3, "占位提示未恢复时有限重读后仍拒绝发送")
  }
  let disabledSend = Node("AXButton", "发送", enabled: false)
  let waitingPage = Node(
    "AXWindow",
    children: [
      Node(
        "AXGroup", sub: "AXLandmarkMain",
        children: [
          Node("AXGroup", children: [Node("AXTextArea", "和 Codex 一起工作", "继续"), disabledSend])
        ])
    ])
  try check(
    try ready(waitingPage, allowDisabledSend: true).button === disabledSend, "预约允许发送按钮因额度暂时禁用")
  do {
    _ = try ready(waitingPage)
    throw Failure("测试失败：禁用发送按钮")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "正式执行及普通测试仍拒绝禁用发送按钮") }
  // 使用独立节点构造真实的按钮禁用状态。
  func disabledTarget() -> Node {
    let target = loadingPage("继续")
    let area = target.all.first { $0.sub == "AXLandmarkMain" }!
    area.children = [
      Node(
        "AXGroup",
        children: [
          Node("AXTextArea", "和 Codex 一起工作", "继续"), Node("AXButton", "发送", enabled: false),
        ])
    ]
    area.children[0].parent = area
    return target
  }
  reads = 0
  let delayed = try waitForReadyTarget(
    "等待测试", initial: disabledTarget(), allowDisabledSend: true,
    capture: {
      reads += 1
      return loaded
    }, wait: { _ in })
  try check(!delayed.button.enabled && reads == 0, "禁用按钮立即加入轮询，不阻塞其他会话")
  do {
    _ = try waitForReadyTarget(
      "等待测试", initial: disabledTarget(),
      capture: {
        reads += 1
        return disabledTarget()
      }, wait: { _ in })
    throw Failure("测试失败：永久禁用仍通过")
  } catch let e as Failure {
    try check(e.description == "发送按钮不可用" && reads == 0, "测试模式拒绝禁用按钮，不触发提交")
  }
  do {
    _ = try waitForReadyTarget(
      "等待测试", initial: loadingPage("修改后的草稿"), allowDisabledSend: true,
      capture: {
        reads += 1
        return loaded
      }, wait: { _ in })
    throw Failure("测试失败：草稿被修改仍等待")
  } catch let e as Failure {
    try check(e.description == "composer 草稿不是恰好为继续" && reads == 0, "修改后的草稿立即终止，不参与轮询")
  }
  let invalidWaitingPage = Node(
    "AXWindow",
    children: [
      Node(
        "AXGroup", sub: "AXLandmarkMain",
        children: [
          Node(
            "AXGroup",
            children: [
              Node("AXTextArea", "和 Codex 一起工作", "其它草稿"), Node("AXButton", "发送", enabled: false),
            ])
        ])
    ])
  do {
    _ = try ready(invalidWaitingPage, allowDisabledSend: true)
    throw Failure("测试失败：预约其它草稿")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "放宽发送按钮不放宽预约草稿要求") }
  scope.children.append(Node("AXButton", "排队"))
  do {
    _ = try ready(page)
    throw Failure("测试失败：运行状态")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "运行中禁止发送") }
  scope.children.removeLast()
  input.parent = scope
  let msg = Node(
    "AXGroup",
    children: [
      Node("AXHeading", "你说："), Node("AXGroup", children: [Node("AXStaticText", "", "继续")]),
    ])
  let conversation = Node("AXGroup", "对话", sub: "AXLandmarkRegion", children: [msg])
  main.children.append(conversation)
  try check(userMessages(page) == 1, "用户消息块证据")
  try check(userMessages(root) == (-1), "缺失历史证据不得确认成功")
  let flat = Node(
    "AXGroup",
    children: [
      Node("AXHeading", "你说："), Node("AXGroup", children: [Node("AXStaticText", "", "你好")]),
      Node("AXStaticText", "", "7:57"), Node("AXHeading", "ChatGPT 说："),
      Node("AXGroup", children: [Node("AXStaticText", "", "你好！")]), Node("AXHeading", "你说："),
      Node("AXGroup", children: [Node("AXStaticText", "", "继续")]),
      Node("AXStaticText", "", "12:27"), Node("AXHeading", "ChatGPT 说："),
      Node("AXGroup", children: [Node("AXStaticText", "", "你想继续哪件事？")]),
    ])
  let flatPage = Node(
    "AXWindow", children: [Node("AXGroup", "对话", sub: "AXLandmarkRegion", children: [flat])])
  try check(userMessages(flatPage) == 1, "真实扁平多轮历史只计用户继续正文，不混入时间和助手回复")
  let collapsed = Node(
    "AXGroup",
    children: [
      Node(
        "AXGroup",
        children: [
          Node("AXHeading", "较长任务说明", children: [Node("AXStaticText", "", "较长任务说明")]),
          Node("AXStaticText", "", "已经显示的长消息正文"),
        ]), Node("AXButton", "显示更多", children: [Node("AXStaticText", "", "显示更多")]),
    ])
  let collapsedRows = Node(
    "AXGroup",
    children: [
      Node("AXHeading", "你说："), collapsed, Node("AXHeading", "ChatGPT 说："),
      Node("AXGroup", children: [Node("AXStaticText", "", "答复")]), Node("AXHeading", "你说："),
      Node("AXGroup", children: [Node("AXStaticText", "", "继续")]),
    ])
  let collapsedPage = Node(
    "AXWindow",
    children: [Node("AXGroup", "对话", sub: "AXLandmarkRegion", children: [collapsedRows])])
  try check(userMessages(collapsedPage) == 1, "长消息含显示更多按钮不阻断后续继续消息基线")
  collapsedRows.children.removeLast(2)
  try check(userMessages(collapsedPage) == 0, "只有折叠长消息时可建立零条继续基线")
  collapsed.children = [Node("AXStaticText", "", "继续"), Node("AXButton", "显示更多")]
  try check(userMessages(collapsedPage) == (-1), "折叠后只暴露继续时不猜测隐藏正文")
  collapsed.children = [Node("AXStaticText", "", "其它正文"), Node("AXButton", "未知操作")]
  try check(userMessages(collapsedPage) == (-1), "未知正文操作仍拒绝作为可靠基线")
  let fixture = base.appendingPathComponent("tests/真实AX消息历史.json")
  if fm.fileExists(atPath: fixture.path) {
    func decode(_ d: [String: Any]) -> Node {
      Node(
        d["role"] as? String ?? "", d["title"] as? String ?? "", d["value"] as? String ?? "",
        sub: d["sub"] as? String ?? "",
        children: (d["children"] as? [[String: Any]] ?? []).map { decode($0) })
    }
    let raw = try Data(contentsOf: fixture)
    let record = try JSONSerialization.jsonObject(with: raw) as! [String: Any]
    let captured = Node("AXWindow", children: [decode(record)])
    try check(userMessages(captured) == 1, "真实发送后AX快照回放：恰好一条用户继续")
  }

  let externalSide = Node(
    "AXGroup", sub: "AXLandmarkComplementary", children: [Node("AXGroup", sub: "AXLandmarkMain")])
  root.children.append(externalSide)
  let invalidRow = list.children.removeLast()
  try check(pins(root).reliable && pins(root).rows.count == 1, "工作区侧栏不能冒充应用导航侧栏")
  list.children.append(invalidRow)

  scope.children.removeAll()
  scope.children = [Node("AXTextArea", "和 Codex 一起工作", "继续", enabled: false), button]
  for c in scope.children { c.parent = scope }
  do {
    _ = try ready(page)
    throw Failure("测试失败：禁用输入框")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "禁用输入框禁止发送") }
  scope.children = [Node("AXTextArea", "和 Codex 一起工作", "继续吧"), button]
  for c in scope.children { c.parent = scope }
  do {
    _ = try ready(page)
    throw Failure("测试失败：其它草稿")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "其它草稿禁止发送") }
  list.children = []
  try check(pins(root).reliable && pins(root).rows.isEmpty, "可靠空置顶列表不得降级发送")
  section.children.removeLast()
  try check(!pins(root).reliable, "折叠置顶列表不可直接使用")
  let titleNode = Node("AXStaticText", "", "测试会话")
  let toolbar = Node("AXToolbar", "聊天工具栏", children: [titleNode])
  let side = Node(
    "AXGroup", sub: "AXLandmarkComplementary",
    children: [Node("AXGroup", "应用导航", sub: "AXLandmarkNavigation"), Node("AXButton", "测试会话")])
  let identified = Node("AXWindow", "测试会话", children: [toolbar, side])
  try check(try identity(identified) == "测试会话", "窗口工具栏侧边栏三方身份一致")
  side.children.append(Node("AXButton", "测试会话"))
  do {
    _ = try identity(identified)
    throw Failure("测试失败：重名身份")
  } catch let e as Failure { try check(!e.description.hasPrefix("测试失败"), "重名会话拒绝识别") }
  let duplicateToolbar = Node("AXToolbar", "聊天工具栏", children: [Node("AXStaticText", "", "升级后会话")])
  let selectedSide = Node(
    "AXGroup", sub: "AXLandmarkComplementary",
    children: [
      Node("AXGroup", "主导航", sub: "AXLandmarkNavigation"),
      Node("AXButton", "升级后会话", selected: true), Node("AXButton", "升级后会话", selected: false),
    ])
  let selectedIdentity = Node("AXWindow", "升级后会话", children: [duplicateToolbar, selectedSide])
  try check(try identity(selectedIdentity) == "升级后会话", "新版重复标题按钮按唯一 AXSelected 项确认当前会话")
  let ambiguousSide = Node(
    "AXGroup", sub: "AXLandmarkComplementary",
    children: [
      Node("AXGroup", "主导航", sub: "AXLandmarkNavigation"),
      Node("AXButton", "升级后会话", selected: true), Node("AXButton", "升级后会话", selected: true),
    ])
  let ambiguousIdentity = Node("AXWindow", "升级后会话", children: [duplicateToolbar, ambiguousSide])
  do {
    _ = try identity(ambiguousIdentity)
    throw Failure("测试失败：多个选中项身份")
  } catch let e as Failure {
    try check(e.description.contains("AXSelected：2 个"), "侧栏有多个同名选中项时拒绝身份")
  }
  let repeatedTitleToolbar = Node(
    "AXToolbar", "聊天工具栏",
    children: [
      Node("AXStaticText", "", "新版重复标题"), Node("AXStaticText", "", "新版重复标题"),
      Node("AXStaticText", "", "Codex"),
    ])
  let repeatedTitleSide = Node(
    "AXGroup", sub: "AXLandmarkComplementary",
    children: [Node("AXGroup", "主导航", sub: "AXLandmarkNavigation"), Node("AXButton", "新版重复标题")])
  let repeatedToolbarTitle = Node(
    "AXWindow", "新版重复标题", children: [repeatedTitleToolbar, repeatedTitleSide])
  try check(try identity(repeatedToolbarTitle) == "新版重复标题", "新版工具栏重复同一会话标题仍按窗口标题确认")
  let wrongToolbarTitle = Node(
    "AXWindow", "新版重复标题",
    children: [
      Node("AXToolbar", "聊天工具栏", children: [Node("AXStaticText", "", "其它会话")]), repeatedTitleSide,
    ])
  do {
    _ = try identity(wrongToolbarTitle)
    throw Failure("测试失败：工具栏标题不匹配")
  } catch let e as Failure { try check(e.description.contains("窗口标题未在聊天工具栏中确认"), "工具栏缺少窗口标题时拒绝绑定") }
  func popupTitlePage(_ titles: [String]) -> Node {
    let toolbar = Node("AXToolbar", "聊天工具栏", children: titles.map { Node("AXPopUpButton", $0) })
    let sidebar = Node(
      "AXGroup", sub: "AXLandmarkComplementary",
      children: [
        Node("AXGroup", "应用导航", sub: "AXLandmarkNavigation"), Node("AXButton", "测试会话"),
      ])
    return Node("AXWindow", "测试会话", children: [toolbar, sidebar])
  }
  try check(try identity(popupTitlePage(["测试会话"])) == "测试会话", "新版工具栏弹出按钮可确认会话标题")
  for titles in [["其它会话"], ["测试会话", "测试会话"]] {
    do {
      _ = try identity(popupTitlePage(titles))
      throw Failure("测试失败：接受了不匹配或重复的标题按钮")
    } catch let error as Failure {
      try check(error.description.contains("窗口标题未在聊天工具栏中确认"), "弹出按钮不匹配或重复时拒绝绑定")
    }
  }

}
