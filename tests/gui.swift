import ApplicationServices
// 仅验证测试环境，不激活窗口、不写入界面、不按任意标题点击。
import Cocoa

guard CommandLine.arguments.count == 1 else {
  print("已停用按控件标题点击的测试入口。请使用 --inspect 进行只读诊断。")
  exit(2)
}
let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
print("应用实例数", apps.count, "辅助功能权限", AXIsProcessTrusted())
exit(apps.count == 1 && AXIsProcessTrusted() ? 0 : 2)
