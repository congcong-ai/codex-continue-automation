import Cocoa
import ApplicationServices
import Darwin

let fm = FileManager.default
let base = URL(fileURLWithPath:CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
let logDir = base.appendingPathComponent("logs")
try? fm.createDirectory(at:logDir,withIntermediateDirectories:true)
let stamp = ISO8601DateFormatter()
stamp.timeZone = .current
func log(_ event:String,_ info:[String:Any] = [:]) {
 var record=info; record["时间"]=stamp.string(from:Date());record["事件"]=event
 let data=try! JSONSerialization.data(withJSONObject:record,options:[.sortedKeys,.withoutEscapingSlashes])
 print(String(decoding:data,as:UTF8.self))
 let url=logDir.appendingPathComponent("执行.jsonl")
 if !fm.fileExists(atPath:url.path){fm.createFile(atPath:url.path,contents:nil,attributes:[.posixPermissions:0o600])}
 if let h=try? FileHandle(forWritingTo:url){h.seekToEndOfFile();h.write(data);h.write(Data([10]));try? h.close()}
}
struct Failure:Error,CustomStringConvertible {let description:String;init(_ s:String){description=s}}
func read(_ e:AXUIElement,_ key:String)->CFTypeRef? {var v:CFTypeRef?;return AXUIElementCopyAttributeValue(e,key as CFString,&v) == .success ? v:nil}
// NSWorkspace 在没有常驻事件循环的 CLI 中可能缓存切换前的应用。
// 所有安全判断都直接查询系统 AX 焦点；读取失败时返回 nil，禁止猜测。
func frontmostApplication()->NSRunningApplication? {
 guard let focused=read(AXUIElementCreateSystemWide(),kAXFocusedApplicationAttribute as String),
       CFGetTypeID(focused)==AXUIElementGetTypeID() else{return nil}
 var pid:pid_t = 0
 guard AXUIElementGetPid(focused as! AXUIElement,&pid) == .success,pid>0 else{return nil}
 return NSRunningApplication(processIdentifier:pid)
}
// CLI 在等待期间也处理系统事件，避免激活通知积压。
func pause(_ seconds:TimeInterval) {RunLoop.current.run(until:Date(timeIntervalSinceNow:seconds))}
// AX 在窗口切换时可能短暂读不到系统焦点。仅对读取失败有限重读；
// 一旦确认其它应用在前台，立即拒绝，不通过再次激活抢回焦点。
func requireFrontmost(_ expected:pid_t,probe:()->pid_t? = {frontmostApplication()?.processIdentifier},
                      wait:(TimeInterval)->Void = pause)throws {
 for attempt in 0..<11 {
  if let actual=probe() {
   guard actual==expected else{throw Failure("Codex 不在前台；当前前台进程 \(actual)，目标进程 \(expected)；为避免抢焦点未发送")}
   return
  }
  if attempt<10 {wait(0.3)}
 }
 throw Failure("系统 AX 前台焦点连续读取失败（已重读 10 次）；未发送，请保持桌面解锁后重试")
}
final class Node {
 let e:AXUIElement?;let role:String;let title:String;let value:String;let sub:String;let enabled:Bool;let selected:Bool?;let expanded:Bool?;var children:[Node];weak var parent:Node?
 init(_ role:String,_ title:String="",_ value:String="",sub:String="",enabled:Bool=true,selected:Bool?=nil,expanded:Bool?=nil,children:[Node]=[],e:AXUIElement?=nil){self.role=role;self.title=title;self.value=value;self.sub=sub;self.enabled=enabled;self.selected=selected;self.expanded=expanded;self.children=children;self.e=e;for c in children{c.parent=self}}
 var all:[Node]{[self]+children.flatMap{$0.all}}
}
func snapshot(_ e:AXUIElement, includeHistory:Bool = true)throws->Node {
 var count=0
 func visit(_ e:AXUIElement,_ depth:Int)throws->Node {
  count+=1;guard depth<100 && count<25000 else{throw Failure("辅助功能树超出安全边界")}
  guard let role=read(e,"AXRole") as? String else{throw Failure("辅助功能元素读取失败，取消本次快照")}
  let title=read(e,"AXTitle") as? String ?? ""
  let expanded=role=="AXButton" && pinnedSectionNames.contains(title) ? read(e,"AXExpanded") as? Bool:nil
  let n=Node(role,title,read(e,"AXValue") as? String ?? "",sub:read(e,"AXSubrole") as? String ?? "",enabled:(read(e,"AXEnabled") as? Bool) ?? false,selected:read(e,"AXSelected") as? Bool,expanded:expanded,e:e)
  let externalWeb = role == "AXWebArea" && !((read(e,"AXURL") as? URL)?.absoluteString ?? String(describing:read(e,"AXURL") ?? "" as CFString)).hasPrefix("app://-/")
  if !externalWeb && role != "AXStaticText" && (includeHistory || !(n.sub == "AXLandmarkRegion" && ["对话","Conversation"].contains(n.title))) {
   var raw:CFTypeRef?;let r=AXUIElementCopyAttributeValue(e,"AXChildren" as CFString,&raw)
   guard r == .success || r == .noValue || r == .attributeUnsupported else{throw Failure("子元素读取失败：\(r.rawValue)")}
   for c in raw as? [AXUIElement] ?? []{let child=try visit(c,depth+1);child.parent=n;n.children.append(child)}
  }
  return n
 }
 return try visit(e,0)
}
let appNavigationNames:Set<String>=["应用导航","主导航","App navigation","Main navigation"]
let pinnedSectionNames:Set<String>=["置顶","Pinned"]
let pinnedListRoles:Set<String>=["AXList","AXOutline","AXTable"]
let unpin:Set<String>=["取消置顶聊天","Unpin chat"]
func pinnedSections(_ root:Node)->[(container:Node,toggle:Node)] {
 let nodes=root.all
 return nodes.compactMap { button in
  guard button.role=="AXButton",pinnedSectionNames.contains(button.title),let parent=button.parent else{return nil}
  // 新版把置顶按钮放进同名标题，列表仍在标题同级的分组内。
  if parent.role=="AXHeading" {
   guard parent.title==button.title,let section=parent.parent,section.role=="AXGroup",
         nodes.contains(where:{$0 === section}) else{return nil}
   return (section,button)
  }
  guard nodes.contains(where:{$0 === parent}) else{return nil}
  return (parent,button)
 }
}
func mostSpecific(_ candidates:[Node])->[Node] {
 candidates.filter{candidate in
  !candidates.contains{other in other !== candidate && other.all.contains{$0 === candidate}}
 }
}
func sidebars(_ root:Node)->[Node] {
 let complementary=root.all.filter{$0.sub=="AXLandmarkComplementary"}
 // 兼容 Codex 不同版本与本地化的导航标题，同时保留互补区域边界。
 let named=complementary.filter{$0.all.contains{$0.sub=="AXLandmarkNavigation" && appNavigationNames.contains($0.title)}}
 if named.count==1{return named}
 if !named.isEmpty {
  let pinned=named.filter{pinnedSections($0).count==1}
  return mostSpecific(pinned.isEmpty ? named:pinned)
 }
 // 辅助功能树可能保留导航语义但改了标题；唯一包含置顶分组的区域优先。
 let navigational=complementary.filter{$0.all.contains{$0.sub=="AXLandmarkNavigation"}}
 if navigational.count==1{return navigational}
 if !navigational.isEmpty {
  let pinned=navigational.filter{pinnedSections($0).count==1}
  if !pinned.isEmpty{return mostSpecific(pinned)}
  return mostSpecific(navigational)
 }
 // 最后只在互补区域或明确导航区中寻找具有置顶按钮的唯一容器；不按窗口位置猜侧栏。
 let pinned=complementary.filter{pinnedSections($0).count==1}
 if !pinned.isEmpty{return mostSpecific(pinned)}
 let navigation=root.all.filter{$0.sub=="AXLandmarkNavigation"}
 if navigation.count==1{return navigation}
 let pinnedNavigation=navigation.filter{pinnedSections($0).count==1}
 return mostSpecific(pinnedNavigation)
}
// 仅操作窗口顶部明确标注“显示”的按钮，不点击首页，也不猜测通用切换按钮。
// 悬停浮层即使已暴露置顶列表，也应固定展开，否则移开鼠标后列表会消失。
func sidebarRevealButton(_ root:Node)throws->Node? {
 let names:Set<String>=["显示侧边栏","Show sidebar"]
 let candidates=root.all.filter { node in
  guard node.role == "AXButton",names.contains(node.title) else{return false}
  var parent=node.parent
  while let p=parent {
   if p.sub == "AXLandmarkMain" || p.sub == "AXLandmarkRegion" {return false}
   if p.sub == "AXLandmarkBanner" {return true}
   parent=p.parent
  }
  return false
 }
 guard !candidates.isEmpty else{return nil}
 let button=try one(candidates,"显示侧边栏按钮不唯一，无法自动展开")
 guard button.enabled else{throw Failure("显示侧边栏按钮不可用")}
 return button
}
func revealSidebar(_ initial:Node,capture:()throws->Node,perform:(Node)throws->Void,
                   wait:()->Void = {pause(0.25)})throws->Node {
 guard let button=try sidebarRevealButton(initial) else{return initial}
 try perform(button)
 for _ in 0..<8 {
  wait()
  let fresh=try capture()
  if try sidebarRevealButton(fresh) == nil,sidebars(fresh).count==1{return fresh}
 }
 throw Failure("自动展开侧边栏后未确认固定展开状态，请手动点击顶部显示侧边栏后重试")
}
let composerNames:Set<String>=["和 Codex 一起工作","随心输入","Work with Codex","Ask anything"]
let sendNames:Set<String>=["发送","发送消息","发送提示","Send","Send message","Send prompt"]
let stopNames:Set<String>=["停止","停止生成","停止响应","Stop","Stop generating","Stop response","排队","Queue"]
func exact(_ s:String)->Bool{s.trimmingCharacters(in:.whitespacesAndNewlines)=="继续"}
func one(_ list:[Node],_ reason:String)throws->Node{guard list.count==1 else{throw Failure("\(reason)：找到 \(list.count) 个")};return list[0]}
struct Pins {
 let reliable:Bool;let rows:[Node];let reason:String
 var collapsedToggle:Node? = nil
}
func pinnedTarget(_ item:Node)->Node? {
 let markers=item.all.filter{$0.role=="AXButton" && unpin.contains($0.title)}
 guard markers.count==1 else{return nil}
 let legacy=item.children.filter{$0.role=="AXButton" && !$0.title.isEmpty && $0.all.contains{$0.role=="AXButton" && unpin.contains($0.title)}}
 if legacy.count==1{return legacy[0]}
 guard legacy.isEmpty else{return nil}
 // 新版界面把会话标题和取消置顶操作放在同一个有标题的 AXGroup 中，
 // 标题按钮与取消置顶按钮是该组中的兄弟节点。
 let containers=item.all.filter{$0.role=="AXGroup" && !$0.title.isEmpty && $0.all.contains(where:{$0 === markers[0]})}
 guard containers.count==1 else{return nil}
 let container=containers[0]
 let targets=container.all.filter{$0.role=="AXButton" && $0.title==container.title && !unpin.contains($0.title)}
 return targets.count==1 ? targets[0]:nil
}
func pins(_ root:Node)->Pins {
 let sides=sidebars(root)
 guard sides.count==1 else{return Pins(reliable:false,rows:[],reason:"无法唯一识别侧边栏")}
 let sections=pinnedSections(sides[0])
 guard sections.count==1 else{return Pins(reliable:false,rows:[],reason:"无法唯一识别置顶分组")}
 let (section,toggle)=sections[0]
 let lists=section.all.filter{pinnedListRoles.contains($0.role)}
 if lists.isEmpty,toggle.expanded==false {
  return Pins(reliable:false,rows:[],reason:"置顶分组已折叠",collapsedToggle:toggle.enabled ? toggle:nil)
 }
 guard lists.count==1 else{return Pins(reliable:false,rows:[],reason:"置顶分组内无法唯一识别会话列表（找到 \(lists.count) 个）")}
 let rows=lists[0].children.compactMap(pinnedTarget)
 guard rows.count==lists[0].children.count else{return Pins(reliable:false,rows:[],reason:"置顶列表存在无法唯一关联标题与取消置顶控件的行")}
 guard rows.allSatisfy({!$0.title.isEmpty}) else{return Pins(reliable:false,rows:[],reason:"置顶列表存在空会话标题")}
 guard Set(rows.map{$0.title}).count==rows.count else{return Pins(reliable:false,rows:[],reason:"置顶列表存在重名会话")}
 return Pins(reliable:true,rows:rows,reason:"置顶分组内每一行均有明确取消置顶按钮")
}
func readPinnedPage(_ initial:Node,retries:Int,capture:()throws->Node,
                    expand:((Node)throws->Void)?,wait:()->Void = {pause(0.3)})throws->(page:Node,inventory:Pins) {
 var page=initial
 var inventory=pins(page)
 var expanded=false
 for _ in 0..<retries where !inventory.reliable {
  if !expanded,let expand=expand,let toggle=inventory.collapsedToggle {
   try expand(toggle)
   expanded=true
  }
  wait()
  page=try capture()
  inventory=pins(page)
 }
 return (page,inventory)
}
func limitedTargets(_ requested:[String],_ inventory:Pins)throws->[String] {
 guard inventory.reliable else{throw Failure("限定目标无法从置顶列表核验：\(inventory.reason)")}
 var selected:[String]=[]
 for title in requested {
  guard inventory.rows.filter({$0.title==title}).count==1 else{throw Failure("限定目标不是唯一可确认的置顶会话：\(title)")}
  if !selected.contains(title){selected.append(title)}
 }
 return selected
}
func identity(_ root:Node)throws->String {
 let bar=try one(root.all.filter{$0.role=="AXToolbar" && ["聊天工具栏","Chat toolbar"].contains($0.title)},"当前活动会话工具栏不唯一")
 let title=root.title
 // 新版将可编辑的会话标题暴露为弹出按钮，旧版使用静态文本。
 let toolbarNodes=bar.all
 let titleButtons=toolbarNodes.filter{$0.role=="AXPopUpButton" && $0.title==title}
 let matchingText=toolbarNodes.contains{$0.role=="AXStaticText" && $0.value==title}
 guard !title.isEmpty,titleButtons.count<=1,(titleButtons.count==1 || matchingText) else{
  throw Failure("窗口标题未在聊天工具栏中确认当前会话")
 }
 let side=sidebars(root)
 guard side.count==1 else{throw Failure("会话在侧边栏不唯一，无法安全绑定身份")}
 let titleRows=side[0].all.filter{$0.role=="AXButton" && $0.title==title}
 guard !titleRows.isEmpty else{throw Failure("当前会话标题未出现在侧边栏，无法安全绑定身份")}
 if titleRows.count>1 {
  let selected=titleRows.filter{$0.selected == true}
  guard selected.count==1 else{throw Failure("当前活动会话标题有 \(titleRows.count) 个侧栏按钮，且无法唯一识别选中项（AXSelected：\(selected.count) 个）")}
 }
 return title
}
struct Ready {let input:Node;let button:Node;let scope:Node}
func ready(_ root:Node,allowDisabledSend:Bool = false)throws->Ready {
 let mains=root.all.filter{$0.sub=="AXLandmarkMain"};guard mains.count==1 else{throw Failure("主内容区域不唯一")}
 let main=mains[0]
 let input=try one(main.all.filter{$0.role=="AXTextArea" && composerNames.contains($0.title)},"消息 composer 不唯一")
 guard exact(input.value) else{throw Failure("composer 草稿不是恰好为继续")}
 guard input.enabled else{throw Failure("composer 被禁用或状态无法读取")}
 var parent=input.parent;var scope:Node?
 while let p=parent,p !== main {if p.all.contains(where:{$0.role=="AXButton" && (sendNames.contains($0.title)||stopNames.contains($0.title))}){scope=p;break};parent=p.parent}
 guard let scope=scope else{throw Failure("composer 周围没有可确认的发送按钮")}
 guard !scope.all.contains(where:{$0.role=="AXButton" && stopNames.contains($0.title)}) else{throw Failure("会话正在执行或显示排队按钮")}
 guard scope.all.filter({$0.role=="AXTextArea"}).count==1 else{throw Failure("发送区域有多个文本框")}
 let button=try one(scope.all.filter{$0.role=="AXButton" && sendNames.contains($0.title)},"发送按钮不唯一")
 guard allowDisabledSend || button.enabled else{throw Failure("发送按钮不可用")}
 return Ready(input:input,button:button,scope:scope)
}
// 标题先更新不代表该会话的草稿与发送区域已经恢复。有限重读，不写入草稿。
func waitForReadyTarget(_ title:String,initial:Node,allowDisabledSend:Bool = false,
                        capture:()throws->Node,waitForDisabledSend:Bool = false,
                        wait:(TimeInterval)->Void = {pause($0)})throws->Ready {
 var page=initial
 var waitingDisabled=false
 let delays:[TimeInterval]=waitForDisabledSend ? [0.25,0.5,1]+Array(repeating:1.0,count:28) : [0.25,0.5,1]
 for attempt in 0...delays.count {
  guard try identity(page)==title else{throw Failure("等待输入框恢复期间会话身份改变，禁止操作")}
  do{return try ready(page,allowDisabledSend:allowDisabledSend)}catch{
   if attempt==delays.count {throw error}
   // 长等待仅用于按钮暂时禁用；草稿变化、运行中等状态立即终止。
   if waitForDisabledSend {
    do {
     _=try ready(page,allowDisabledSend:true)
     if !waitingDisabled {log("等待发送按钮恢复",["会话":title,"最长等待秒数":30])}
     waitingDisabled=true
    } catch {
     if waitingDisabled || attempt>=3 {throw error}
    }
   }
  }
  wait(delays[attempt]);page=try capture()
 }
 throw Failure("输入框未能在等待期限内恢复")
}
// 只数“你说”消息块里恰好为继续的正文；绝不扫描侧边栏或 composer。
func userMessages(_ root:Node)->Int {
 let regions=root.all.filter{$0.sub=="AXLandmarkRegion" && ["对话","Conversation"].contains($0.title)}
 guard regions.count==1 else{return -1}
 var matches=0
 for parent in regions[0].all {
  for (index,heading) in parent.children.enumerated() where heading.role == "AXHeading" && ["你说：","You said:"].contains(heading.title) {
   var body:Node?
   for sibling in parent.children.dropFirst(index+1) {
    if sibling.role == "AXHeading" {break}
    if sibling.role == "AXGroup" && sibling.sub != "AXApplicationStatus" &&
       !sibling.all.contains(where:{
        if $0.role == "AXButton" {return !["显示更多","显示更少","Show more","Show less"].contains($0.title)}
        return ["AXTextArea","AXTextField","AXCheckBox"].contains($0.role)
       }) &&
       sibling.all.contains(where:{$0.role == "AXStaticText" && !$0.value.isEmpty}) {body=sibling;break}
   }
   guard let body=body else{return -1}
   // 折叠长消息的展开按钮属于正文容器，不能让其它可读用户消息的基线失效。
   // 按钮标签不计入正文；若折叠内容恰好只暴露“继续”，仍拒绝猜测隐藏正文。
   func bodyText(_ node:Node)->String {
    if node.role == "AXButton" {return ""}
    if node.role == "AXStaticText" {return node.value}
    return node.children.map{bodyText($0)}.joined()
   }
   let text=bodyText(body)
   if exact(text){
    guard !body.all.contains(where:{$0.role == "AXButton" && ["显示更多","Show more"].contains($0.title)}) else{return -1}
    matches+=1
   }
  }
 }
 return matches
}
func press(_ n:Node)throws{guard let e=n.e else{throw Failure("元素不存在")};let r=AXUIElementPerformAction(e,kAXPressAction as CFString);guard r == .success else{throw Failure("AXPress 返回 \(r.rawValue)")}}
func selfTest()throws {
 func check(_ ok:Bool,_ name:String)throws{guard ok else{throw Failure("测试失败：\(name)")};log("测试通过",["项目":name])}
 let desktop:[String:Any]=[kCGSessionOnConsoleKey as String:true,kCGSessionLoginDoneKey as String:true,"CGSSessionScreenIsLocked":false]
 try check(desktopProblem(desktop)==nil,"已登录未锁屏的控制台桌面可用")
 var locked=desktop;locked["CGSSessionScreenIsLocked"]=true
 try check(desktopProblem(locked)?.contains("已锁屏")==true,"锁屏原因单独报告")
 var loggedOut=desktop;loggedOut[kCGSessionLoginDoneKey as String]=false
 try check(desktopProblem(loggedOut)?.contains("退出登录")==true,"未完成登录原因单独报告")
 var remote=desktop;remote[kCGSessionOnConsoleKey as String]=false
 try check(desktopProblem(remote)?.contains("控制台")==true && desktopProblem(nil) != nil,"非控制台或会话不可读拒绝操作")
 var focusReads=0;var focusWaits=0
 try requireFrontmost(42,probe:{focusReads+=1;return focusReads<3 ? nil:42},wait:{_ in focusWaits+=1})
 try check(focusReads==3 && focusWaits==2,"系统焦点短暂不可读时有限重读后通过")
 focusReads=0;focusWaits=0
 do {
  try requireFrontmost(42,probe:{focusReads+=1;return 99},wait:{_ in focusWaits+=1})
  throw Failure("测试失败：其它应用在前台仍通过")
 }catch let e as Failure{try check(!e.description.hasPrefix("测试失败") && focusReads==1 && focusWaits==0,"真实切换到其它应用立即拒绝，不抢焦点")}
 focusReads=0;focusWaits=0
 do {
  try requireFrontmost(42,probe:{focusReads+=1;return nil},wait:{_ in focusWaits+=1})
  throw Failure("测试失败：持续无法读取焦点仍通过")
 }catch let e as Failure{try check(e.description.contains("连续读取失败") && focusReads==11 && focusWaits==10,"持续无法读取系统焦点时明确拒绝且有界退出")}
 focusReads=0
 do {
  try requireFrontmost(42,probe:{focusReads+=1;return focusReads==1 ? nil:99},wait:{_ in})
  throw Failure("测试失败：重读时切到其它应用仍通过")
 }catch let e as Failure{try check(!e.description.hasPrefix("测试失败") && focusReads==2,"重读期间确认其它前台应用时立即拒绝")}
 try check(exact(" \n继续\t") && !exact("继续吧") && !exact(""),"草稿精确匹配")
 let history=Node("AXGroup","",children:[Node("AXStaticText","","继续")])
 do{_=try ready(history);throw Failure("测试失败：历史误识别")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"历史继续不能作为草稿")}
 let row=Node("AXButton","测试会话",children:[Node("AXButton","取消置顶聊天")])
 let list=Node("AXList",children:[Node("AXGroup",children:[row])])
 let section=Node("AXGroup",children:[Node("AXButton","置顶"),list])
 let root=Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","应用导航",sub:"AXLandmarkNavigation"),section])])
 try check(pins(root).reliable && pins(root).rows.count==1,"明确置顶状态")
 let outlineRow=Node("AXGroup",children:[Node("AXButton","升级会话",children:[Node("AXButton","取消置顶聊天")])])
 let outline=Node("AXOutline",children:[outlineRow])
 let renamedSection=Node("AXGroup",children:[Node("AXButton","Pinned"),outline])
 let renamedSidebar=Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","Codex 导航",sub:"AXLandmarkNavigation"),renamedSection])
 let renamedRoot=Node("AXWindow",children:[renamedSidebar])
 try check(sidebars(renamedRoot).count==1 && pins(renamedRoot).reliable && pins(renamedRoot).rows.first?.title=="升级会话","升级后导航标题变化及 AXOutline 置顶列表仍可识别")
 let tableRow=Node("AXGroup",children:[Node("AXButton","表格目标",children:[Node("AXButton","取消置顶聊天")])])
 let tableSection=Node("AXGroup",children:[Node("AXButton","Pinned"),Node("AXTable",children:[tableRow])])
 let tableRoot=Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","主导航",sub:"AXLandmarkNavigation"),tableSection])])
 try check(pins(tableRoot).reliable && pins(tableRoot).rows.first?.title=="表格目标","AXTable 置顶列表仍逐行验证取消置顶标记")
 let unrelatedNavigation=Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","其它导航",sub:"AXLandmarkNavigation"),Node("AXButton","首页")])
 let multipleRegions=Node("AXWindow",children:[unrelatedNavigation,renamedSidebar])
 try check(sidebars(multipleRegions).count==1 && pins(multipleRegions).reliable,"多个导航区域中只选含明确置顶分组的侧栏")
 let landmarklessSidebar=Node("AXGroup",sub:"AXLandmarkComplementary",children:[renamedSection])
 let landmarklessRoot=Node("AXWindow",children:[landmarklessSidebar])
 try check(sidebars(landmarklessRoot).count==1 && pins(landmarklessRoot).reliable,"互补区域缺少导航标记时按唯一置顶分组识别")
 let secondPinnedRow=Node("AXButton","其它目标",children:[Node("AXButton","取消置顶聊天")])
 let secondPinned=Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","另一个导航",sub:"AXLandmarkNavigation"),Node("AXGroup",children:[Node("AXButton","Pinned"),Node("AXList",children:[Node("AXGroup",children:[secondPinnedRow])])])])
 let ambiguousSidebar=Node("AXWindow",children:[renamedSidebar,secondPinned])
 try check(sidebars(ambiguousSidebar).count==2 && !pins(ambiguousSidebar).reliable,"多个候选置顶侧栏仍拒绝自动选择")
 let groupedTitle=Node("AXButton","新版会话")
 let groupedRow=Node("AXGroup",children:[Node("AXGroup","新版会话",children:[groupedTitle,Node("AXGroup",children:[Node("AXButton","取消置顶聊天"),Node("AXButton","更多")])])])
 let groupedList=Node("AXList",children:[groupedRow])
 let groupedRoot=Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","应用导航",sub:"AXLandmarkNavigation"),Node("AXGroup",children:[Node("AXButton","置顶"),groupedList])])])
 try check(pins(groupedRoot).reliable && pins(groupedRoot).rows.first === groupedTitle,"新版分组置顶行可识别并绑定标题按钮")
 let duplicateGroupedRow=Node("AXGroup",children:[Node("AXGroup","新版会话",children:[Node("AXButton","新版会话"),Node("AXGroup",children:[Node("AXButton","取消置顶聊天")])])])
 groupedList.children.append(duplicateGroupedRow)
 try check(!pins(groupedRoot).reliable && pins(groupedRoot).reason.contains("重名"),"新版置顶结构仍拒绝重名会话")
 groupedList.children.removeLast()
 func headingPage(expanded:Bool?,lists:[Node])->Node {
  let toggle=Node("AXButton","置顶",expanded:expanded)
  let heading=Node("AXHeading","置顶",children:[toggle])
  let section=Node("AXGroup",children:[heading,Node("AXGroup",children:lists)])
  let recent=Node("AXGroup",children:[Node("AXList",children:[Node("AXButton","普通会话")])])
  return Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkComplementary",children:[section,recent])])
 }
 let headingList=Node("AXList",children:[Node("AXGroup",children:[Node("AXButton","预约会话",children:[Node("AXButton","取消置顶聊天")])])])
 let headingOpen=headingPage(expanded:true,lists:[headingList])
 try check(try limitedTargets(["预约会话"],pins(headingOpen))==["预约会话"],"新版标题内的置顶按钮关联同组列表，忽略普通会话列表")
 let ambiguousHeading=headingPage(expanded:true,lists:[Node("AXList"),Node("AXList")])
 try check(!pins(ambiguousHeading).reliable && pins(ambiguousHeading).collapsedToggle==nil,"新版置顶分组有多个列表时拒绝猜测")
 let headingClosed=headingPage(expanded:false,lists:[])
 var pinActions=0
 var pinCaptures=0
 let reopened=try readPinnedPage(headingClosed,retries:5,capture:{
  pinCaptures+=1
  return pinCaptures==1 ? headingClosed:headingOpen
 },expand:{toggle in
  try check(toggle.title=="置顶" && toggle.expanded==false,"只操作明确折叠的置顶按钮")
  pinActions+=1
 },wait:{})
 try check(pinActions==1 && pinCaptures==2 && reopened.inventory.reliable,"展开置顶组后从最新快照核验且只点击一次")
 let readOnly=try readPinnedPage(headingClosed,retries:1,capture:{headingClosed},expand:nil,wait:{})
 try check(!readOnly.inventory.reliable && readOnly.inventory.reason=="置顶分组已折叠","只读诊断准确报告折叠状态")
 let unknownHeading=headingPage(expanded:nil,lists:[])
 let unknown=try readPinnedPage(unknownHeading,retries:1,capture:{unknownHeading},expand:{_ in pinActions+=1},wait:{})
 try check(!unknown.inventory.reliable && pinActions==1,"展开状态未知且缺少列表时不点击")
 let show=Node("AXButton","显示侧边栏")
 let banner=Node("AXGroup",sub:"AXLandmarkBanner",children:[show])
 let folded=Node("AXWindow",children:[banner,Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","应用导航",sub:"AXLandmarkNavigation"),Node("AXButton","首页")])])
 var actions=0;var captures=0
 let expanded=try revealSidebar(folded,capture:{captures+=1;return captures==1 ? folded:root},perform:{node in
  try check(node === show,"折叠侧栏只点击顶部显示按钮，不点击首页")
  actions+=1
 },wait:{})
 try check(actions==1 && captures==2 && pins(expanded).reliable,"展开后等待新快照，恢复可靠置顶识别")
 _=try revealSidebar(expanded,capture:{throw Failure("展开状态不应重新读取")},perform:{_ in actions+=1},wait:{})
 try check(actions==1,"侧栏已展开时不重复切换")
 let hover=Node("AXWindow",children:[banner,root])
 _=try revealSidebar(hover,capture:{root},perform:{_ in actions+=1},wait:{})
 try check(actions==2,"悬停列表已可读时仍固定展开侧栏")
 let spoof=Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkMain",children:[Node("AXButton","显示侧边栏")]),Node("AXButton","Show sidebar")])
 try check(try sidebarRevealButton(spoof)==nil,"正文及无顶部区域约束的同名按钮不能触发展开")
 banner.children.append(Node("AXButton","Show sidebar"));banner.children.last?.parent=banner
 do{_=try sidebarRevealButton(folded);throw Failure("测试失败：重复展开按钮")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"重复展开按钮拒绝操作")}
 banner.children.removeLast()
 let disabled=Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkBanner",children:[Node("AXButton","显示侧边栏",enabled:false)])])
 do{_=try sidebarRevealButton(disabled);throw Failure("测试失败：禁用展开按钮")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"禁用展开按钮拒绝操作")}
 actions=0;captures=0
 do{_=try revealSidebar(folded,capture:{captures+=1;return folded},perform:{_ in actions+=1},wait:{});throw Failure("测试失败：侧栏未展开")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败") && actions==1 && captures==8,"展开超时有限重读且只点击一次")}
 let english=Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkBanner",children:[Node("AXButton","Show sidebar")])])
 try check(try sidebarRevealButton(english)?.title=="Show sidebar","英文显示侧边栏按钮兼容")
 let multi=Pins(reliable:true,rows:[Node("AXButton","你好"),Node("AXButton","hello"),Node("AXButton","其它会话")],reason:"测试")
 try check(try limitedTargets(["你好","hello"],multi)==["你好","hello"],"批量限定只选择两条指定会话")
 try check(try limitedTargets(["你好","hello","你好"],multi)==["你好","hello"],"批量限定重复标题去重")
 do{_=try limitedTargets(["你好","未置顶"],multi);throw Failure("测试失败：无效限定目标")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"批量包含无效目标时整体拒绝")}

 list.children.append(Node("AXGroup",children:[Node("AXButton","普通会话")]))
 try check(!pins(root).reliable,"不完整置顶扫描必须降级")
 let input=Node("AXTextArea","和 Codex 一起工作","继续")
 let button=Node("AXButton","发送")
 let scope=Node("AXGroup",children:[input,button])
 let main=Node("AXGroup",sub:"AXLandmarkMain",children:[scope])
 let page=Node("AXWindow",children:[main])
 try check(try ready(page).input === input,"正确 composer 和发送按钮")
 func loadingPage(_ draft:String,_ title:String="等待测试")->Node {
  Node("AXWindow",title,children:[Node("AXToolbar","聊天工具栏",children:[Node("AXStaticText","",title)]),Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","应用导航",sub:"AXLandmarkNavigation"),Node("AXButton",title)]),Node("AXGroup",sub:"AXLandmarkMain",children:[Node("AXGroup",children:[Node("AXTextArea","和 Codex 一起工作",draft),Node("AXButton","发送")])])])
 }
 let loading=loadingPage("和 Codex 一起工作\n");let loaded=loadingPage("继续")
 var reads=0
 let restored=try waitForReadyTarget("等待测试",initial:loading,capture:{reads+=1;return reads<2 ? loading:loaded},wait:{_ in})
 try check(exact(restored.input.value) && reads==2,"标题已匹配后等待占位输入框恢复为真实继续草稿")
 _=try waitForReadyTarget("等待测试",initial:loaded,capture:{throw Failure("不应重读已就绪输入框")},wait:{_ in})
 try check(true,"已就绪草稿不引入额外等待")
 reads=0
 do{_=try waitForReadyTarget("等待测试",initial:loading,capture:{reads+=1;return loadingPage("继续","其它会话")},wait:{_ in});throw Failure("测试失败：等待中身份变化")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败") && reads==1,"等待期间切换到其它会话时拒绝误用其继续草稿")}
 reads=0
 do{_=try waitForReadyTarget("等待测试",initial:loading,capture:{reads+=1;return loading},wait:{_ in});throw Failure("测试失败：占位提示超时")}catch let e as Failure{try check(e.description=="composer 草稿不是恰好为继续" && reads==3,"占位提示未恢复时有限重读后仍拒绝发送")}
 let disabledSend=Node("AXButton","发送",enabled:false)
 let waitingPage=Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkMain",children:[Node("AXGroup",children:[Node("AXTextArea","和 Codex 一起工作","继续"),disabledSend])])])
 try check(try ready(waitingPage,allowDisabledSend:true).button === disabledSend,"预约允许发送按钮因额度暂时禁用")
 do{_=try ready(waitingPage);throw Failure("测试失败：禁用发送按钮")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"正式执行及普通测试仍拒绝禁用发送按钮")}
 // 使用独立节点构造真实的按钮禁用状态。
 func disabledTarget()->Node {
  let target=loadingPage("继续")
  let area=target.all.first{$0.sub=="AXLandmarkMain"}!
  area.children=[Node("AXGroup",children:[Node("AXTextArea","和 Codex 一起工作","继续"),Node("AXButton","发送",enabled:false)])]
  area.children[0].parent=area
  return target
 }
 reads=0
 let resumed=try waitForReadyTarget("等待测试",initial:disabledTarget(),capture:{reads+=1;return reads<5 ? disabledTarget():loaded},waitForDisabledSend:true,wait:{_ in})
 try check(resumed.button.enabled && reads==5,"按钮超过原两秒窗口恢复后仍可继续检查")
 reads=0
 do{_=try waitForReadyTarget("等待测试",initial:disabledTarget(),capture:{reads+=1;return disabledTarget()},waitForDisabledSend:true,wait:{_ in});throw Failure("测试失败：永久禁用仍通过")}catch let e as Failure{try check(e.description=="发送按钮不可用" && reads==31,"按钮持续禁用时有界退出且不触发提交")}
 reads=0
 do{_=try waitForReadyTarget("等待测试",initial:disabledTarget(),capture:{reads+=1;return loadingPage("修改后的草稿")},waitForDisabledSend:true,wait:{_ in});throw Failure("测试失败：草稿被修改仍等待")}catch let e as Failure{try check(e.description=="composer 草稿不是恰好为继续" && reads==1,"等待按钮期间修改草稿立即终止")}
 let invalidWaitingPage=Node("AXWindow",children:[Node("AXGroup",sub:"AXLandmarkMain",children:[Node("AXGroup",children:[Node("AXTextArea","和 Codex 一起工作","其它草稿"),Node("AXButton","发送",enabled:false)])])])
 do{_=try ready(invalidWaitingPage,allowDisabledSend:true);throw Failure("测试失败：预约其它草稿")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"放宽发送按钮不放宽预约草稿要求")}
 scope.children.append(Node("AXButton","排队"))
 do{_=try ready(page);throw Failure("测试失败：运行状态")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"运行中禁止发送")}
 scope.children.removeLast();input.parent=scope
 let msg=Node("AXGroup",children:[Node("AXHeading","你说："),Node("AXGroup",children:[Node("AXStaticText","","继续")])])
 let conversation=Node("AXGroup","对话",sub:"AXLandmarkRegion",children:[msg]);main.children.append(conversation)
 try check(userMessages(page)==1,"用户消息块证据")
 try check(userMessages(root)==(-1),"缺失历史证据不得确认成功")
 let flat=Node("AXGroup",children:[Node("AXHeading","你说："),Node("AXGroup",children:[Node("AXStaticText","","你好")]),Node("AXStaticText","","7:57"),Node("AXHeading","ChatGPT 说："),Node("AXGroup",children:[Node("AXStaticText","","你好！")]),Node("AXHeading","你说："),Node("AXGroup",children:[Node("AXStaticText","","继续")]),Node("AXStaticText","","12:27"),Node("AXHeading","ChatGPT 说："),Node("AXGroup",children:[Node("AXStaticText","","你想继续哪件事？")])])
 let flatPage=Node("AXWindow",children:[Node("AXGroup","对话",sub:"AXLandmarkRegion",children:[flat])])
 try check(userMessages(flatPage)==1,"真实扁平多轮历史只计用户继续正文，不混入时间和助手回复")
 let collapsed=Node("AXGroup",children:[Node("AXGroup",children:[Node("AXHeading","较长任务说明",children:[Node("AXStaticText","","较长任务说明")]),Node("AXStaticText","","已经显示的长消息正文")]),Node("AXButton","显示更多",children:[Node("AXStaticText","","显示更多")])])
 let collapsedRows=Node("AXGroup",children:[Node("AXHeading","你说："),collapsed,Node("AXHeading","ChatGPT 说："),Node("AXGroup",children:[Node("AXStaticText","","答复")]),Node("AXHeading","你说："),Node("AXGroup",children:[Node("AXStaticText","","继续")])])
 let collapsedPage=Node("AXWindow",children:[Node("AXGroup","对话",sub:"AXLandmarkRegion",children:[collapsedRows])])
 try check(userMessages(collapsedPage)==1,"长消息含显示更多按钮不阻断后续继续消息基线")
 collapsedRows.children.removeLast(2)
 try check(userMessages(collapsedPage)==0,"只有折叠长消息时可建立零条继续基线")
 collapsed.children=[Node("AXStaticText","","继续"),Node("AXButton","显示更多")]
 try check(userMessages(collapsedPage)==(-1),"折叠后只暴露继续时不猜测隐藏正文")
 collapsed.children=[Node("AXStaticText","","其它正文"),Node("AXButton","未知操作")]
 try check(userMessages(collapsedPage)==(-1),"未知正文操作仍拒绝作为可靠基线")
 let fixture=base.appendingPathComponent("tests/真实AX消息历史.json")
 if fm.fileExists(atPath:fixture.path) {
  func decode(_ d:[String:Any])->Node {Node(d["role"] as? String ?? "",d["title"] as? String ?? "",d["value"] as? String ?? "",sub:d["sub"] as? String ?? "",children:(d["children"] as? [[String:Any]] ?? []).map{decode($0)})}
  let raw=try Data(contentsOf:fixture)
  let record=try JSONSerialization.jsonObject(with:raw) as! [String:Any]
  let captured=Node("AXWindow",children:[decode(record)])
  try check(userMessages(captured)==1,"真实发送后AX快照回放：恰好一条用户继续")
 }

 let externalSide=Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup",sub:"AXLandmarkMain")])
 root.children.append(externalSide)
 let invalidRow=list.children.removeLast()
 try check(pins(root).reliable && pins(root).rows.count==1,"工作区侧栏不能冒充应用导航侧栏")
 list.children.append(invalidRow)

 scope.children.removeAll();scope.children=[Node("AXTextArea","和 Codex 一起工作","继续",enabled:false),button]
 for c in scope.children{c.parent=scope}
 do{_=try ready(page);throw Failure("测试失败：禁用输入框")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"禁用输入框禁止发送")}
 scope.children=[Node("AXTextArea","和 Codex 一起工作","继续吧"),button]
 for c in scope.children{c.parent=scope}
 do{_=try ready(page);throw Failure("测试失败：其它草稿")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"其它草稿禁止发送")}
 list.children=[]
 try check(pins(root).reliable && pins(root).rows.isEmpty,"可靠空置顶列表不得降级发送")
 section.children.removeLast()
 try check(!pins(root).reliable,"折叠置顶列表只能降级")
 let titleNode=Node("AXStaticText","","测试会话")
 let toolbar=Node("AXToolbar","聊天工具栏",children:[titleNode])
 let side=Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","应用导航",sub:"AXLandmarkNavigation"),Node("AXButton","测试会话")])
 let identified=Node("AXWindow","测试会话",children:[toolbar,side])
 try check(try identity(identified)=="测试会话","窗口工具栏侧边栏三方身份一致")
 side.children.append(Node("AXButton","测试会话"))
 do{_=try identity(identified);throw Failure("测试失败：重名身份")}catch let e as Failure{try check(!e.description.hasPrefix("测试失败"),"重名会话拒绝识别")}
 let duplicateToolbar=Node("AXToolbar","聊天工具栏",children:[Node("AXStaticText","","升级后会话")])
 let selectedSide=Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","主导航",sub:"AXLandmarkNavigation"),Node("AXButton","升级后会话",selected:true),Node("AXButton","升级后会话",selected:false)])
 let selectedIdentity=Node("AXWindow","升级后会话",children:[duplicateToolbar,selectedSide])
 try check(try identity(selectedIdentity)=="升级后会话","新版重复标题按钮按唯一 AXSelected 项确认当前会话")
 let ambiguousSide=Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","主导航",sub:"AXLandmarkNavigation"),Node("AXButton","升级后会话",selected:true),Node("AXButton","升级后会话",selected:true)])
 let ambiguousIdentity=Node("AXWindow","升级后会话",children:[duplicateToolbar,ambiguousSide])
 do{_=try identity(ambiguousIdentity);throw Failure("测试失败：多个选中项身份")}catch let e as Failure{try check(e.description.contains("AXSelected：2 个"),"侧栏有多个同名选中项时拒绝身份")}
 let repeatedTitleToolbar=Node("AXToolbar","聊天工具栏",children:[Node("AXStaticText","","新版重复标题"),Node("AXStaticText","","新版重复标题"),Node("AXStaticText","","Codex")])
 let repeatedTitleSide=Node("AXGroup",sub:"AXLandmarkComplementary",children:[Node("AXGroup","主导航",sub:"AXLandmarkNavigation"),Node("AXButton","新版重复标题")])
 let repeatedToolbarTitle=Node("AXWindow","新版重复标题",children:[repeatedTitleToolbar,repeatedTitleSide])
 try check(try identity(repeatedToolbarTitle)=="新版重复标题","新版工具栏重复同一会话标题仍按窗口标题确认")
 let wrongToolbarTitle=Node("AXWindow","新版重复标题",children:[Node("AXToolbar","聊天工具栏",children:[Node("AXStaticText","","其它会话")]),repeatedTitleSide])
 do{_=try identity(wrongToolbarTitle);throw Failure("测试失败：工具栏标题不匹配")}catch let e as Failure{try check(e.description.contains("窗口标题未在聊天工具栏中确认"),"工具栏缺少窗口标题时拒绝绑定")}
 func popupTitlePage(_ titles:[String])->Node {
  let toolbar=Node("AXToolbar","聊天工具栏",children:titles.map{Node("AXPopUpButton",$0)})
  let sidebar=Node("AXGroup",sub:"AXLandmarkComplementary",children:[
   Node("AXGroup","应用导航",sub:"AXLandmarkNavigation"),Node("AXButton","测试会话")
  ])
  return Node("AXWindow","测试会话",children:[toolbar,sidebar])
 }
 try check(try identity(popupTitlePage(["测试会话"]))=="测试会话","新版工具栏弹出按钮可确认会话标题")
 for titles in [["其它会话"],["测试会话","测试会话"]] {
  do {
   _=try identity(popupTitlePage(titles))
   throw Failure("测试失败：接受了不匹配或重复的标题按钮")
  } catch let error as Failure {
   try check(error.description.contains("窗口标题未在聊天工具栏中确认"),"弹出按钮不匹配或重复时拒绝绑定")
  }
 }

}
func desktopProblem(_ session:[String:Any]?)->String? {
 guard let session=session else{return "无法读取 macOS 图形会话状态"}
 if session["CGSSessionScreenIsLocked"] as? Bool == true {return "桌面已锁屏，请在本机解锁"}
 guard session[kCGSessionLoginDoneKey as String] as? Bool == true else{return "本机桌面尚未完成登录或已退出登录"}
 guard session[kCGSessionOnConsoleKey as String] as? Bool == true else{return "当前用户不在控制台图形会话，可能切换了用户或通过远程会话启动"}
 return nil
}
func requireInteractiveDesktop()throws {
 if let problem=desktopProblem(CGSessionCopyCurrentDictionary() as? [String:Any]) {throw Failure(problem)}
}
// 权限预检只查询系统信任状态，不读取聊天、不激活目标应用。
func checkAccessibilityPermission(prompt:Bool)throws {
 let trusted = prompt
  ? AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary)
  : AXIsProcessTrusted()
 let executable=URL(fileURLWithPath:CommandLine.arguments[0]).resolvingSymlinksInPath().path
 log("辅助功能权限检查",["已授权":trusted,"程序路径":executable,"启动终端":ProcessInfo.processInfo.environment["TERM_PROGRAM"] ?? "未提供终端标识"])
 guard trusted else {
  if prompt,let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
   let opened=NSWorkspace.shared.open(url)
   log("辅助功能授权引导",["已打开系统设置":opened])
  }
  print("请在 系统设置 → 隐私与安全性 → 辅助功能 中，开启实际运行命令的终端（例如 Terminal、iTerm 或 Codex）。")
  print("若系统列出 codex-continue，请开启它；需要手动添加时按 +、Command+Shift+G，输入：\(executable)")
  print("如果已经开启但仍失败，请移除对应旧条目后重新添加；重新编译或移动程序后可能需要重新授权。")
  print("授权后请回到同一个终端，重新运行 codex-continue.sh --check-permissions，通过后再预约。")
  throw Failure("缺少辅助功能权限；尚未建立预约，也未发送消息。授权必须由你在系统设置中完成")
 }
}
let rawArgs=Array(CommandLine.arguments.dropFirst())
let schedulingPreflight=rawArgs == ["--preflight"]
let inspectPreflight=rawArgs == ["--preflight-inspect"]
let isPreflight=schedulingPreflight || inspectPreflight
let args=schedulingPreflight ? ["--test"] : (inspectPreflight ? ["--inspect"]:rawArgs)
func run()throws->Int32 {
 // 这是进程启动后的首次查询，尚未切换应用；系统 AX 初始化前可能读不到焦点。
 // 仅用它记录返回目标，切换后的安全判断一律使用实时 AX 查询。
 let launchingApp=NSWorkspace.shared.frontmostApplication
 if args==["--check-desktop"] {
  if let problem=desktopProblem(CGSessionCopyCurrentDictionary() as? [String:Any]) {
   print(problem);return 5
  }
  print("本机桌面已登录且未锁屏");return 0
 }
 if args==["--self-test"]{try selfTest();return 0}
 if args==["--check-permissions"] || args==["--request-permissions"] {
  try checkAccessibilityPermission(prompt:args==["--request-permissions"]);return 0
 }
 let allowed:Set<String>=["--inspect","--test","--run-now","--current-only","--expect-title","--pinned-title","--self-test"]
 for (i,arg) in args.enumerated() where !(i>0 && ["--expect-title","--pinned-title"].contains(args[i-1])) {guard allowed.contains(arg) else{throw Failure("未知参数：\(arg)")}}
 guard args.filter({["--inspect","--test","--run-now"].contains($0)}).count==1 else{throw Failure("诊断、测试、执行模式必须且只能选一个")}
 guard args.contains("--inspect") || args.contains("--test") || args.contains("--run-now") else{throw Failure("请使用入口脚本预约，或指定 --inspect / --test / --run-now")}
 let current=args.contains("--current-only")
 let pinnedIndices=args.indices.filter{args[$0]=="--pinned-title"}
 var pinnedTitles:[String]=[]
 for index in pinnedIndices {
  guard index+1<args.count,!args[index+1].hasPrefix("--"),!args[index+1].isEmpty else{throw Failure("置顶标题限定缺少有效标题")}
  pinnedTitles.append(args[index+1])
 }
 guard pinnedTitles.isEmpty || !current else{throw Failure("置顶标题限定不能与仅当前模式混用")}

 let guardIndex=args.firstIndex(of:"--expect-title")
 let expected=guardIndex.flatMap{ $0+1<args.count ? args[$0+1]:nil }
 guard !current || expected != nil else{throw Failure("仅当前会话模式必须提供 --expect-title 精确标题")}
 if isPreflight {try checkAccessibilityPermission(prompt:true)}
 let lockPath=base.appendingPathComponent(".执行锁").path
 let fd=open(lockPath,O_CREAT|O_RDWR,0o600)
 guard fd>=0 else{throw Failure("执行锁文件不可写，请检查项目目录权限：\(String(cString:strerror(errno)))")}
 defer{close(fd)}
 guard flock(fd,LOCK_EX|LOCK_NB)==0 else{throw Failure("另一个实例正在执行，请等待其结束后重试")}
 if isPreflight {log("检查通过",["项目":"运行互斥锁","详情":"没有其它实例正在操作界面"])}
 try requireInteractiveDesktop()
 if isPreflight {log("检查通过",["项目":"桌面状态","详情":"当前为已登录且未锁屏的本机图形会话"])}
 guard AXIsProcessTrusted() else{throw Failure("缺少辅助功能权限；请在同一个终端运行 codex-continue.sh --request-permissions 完成授权后重试")}
 let apps=NSRunningApplication.runningApplications(withBundleIdentifier:"com.openai.codex")
 guard apps.count==1 else{throw Failure("未找到唯一的 com.openai.codex 进程，请先打开并登录 Codex 桌面应用")}
 if isPreflight {log("检查通过",["项目":"目标应用","详情":"已找到唯一的 Codex 桌面应用进程；登录状态仍需由实际界面判断"])}
 let app=apps[0];let ax=AXUIElementCreateApplication(app.processIdentifier);AXUIElementSetMessagingTimeout(ax,1)
 _=AXUIElementSetAttributeValue(ax,"AXManualAccessibility" as CFString,kCFBooleanTrue)
 _=AXUIElementSetAttributeValue(ax,"AXEnhancedUserInterface" as CFString,kCFBooleanTrue)
 // 在切换到 Codex 前记录启动应用；正常返回及抛错都会执行恢复。
 defer {
  if schedulingPreflight,let caller=launchingApp,caller.processIdentifier != app.processIdentifier,
     !caller.isTerminated,frontmostApplication()?.processIdentifier==app.processIdentifier {
   _=caller.activate()
   for _ in 0..<10 {
    if frontmostApplication()?.processIdentifier==caller.processIdentifier{break}
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.1))
   }
   let restored=frontmostApplication()?.processIdentifier==caller.processIdentifier
   log("返回启动应用",["成功":restored,"应用":caller.localizedName ?? "启动终端"])
  }
 }
 if schedulingPreflight {log("启动应用",["标识":launchingApp?.bundleIdentifier ?? "未知"])}
 if !args.contains("--inspect"){app.activate()}
 pause(1)
 if !args.contains("--inspect") {try requireFrontmost(app.processIdentifier)}
 var windows:[AXUIElement]=[]
 for attempt in 0..<3 {
  windows=(read(ax,"AXChildren") as? [AXUIElement] ?? []).filter{read($0,"AXRole") as? String == "AXWindow"}
  if !windows.isEmpty{break}
  if attempt<2{pause(0.5)}
 }
 log("运行环境",["进程":Int(app.processIdentifier),"名称":app.localizedName ?? "","架构":ProcessInfo.processInfo.machineArchitecture,"窗口数":windows.count])
 // 仅使用系统明确报告的焦点窗口，禁止按窗口数组顺序猜测。
 for w in windows{log("窗口",["标题":read(w,"AXTitle") as? String ?? ""])}
 guard !windows.isEmpty else{throw Failure("没有可操作窗口")}
 guard let focused=read(ax,"AXFocusedWindow"),let window=windows.first(where:{CFEqual($0,focused)}) else{throw Failure("当前活动会话无法可靠识别：AXFocusedWindow 不存在或不属于应用窗口")}

 func capture(_ history:Bool)throws->Node {
  var last:Error=Failure("未读取快照")
  for attempt in 0..<3 {
   do{return try snapshot(window,includeHistory:history)}catch{last=error;if attempt<2{pause(0.2)}}
  }
  throw last
 }
 func get(_ history:Bool = true)throws->Node {
  let page=try capture(history)
  // --inspect 保持纯读取；测试、预约预检和正式执行均适配折叠侧栏。
  guard !args.contains("--inspect") else{return page}
  return try revealSidebar(page,capture:{try capture(history)},perform:{button in
   try requireInteractiveDesktop()
   try requireFrontmost(app.processIdentifier)
   guard let focused=read(ax,"AXFocusedWindow"),CFEqual(focused,window) else{throw Failure("展开侧边栏前焦点窗口改变，请保持 Codex 在前台后重试")}
   try press(button)
   log("自动展开侧边栏",["说明":"已点击顶部显示侧边栏，等待固定侧栏加载；未发送消息"])
  })
 }
 func expandPinnedSection(_ toggle:Node)throws {
  try requireInteractiveDesktop()
  try requireFrontmost(app.processIdentifier)
  guard let focused=read(ax,"AXFocusedWindow"),CFEqual(focused,window) else{
   throw Failure("展开置顶分组前焦点窗口改变")
  }
  guard let element=toggle.e,read(element,"AXRole") as? String=="AXButton",
        let title=read(element,"AXTitle") as? String,pinnedSectionNames.contains(title),
        let expanded=read(element,"AXExpanded") as? Bool,
        read(element,"AXEnabled") as? Bool==true else{throw Failure("无法重新确认置顶分组展开按钮")}
  if expanded{return}
  try press(toggle)
  log("自动展开置顶分组",["说明":"已点击明确处于折叠状态的置顶按钮，等待列表加载"])
 }
 let expandPins:((Node)throws->Void)?=args.contains("--inspect") ? nil:expandPinnedSection
 // 切换会话时窗口标题、工具栏和正文可能分别刷新，重读直到同一份快照能确认目标。
 func targetPage(_ title:String,history:Bool)throws->Node {
  for attempt in 0..<5 {
   try requireInteractiveDesktop()
   try requireFrontmost(app.processIdentifier)
   guard let focused=read(ax,"AXFocusedWindow"),CFEqual(focused,window) else{
    throw Failure("加载目标期间焦点窗口改变")
   }
   let page=try get(history)
   do {
    let actual=try identity(page)
    guard actual==title else{throw Failure("切换后仍为会话「\(actual)」，禁止操作")}
    return page
   } catch {
    if attempt==4 {throw error}
    pause(0.5)
   }
  }
  throw Failure("未能确认目标会话")
 }
 var initial=try get(false)
 if isPreflight {log("检查通过",["项目":"应用窗口与辅助功能读取","详情":"已读取焦点窗口的辅助功能树"])}
 let p:Pins
 if current {
  p=Pins(reliable:false,rows:[],reason:"仅当前会话限定，未枚举置顶目标")
 }else{
  (initial,p)=try readPinnedPage(initial,retries:5,capture:{try get(false)},expand:expandPins)
 }
 if schedulingPreflight {
  guard p.reliable else{throw Failure("预约前无法可靠识别置顶列表：\(p.reason)。请展开侧边栏和置顶分组，确保会话标题唯一后重试；预约不会降级到其它会话")}
  guard !p.rows.isEmpty else{throw Failure("置顶列表为空。请先置顶至少一个已保存且标题唯一的目标会话，并在输入框写好继续，不要发送")}
  log("检查通过",["项目":"置顶目标列表","详情":"可靠识别 \(p.rows.count) 个置顶会话，接下来逐个检查提交条件"])
 }
 let originalTitle=isPreflight ? try? identity(initial):nil
 let inventoryEvent:String
 if current {inventoryEvent="仅当前会话限定，未扫描置顶会话"}
 else if p.reliable {inventoryEvent="已可靠识别置顶会话"}
 else if !pinnedTitles.isEmpty || args.contains("--inspect") {inventoryEvent="无法可靠识别置顶会话"}
 else {inventoryEvent="无法可靠识别置顶，降级当前活动会话"}
 log(inventoryEvent,["原因":p.reason,"置顶会话":p.rows.map{$0.title}])
 if args.contains("--inspect") {
  let diagnostic=try get()
  if inspectPreflight {
   _=try identity(diagnostic)
   log("检查通过",["项目":"只读诊断目标","详情":"当前会话可可靠识别；只读预约不要求预填继续或发送按钮可用"])
  }
  do{log("当前活动会话",["标题":try identity(diagnostic)])}catch{log("当前活动会话无法可靠识别",["原因":"\(error)"])}
  do{_=try ready(diagnostic);log("当前提交条件满足，未发送")}catch{log("当前提交条件不满足",["原因":"\(error)"])}
  if current,let expected=expected {
   let full=diagnostic
   guard try identity(full)==expected else{throw Failure("只读历史核验会话不符合限定标题")}
   log("只读用户消息核验",["会话":expected,"用户继续消息数":userMessages(full),"说明":"未执行发送动作"])
  }
  for n in diagnostic.all where n.role=="AXTextArea"{log("输入框",["标签":n.title,"恰好继续":exact(n.value),"可用":n.enabled,"字符数":n.value.count])}
  return 0
 }
 let targets:[String]
 if !pinnedTitles.isEmpty {
  targets=try limitedTargets(pinnedTitles,p)
 }else if current || !p.reliable {
  do {let id=try identity(initial);guard expected == nil || expected==id else{throw Failure("当前会话不符合测试限定标题")};targets=[id]}catch{log("当前活动会话无法可靠识别",["原因":"\(error)"]);return 2}
 }else{targets=p.rows.map{$0.title}}
 var attempted=Set<String>()
 var checkedCount=0;var confirmedCount=0;var uncertainCount=0;var skippedCount=0
 for title in targets {
  do {
   var page=try get(false)
   if !current && p.reliable {
    let fresh:Pins
    (page,fresh)=try readPinnedPage(page,retries:3,capture:{try get(false)},expand:expandPins)
    guard fresh.reliable else{throw Failure("置顶列表读取仍不可靠：\(fresh.reason)") }
    let row=try one(fresh.rows.filter{$0.title==title},"目标已取消置顶或不唯一")
    guard !row.all.contains(where:{$0.sub=="AXApplicationStatus" && ["处理中","In progress"].contains($0.title)}) else{throw Failure("侧边栏显示任务运行中")}
    if (try? identity(page)) != title {
     try requireFrontmost(app.processIdentifier)
     guard let focused=read(ax,"AXFocusedWindow"),CFEqual(focused,window) else{
      throw Failure("切换目标前焦点窗口改变")
     }
     try press(row)
     pause(0.25)
     page=try targetPage(title,history:false)
    }
   }
   guard try identity(page)==title else{throw Failure("切换后会话身份不符，禁止操作")}
   page=try targetPage(title,history:true)
   let checkedReady:Ready
   do{checkedReady=try waitForReadyTarget(title,initial:page,allowDisabledSend:schedulingPreflight,capture:{
    try requireInteractiveDesktop()
    try requireFrontmost(app.processIdentifier)
    guard let focused=read(ax,"AXFocusedWindow"),CFEqual(focused,window) else{throw Failure("等待期间焦点窗口改变")}
    page=try get();return page
   },waitForDisabledSend:args.contains("--run-now"))}catch{
    log("目标输入框诊断",["会话":title,"窗口标题":page.title,"输入框":page.all.filter{["AXTextArea","AXTextField"].contains($0.role)}.map{["标签":$0.title,"恰好继续":exact($0.value),"字符数":$0.value.count] as [String:Any]},"主区域数":page.all.filter{$0.sub=="AXLandmarkMain"}.count])
    throw error
   }
   // 只读测试也校验正式执行的焦点条件，不能把后台可读误报为可发送。
   try requireInteractiveDesktop()
   try requireFrontmost(app.processIdentifier)
   guard let focused=read(ax,"AXFocusedWindow"),CFEqual(focused,window) else{throw Failure("检查期间焦点窗口改变，请保持 Codex 在前台后重试")}
   let diagnosticBaseline=userMessages(page)
   guard diagnosticBaseline>=0 else{throw Failure("无法建立用户消息基线，未发送；请检查用户消息正文是否可读或包含未知控件")}
   if args.contains("--test"){checkedCount+=1;log("目标识别通过，未发送",["会话":title,"用户继续消息基线":diagnosticBaseline,"发送按钮可用":checkedReady.button.enabled]);continue}
   try requireFrontmost(app.processIdentifier)
   // 重建树并重新验证，绝不依赖之前保存的输入框或按钮。
   page=try get();guard try identity(page)==title else{throw Failure("提交前会话发生变化")}
   try requireInteractiveDesktop()
   let r=try ready(page);let before=userMessages(page)
   guard before>=0 else{throw Failure("无法建立用户消息基线，未发送")}
   guard !attempted.contains(title) else{throw Failure("本次运行已经尝试过此会话")}
   try requireFrontmost(app.processIdentifier)
   guard let focused=read(ax,"AXFocusedWindow"),CFEqual(focused,window),
         let input=r.input.e,exact(read(input,"AXValue") as? String ?? ""),let b=r.button.e,(read(b,"AXEnabled") as? Bool)==true,read(window,"AXTitle") as? String==title else{throw Failure("提交前最后检查失败")}
   attempted.insert(title)
   log("准备单次提交",["会话":title,"原用户继续消息数":before])
   let result=AXUIElementPerformAction(b,kAXPressAction as CFString)
   log("操作已触发",["会话":title,"AX返回码":result.rawValue])
   var confirmed=false
   for _ in 0..<12 {
    pause(0.25)
    guard let after=try? get(),(try? identity(after))==title else{break}
    if userMessages(after)>before {log("消息已提交至界面历史",["会话":title,"证据":"新增你说消息块且正文恰好继续","服务端接收":"无法由AX独立证明"]);confirmed=true;confirmedCount+=1;break}
   }
   if !confirmed{uncertainCount+=1;log("结果不确定，不重发",["会话":title,"原因":"未确认新增用户消息；输入框清空不能独立证明成功"])}
  } catch {skippedCount+=1;log("跳过",["会话":title,"原因":"\(error)"])}
 }
 if isPreflight,let original=originalTitle,frontmostApplication()?.processIdentifier==app.processIdentifier,
    let focused=read(ax,"AXFocusedWindow"),CFEqual(focused,window),
    let page=try? get(false),(try? identity(page)) != original {
  let originalRows=sidebars(page).flatMap{$0.all}.filter{$0.role == "AXButton" && $0.title==original}
  if originalRows.count==1 {try? press(originalRows[0])}
 }
 let outcome = args.contains("--test") ? (checkedCount>0 ? "只读预检通过":"没有目标通过预检") : (attempted.isEmpty ? "未提交任何消息" : (uncertainCount>0 ? "存在不确定结果，请人工核对，勿重发":"已确认新增界面历史消息"))
 log("一次执行结束",["已尝试数":attempted.count,"已确认提交数":confirmedCount,"不确定数":uncertainCount,"跳过数":skippedCount,"预检通过数":checkedCount,"结果":outcome])
 if args.contains("--test") {return checkedCount>0 ? 0:3}
 return attempted.isEmpty ? 3:(uncertainCount>0 ? 4:0)
}
do {exit(try run())} catch {log("失败",["原因":"\(error)"]);exit(2)}
extension ProcessInfo {var machineArchitecture:String {var info=utsname();uname(&info);return withUnsafePointer(to:&info.machine){$0.withMemoryRebound(to:CChar.self,capacity:1){String(cString:$0)}}}}
