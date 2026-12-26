import ApplicationServices
import Cocoa
import CryptoKit

// 只数“你说”消息块里恰好为继续的正文；绝不扫描侧边栏或 composer。
func history(_ root: Node) -> [String]? {
  let regions = root.all.filter {
    $0.sub == "AXLandmarkRegion" && ["对话", "Conversation"].contains($0.title)
  }
  guard regions.count == 1 else { return nil }
  var messages: [String] = []
  for parent in regions[0].all {
    for (index, heading) in parent.children.enumerated()
    where heading.role == "AXHeading" && ["你说：", "You said:"].contains(heading.title) {
      var body: Node?
      for sibling in parent.children.dropFirst(index + 1) {
        if sibling.role == "AXHeading" { break }
        if sibling.role == "AXGroup" && sibling.sub != "AXApplicationStatus" {
          guard
            !sibling.all.contains(where: {
              if $0.role == "AXButton" {
                return !["显示更多", "显示更少", "Show more", "Show less"].contains($0.title)
              }
              return ["AXTextArea", "AXTextField", "AXCheckBox"].contains($0.role)
            }) && sibling.all.contains(where: { $0.role == "AXStaticText" && !$0.value.isEmpty })
          else { return nil }
          body = sibling
          break
        }
      }
      guard let body = body else { return nil }
      // 折叠长消息的展开按钮属于正文容器，不能让其它可读用户消息的基线失效。
      // 按钮标签不计入正文；若折叠内容恰好只暴露“继续”，仍拒绝猜测隐藏正文。
      func bodyText(_ node: Node) -> String {
        if node.role == "AXButton" { return "" }
        if node.role == "AXStaticText" { return node.value }
        return node.children.map { bodyText($0) }.joined()
      }
      let text = bodyText(body)
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      messages.append(digest(text))
      if exact(text) {
        guard
          !body.all.contains(where: {
            $0.role == "AXButton" && ["显示更多", "Show more"].contains($0.title)
          })
        else { return nil }

      }
    }
  }
  return messages.isEmpty ? nil : messages
}

// 仅持久化摘要。完整前缀不变且末尾恰好多一条，才算新增证据。
func digest(_ text: String) -> String {
  SHA256.hash(data: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)).map {
    String(format: "%02x", $0)
  }.joined()
}
func userMessages(_ root: Node) -> Int {
  history(root)?.filter { $0 == digest("继续") }.count ?? -1
}
func appendedContinue(_ before: [String], _ after: [String]?) -> Bool {
  !before.isEmpty && after == before + [digest("继续")]
}
