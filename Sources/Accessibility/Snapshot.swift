import ApplicationServices
import Cocoa

final class Node {
  let e: AXUIElement?
  let role: String
  let title: String
  let value: String
  let sub: String
  let enabled: Bool
  let selected: Bool?
  let expanded: Bool?
  var children: [Node]
  weak var parent: Node?
  init(
    _ role: String, _ title: String = "", _ value: String = "", sub: String = "",
    enabled: Bool = true, selected: Bool? = nil, expanded: Bool? = nil, children: [Node] = [],
    e: AXUIElement? = nil
  ) {
    self.role = role
    self.title = title
    self.value = value
    self.sub = sub
    self.enabled = enabled
    self.selected = selected
    self.expanded = expanded
    self.children = children
    self.e = e
    for c in children { c.parent = self }
  }
  weak var rowContainer: Node?
  var enabledKnown = true
  var trustedWeb = false
  var stableID: String?
  var all: [Node] {
    var result: [Node] = []
    func collect(_ node: Node) {
      result.append(node)
      for child in node.children { collect(child) }
    }
    collect(self)
    return result
  }
}
func snapshot(_ e: AXUIElement, includeHistory: Bool = true) throws -> Node {
  var count = 0
  func visit(_ e: AXUIElement, _ depth: Int) throws -> Node {
    count += 1
    guard depth < 100 && count < 25000 else { throw Failure("辅助功能树超出安全边界") }
    guard let role = read(e, "AXRole") as? String else { throw Failure("辅助功能元素读取失败，取消本次快照") }
    let title = read(e, "AXTitle") as? String ?? ""
    let expanded =
      role == "AXButton" && pinnedSectionNames.contains(title)
      ? read(e, "AXExpanded") as? Bool : nil
    let enabled = read(e, "AXEnabled") as? Bool
    let n = Node(
      role, title, read(e, "AXValue") as? String ?? "", sub: read(e, "AXSubrole") as? String ?? "",
      enabled: enabled ?? false, selected: read(e, "AXSelected") as? Bool, expanded: expanded, e: e)
    n.enabledKnown = enabled != nil
    if role == "AXWindow" || (role == "AXButton" && !title.isEmpty) {
      n.stableID =
        conversationID(read(e, "AXIdentifier") as? String)
        ?? conversationID((read(e, "AXURL") as? URL)?.absoluteString)
    }
    let externalWeb =
      role == "AXWebArea"
      && !((read(e, "AXURL") as? URL)?.absoluteString
        ?? String(describing: read(e, "AXURL") ?? "" as CFString)).hasPrefix("app://-/")
    n.trustedWeb = role == "AXWebArea" && !externalWeb
    if n.trustedWeb { n.stableID = conversationID((read(e, "AXURL") as? URL)?.absoluteString) }
    if !externalWeb && role != "AXStaticText"
      && (includeHistory
        || !(n.sub == "AXLandmarkRegion" && ["对话", "Conversation"].contains(n.title)))
    {
      var raw: CFTypeRef?
      let r = AXUIElementCopyAttributeValue(e, "AXChildren" as CFString, &raw)
      guard r == .success || r == .noValue || r == .attributeUnsupported else {
        throw Failure("子元素读取失败：\(r.rawValue)")
      }
      for c in raw as? [AXUIElement] ?? [] {
        let child = try visit(c, depth + 1)
        child.parent = n
        n.children.append(child)
      }
    }
    return n
  }
  return try visit(e, 0)
}
