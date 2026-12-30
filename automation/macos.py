"""用户级一次性 LaunchAgent、防休眠断言和系统通知。"""

import json
import os
import plistlib
import subprocess
import sys
import time
import uuid
from pathlib import Path

from . import storage as db

BASE = Path(__file__).resolve().parents[1]


class Power:
    """断言绑定当前进程，正常退出、取消及异常退出都会释放。"""

    def __init__(self):
        self.children = {}

    def set(self, flag, enabled):
        child = self.children.get(flag)
        if child and child.poll() is not None:
            raise ValueError("防休眠进程异常退出")
        if enabled and not child:
            self.children[flag] = subprocess.Popen(["/usr/bin/caffeinate", flag, "-w", str(os.getpid())])
            if flag == "-d":
                self.children["wake"] = subprocess.Popen(["/usr/bin/caffeinate", "-u", "-t", "2"])
        if not enabled and child:
            self.stop(flag)
            if flag == "-d":
                self.stop("wake")

    def stop(self, flag):
        child = self.children.pop(flag, None)
        if child and child.poll() is None:
            child.terminate()
            child.wait()

    def close(self):
        for flag in list(self.children):
            self.stop(flag)


def notification(job, code, results):
    if not job["config"]["notifications"]["enabled"] or job["mode"] == "now":
        return
    # 仅生成固定文案和计数，异常详情、路径及会话标题不进入通知。
    label = {
        0: "已完成",
        2: "已停止",
        3: "全部跳过",
        4: "请人工核对，勿重发",
        6: "部分成功",
        130: "已取消",
    }.get(code, "执行异常")
    ok = sum(value.startswith("已确认") for value in results.values())
    unsure = sum(value.startswith("结果不确定") for value in results.values())
    body = f"{label}，已确认 {ok} 个，未发送 {len(results) - ok - unsure} 个，不确定 {unsure} 个"
    if job["mode"] == "inspect":
        body = "只读诊断" + label
    try:
        subprocess.run(
            ["/usr/bin/osascript", "-e", f'display notification "{body}" with title "Codex 自动继续"'],
            check=True,
            capture_output=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        print("系统通知不可用，执行结果已写入报告。")


def bootstrap(token, arguments, *, restart_on_failure=False):
    # 仅加载到本次登录的 GUI 域，不写入开机自启目录。
    label = "local.codex-continue." + token
    domain = f"gui/{os.getuid()}"
    path = db.STATE / (label + ".plist")
    output = db.STATE / (token + ".log")
    db.STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    output.touch(mode=0o600)
    agent = {
        "Label": label,
        "RunAtLoad": True,
        "KeepAlive": {"SuccessfulExit": False} if restart_on_failure else False,
        "ProcessType": "Interactive",
        "ProgramArguments": [sys.executable, "-B", "-u", str(BASE / "schedule.py"), *arguments],
        "StandardOutPath": str(output),
        "StandardErrorPath": str(output),
        "EnvironmentVariables": {
            "CODEX_CONTINUE_HOME": str(db.HOME),
            "CODEX_CONTINUE_NATIVE_ARCH": os.environ.get("CODEX_CONTINUE_NATIVE_ARCH", ""),
            "PYTHONUTF8": "1",
        },
    }
    try:
        path.write_bytes(plistlib.dumps(agent))
        subprocess.run(["/bin/launchctl", "bootstrap", domain, str(path)], check=True, timeout=10)

    finally:
        path.unlink(missing_ok=True)
    return output


def background_permission(prompt=False):
    # 使用与实际预约完全相同的 launchd → Python → Swift 启动链。
    token = str(uuid.uuid4())
    option = "--request-permissions" if prompt else "--check-permissions"
    output = bootstrap(token, [option])
    domain = f"gui/{os.getuid()}/local.codex-continue.{token}"
    try:
        for _ in range(100):
            for line in output.read_text(encoding="utf-8", errors="replace").splitlines():
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(row, dict) or row.get("事件") != "辅助功能权限检查":
                    continue
                if row.get("已授权") is True:
                    print("后台辅助功能权限已通过。")
                    return 0
                if prompt:
                    time.sleep(1)
                print(
                    "后台进程缺少辅助功能权限。请运行 ./codex-continue.sh --request-background-permissions，"
                    "在系统设置中为实际显示的后台启动项授权，再用 --check-background-permissions 复查。"
                    "如需前台预约，可显式使用 --foreground。"
                )
                print("后台解释器", sys.executable, "辅助程序", BASE / "bin/codex-continue")
                return 2
            time.sleep(0.1)
        raise ValueError("后台权限检查超时，未建立预约")
    finally:
        subprocess.run(
            ["/bin/launchctl", "bootout", domain], check=False, capture_output=True, timeout=5
        )
        output.unlink(missing_ok=True)
