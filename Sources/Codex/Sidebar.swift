import ApplicationServices
import Cocoa

let appNavigationNames: Set<String> = ["应用导航", "主导航", "App navigation", "Main navigation"]
let pinnedSectionNames: Set<String> = ["置顶", "Pinned"]
let pinnedListRoles: Set<String> = ["AXList", "AXOutline", "AXTable"]
let unpin: Set<String> = ["取消置顶聊天", "Unpin chat"]
func pinnedSections(_ root: Node) -> [(container: Node, toggle: Node)] {
  let nodes = root.all
  return nodes.compactMap { button in
    guard button.role == "AXButton", pinnedSectionNames.contains(button.title),
      let parent = button.parent
    else { return nil }
    // 新版把置顶按钮放进同名标题，列表仍在标题同级的分组内。
    if parent.role == "AXHeading" {
      guard parent.title == button.title, let section = parent.parent, section.role == "AXGroup",
        nodes.contains(where: { $0 === section })
      else { return nil }
      return (section, button)
    }
    guard nodes.contains(where: { $0 === parent }) else { return nil }
    return (parent, button)
  }
}
func mostSpecific(_ candidates: [Node]) -> [Node] {
  candidates.filter { candidate in
    !candidates.contains { other in other !== candidate && other.all.contains { $0 === candidate } }
  }
}
func sidebars(_ root: Node) -> [Node] {
  let complementary = root.all.filter { $0.sub == "AXLandmarkComplementary" }
  // 兼容 Codex 不同版本与本地化的导航标题，同时保留互补区域边界。
  let named = complementary.filter {
    $0.all.contains { $0.sub == "AXLandmarkNavigation" && appNavigationNames.contains($0.title) }
  }
  if named.count == 1 { return named }
  if !named.isEmpty {
    let pinned = named.filter { pinnedSections($0).count == 1 }
    return mostSpecific(pinned.isEmpty ? named : pinned)
  }
  // 辅助功能树可能保留导航语义但改了标题；唯一包含置顶分组的区域优先。
  let navigational = complementary.filter { $0.all.contains { $0.sub == "AXLandmarkNavigation" } }
  if navigational.count == 1 { return navigational }
  if !navigational.isEmpty {
    let pinned = navigational.filter { pinnedSections($0).count == 1 }
    if !pinned.isEmpty { return mostSpecific(pinned) }
    return mostSpecific(navigational)
  }
  // 最后只在互补区域或明确导航区中寻找具有置顶按钮的唯一容器；不按窗口位置猜侧栏。
  let pinned = complementary.filter { pinnedSections($0).count == 1 }
  if !pinned.isEmpty { return mostSpecific(pinned) }
  let navigation = root.all.filter { $0.sub == "AXLandmarkNavigation" }
  if navigation.count == 1 { return navigation }
  let pinnedNavigation = navigation.filter { pinnedSections($0).count == 1 }
  return mostSpecific(pinnedNavigation)
}
// 仅操作窗口顶部明确标注“显示”的按钮，不点击首页，也不猜测通用切换按钮。
// 悬停浮层即使已暴露置顶列表，也应固定展开，否则移开鼠标后列表会消失。
func sidebarRevealButton(_ root: Node) throws -> Node? {
  let names: Set<String> = ["显示侧边栏", "Show sidebar"]
  let candidates = root.all.filter { node in
    guard node.role == "AXButton", names.contains(node.title) else { return false }
    var parent = node.parent
    while let p = parent {
      if p.sub == "AXLandmarkMain" || p.sub == "AXLandmarkRegion" { return false }
      if p.sub == "AXLandmarkBanner" { return true }
      parent = p.parent
    }
    return false
  }
  guard !candidates.isEmpty else { return nil }
  let button = try one(candidates, "显示侧边栏按钮不唯一，无法自动展开")
  guard button.enabled else { throw Failure("显示侧边栏按钮不可用") }
  return button
}
func revealSidebar(
  _ initial: Node, capture: () throws -> Node, perform: (Node) throws -> Void,
  wait: () -> Void = { pause(0.25) }
) throws -> Node {
  guard let button = try sidebarRevealButton(initial) else { return initial }
  try perform(button)
  for _ in 0..<8 {
    wait()
    let fresh = try capture()
    if try sidebarRevealButton(fresh) == nil, sidebars(fresh).count == 1 { return fresh }
  }
  throw Failure("自动展开侧边栏后未确认固定展开状态，请手动点击顶部显示侧边栏后重试")
}
let composerNames: Set<String> = ["和 Codex 一起工作", "随心输入", "Work with Codex", "Ask anything"]
let sendNames: Set<String> = ["发送", "发送消息", "发送提示", "Send", "Send message", "Send prompt"]
let stopNames: Set<String> = [
  "停止", "停止生成", "停止响应", "Stop", "Stop generating", "Stop response", "排队", "Queue",
]
func exact(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespacesAndNewlines) == "继续" }
func one(_ list: [Node], _ reason: String) throws -> Node {
  guard list.count == 1 else { throw Failure("\(reason)：找到 \(list.count) 个") }
  return list[0]
}
struct Pins {
  let reliable: Bool
  let rows: [Node]
  let reason: String
  var collapsedToggle: Node? = nil
}
func pinnedTarget(_ item: Node) -> Node? {
  let markers = item.all.filter { $0.role == "AXButton" && unpin.contains($0.title) }
  guard markers.count == 1 else { return nil }
  let legacy = item.children.filter {
    $0.role == "AXButton" && isConversationName($0.title) && $0 !== markers[0]
      && $0.all.contains { $0 === markers[0] }
  }
  if legacy.count == 1 { return legacy[0] }
  guard legacy.isEmpty else { return nil }
  // 新版界面把会话标题和取消置顶操作放在同一个有标题的 AXGroup 中，
  // 标题按钮与取消置顶按钮是该组中的兄弟节点。
  let containers = item.all.filter {
    $0.role == "AXGroup" && !$0.title.isEmpty && $0.all.contains(where: { $0 === markers[0] })
  }
  guard containers.count == 1 else { return nil }
  let container = containers[0]
  let targets = container.all.filter {
    $0.role == "AXButton" && $0.title == container.title && isConversationName($0.title)
  }
  return targets.count == 1 ? targets[0] : nil
}
func pins(_ root: Node) -> Pins {
  let sides = sidebars(root)
  guard sides.count == 1 else { return Pins(reliable: false, rows: [], reason: "无法唯一识别侧边栏") }
  let sections = pinnedSections(sides[0])
  guard sections.count == 1 else { return Pins(reliable: false, rows: [], reason: "无法唯一识别置顶分组") }
  let (section, toggle) = sections[0]
  let lists = section.all.filter { pinnedListRoles.contains($0.role) }
  if lists.isEmpty, toggle.expanded == false {
    return Pins(
      reliable: false, rows: [], reason: "置顶分组已折叠", collapsedToggle: toggle.enabled ? toggle : nil)
  }
  guard lists.count == 1 else {
    return Pins(reliable: false, rows: [], reason: "置顶分组内无法唯一识别会话列表（找到 \(lists.count) 个）")
  }
  let rows = lists[0].children.compactMap(pinnedTarget)
  guard rows.count == lists[0].children.count else {
    return Pins(reliable: false, rows: [], reason: "置顶列表存在无法唯一关联标题与取消置顶控件的行")
  }
  guard rows.allSatisfy({ !$0.title.isEmpty }) else {
    return Pins(reliable: false, rows: [], reason: "置顶列表存在空会话标题")
  }
  for (row, container) in zip(rows, lists[0].children) { row.rowContainer = container }
  guard Set(rows.map { $0.title }).count == rows.count else {
    return Pins(reliable: false, rows: rows, reason: "置顶列表存在重名会话")
  }
  return Pins(reliable: true, rows: rows, reason: "置顶分组内每一行均有明确取消置顶按钮")
}
func readPinnedPage(
  _ initial: Node, retries: Int, capture: () throws -> Node,
  expand: ((Node) throws -> Void)?, wait: () -> Void = { pause(0.3) }
) throws -> (page: Node, inventory: Pins) {
  var page = initial
  var inventory = pins(page)
  var expanded = false
  for _ in 0..<retries where !inventory.reliable {
    if !expanded, let expand = expand, let toggle = inventory.collapsedToggle {
      try expand(toggle)
      expanded = true
    }
    wait()
    page = try capture()
    inventory = pins(page)
  }
  return (page, inventory)
}
func limitedTargets(_ requested: [String], _ inventory: Pins) throws -> [String] {
  guard inventory.reliable else { throw Failure("限定目标无法从置顶列表核验：\(inventory.reason)") }
  var selected: [String] = []
  for title in requested {
    guard inventory.rows.filter({ $0.title == title }).count == 1 else {
      throw Failure("限定目标不是唯一可确认的置顶会话：\(title)")
    }
    if !selected.contains(title) { selected.append(title) }
  }
  return selected
}
func chatToolbars(_ root: Node) -> [Node] {
  root.all.filter { $0.role == "AXToolbar" && ["聊天工具栏", "Chat toolbar"].contains($0.title) }
}

// 统一桌面应用的置顶组也包含普通 ChatGPT 对话。顶部横幅只用于判断跳过，
// 绝不将它作为 Codex 工具栏的替代凭据。
let ordinaryChatReason = "普通 ChatGPT 对话，不属于 Codex 会话"
func hasConversationBanner(_ page: Node, _ title: String) -> Bool {
  guard chatToolbars(page).isEmpty, let source = try? titleSource(page),
    source.trustedWeb, source.title == title
  else { return false }
  let banners = source.all.filter { $0.sub == "AXLandmarkBanner" }
  return banners.count == 1
    && banners[0].all.filter { $0.role == "AXPopUpButton" && $0.title == title }.count == 1
}

func isOrdinaryChat(_ page: Node, _ title: String) -> Bool {
  guard hasConversationBanner(page, title) else { return false }
  let inputs = page.all.filter { $0.role == "AXTextArea" }
  return !inputs.contains { composerNames.contains($0.title) }
    && inputs.contains { ["询问 ChatGPT", "Ask ChatGPT"].contains($0.title) }
}

func identity(_ root: Node) throws -> String {
  let bar = try one(chatToolbars(root), "当前活动会话工具栏不唯一")
  let title = try titleSource(root).title
  // 新版将可编辑的会话标题暴露为弹出按钮，旧版使用静态文本。
  let toolbarNodes = bar.all
  let titleButtons = toolbarNodes.filter { $0.role == "AXPopUpButton" && $0.title == title }
  let matchingText = toolbarNodes.contains { $0.role == "AXStaticText" && $0.value == title }
  guard !title.isEmpty, titleButtons.count <= 1, titleButtons.count == 1 || matchingText else {
    throw Failure("窗口标题未在聊天工具栏中确认当前会话")
  }
  let side = sidebars(root)
  guard side.count == 1 else { throw Failure("会话在侧边栏不唯一，无法安全绑定身份") }
  let titleRows = side[0].all.filter { $0.role == "AXButton" && $0.title == title }
  guard !titleRows.isEmpty else { throw Failure("当前会话标题未出现在侧边栏，无法安全绑定身份") }
  if side[0].all.contains(where: {
    $0.role == "AXButton" && $0.selected == true && $0.title != title && isConversationName($0.title)
  }) {
    throw Failure("选中状态与标题冲突")
  }
  if titleRows.count > 1 {
    let selected = titleRows.filter { $0.selected == true }
    guard selected.count == 1 else {
      throw Failure("当前活动会话标题有 \(titleRows.count) 个侧栏按钮，且无法唯一识别选中项（AXSelected：\(selected.count) 个）")
    }
  }
  return title
}

func isConversationName(_ title: String) -> Bool {
  let actions: Set<String> = [
    "删除", "删除聊天", "归档", "归档聊天", "更多", "更多操作", "Delete", "Delete chat", "Archive", "Archive chat",
    "More", "More actions", "显示侧边栏", "Show sidebar",
  ]
  return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    && !title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    && !actions.union(unpin).union(pinnedSectionNames).union(sendNames).union(stopNames).contains(
      title)
}

// 只承认带有会话语义的标识，忽略框架生成的普通控件编号。
func conversationID(_ raw: String?) -> String? {
  guard let value = raw?.lowercased(), value.count < 512 else { return nil }
  for prefix in [
    "thread-", "conversation-", "thread:", "conversation:", "app://-/local/", "app://-/thread/",
    "app://-/conversation/", "app://-/c/", "codex://threads/",
  ] where value.hasPrefix(prefix) {
    if let id = UUID(uuidString: String(value.dropFirst(prefix.count))) { return id.uuidString }
  }
  return nil
}

func isBusy(_ row: Node) -> Bool {
  (row.rowContainer ?? row).all.contains { node in
    (node.sub == "AXApplicationStatus"
      && ["处理中", "正在运行", "In progress", "Running", "排队", "Queued"].contains(node.title))
      || (node.role == "AXButton" && stopNames.contains(node.title))
  }
}

func matchingRow(_ page: Node, _ title: String, pinned: Bool) throws -> Node {
  guard isConversationName(title) else { throw Failure("标题与操作控件冲突或无效") }
  let sides = sidebars(page)
  guard sides.count == 1 else { throw Stop("无法唯一定位侧边栏") }
  let sidebar = sides[0]
  let inventory = pinned ? try checkedPins(page) : nil
  let buttons = sidebar.all.filter { $0.role == "AXButton" && $0.title == title }
  let row = try one(buttons, "标题不存在或重名，无法绑定目标")
  if let inventory = inventory {
    guard inventory.rows.contains(where: { $0 === row }) else { throw Failure("原目标已取消置顶或重名") }
  } else if let group = row.parent, group.role == "AXGroup", group.title == title {
    // 当前会话模式不遍历置顶列表，也需检查同一行内与标题并列的运行标记。
    row.rowContainer = group
  }
  return row
}

func checkedPins(_ page: Node) throws -> Pins {
  let inventory = pins(page)
  // 所有行均成功解析但有重名时，由 matchingRow 隔离异常行。
  guard inventory.reliable || !inventory.rows.isEmpty else { throw Stop(inventory.reason) }
  return inventory
}

// 新版原生窗口使用固定应用名，标题来自同窗口内唯一的应用网页。
func titleSource(_ root: Node) throws -> Node {
  let web = root.all.filter { $0.trustedWeb }
  if ["ChatGPT", "Codex"].contains(root.title) {
    return try one(web, "内嵌会话网页不唯一")
  }
  return root
}
