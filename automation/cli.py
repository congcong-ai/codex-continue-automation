"""严格解析公开入口。内部执行令牌不作为普通执行参数接受。"""

import argparse
import re


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ValueError("参数无效、缺失或互相冲突，请使用 --help 查看用法")


HELP = """Codex 自动继续（macOS）
  无参数                         列出可预约会话，预约后在原终端跟踪至结束
  --foreground / --background    前台等待或交由用户级 launchd 等待
  --detach                       后台预约成功后立即退出终端跟踪
  --timeout 秒 --interval 秒      有效期、禁用按钮的轮询间隔
  --idle 秒 --wake-before 秒      用户空闲阈值、提前唤醒时间
  --no-notify                    仅本次关闭通知
  --status / --follow / --history 查看状态、实时进度或最近报告
  --reschedule [时间] / --cancel  修改时间或取消当前预约
  --config / --config-edit / --config-reset  查看、编辑或重置个人配置
  --run-now [目标] [--yes]        立即执行，免确认时必须明确指定目标
  --preflight / --test [目标]     预约预检或测试当前发送条件，均不发送
  --inspect / --schedule-inspect  只读诊断或预约只读诊断
  --check-permissions / --request-permissions  检查或申请辅助功能权限
  --check-background-permissions / --request-background-permissions  检查或申请后台权限
  --self-test / --check-desktop   内置测试或桌面检查
目标可重复使用 --pinned-title 标题，或使用 --current-only --expect-title 标题。
"""


def parse(argv):
    parser = Parser(allow_abbrev=False, add_help=False)
    modes = parser.add_mutually_exclusive_group()
    for name in (
        "help",
        "status",
        "follow",
        "history",
        "cancel",
        "config",
        "config-edit",
        "config-reset",
        "preflight",
        "run-now",
        "inspect",
        "schedule-inspect",
        "test",
        "check-permissions",
        "request-permissions",
        "check-desktop",
        "self-test",
        "check-background-permissions",
        "request-background-permissions",
    ):
        modes.add_argument("--" + name, dest="mode", action="store_const", const=name.replace("-", "_"))
    modes.add_argument("--reschedule", nargs="?", const="")
    modes.add_argument("--worker")
    bg = parser.add_mutually_exclusive_group()
    bg.add_argument("--foreground", dest="background", action="store_false")
    bg.add_argument("--background", action="store_true")
    bg.add_argument("--detach", action="store_true")
    parser.set_defaults(background=None)
    for key in ("timeout", "interval", "idle", "wake-before"):
        parser.add_argument("--" + key, type=int)
    for key in ("yes", "no-notify", "current-only"):
        parser.add_argument("--" + key, action="store_true")
    parser.add_argument("--expect-title")
    parser.add_argument("--pinned-title", action="append", default=[])
    flags = [s.split("=")[0] for s in argv if s.startswith("--") and not s.startswith("--pinned-title")]
    if len(flags) != len(set(flags)) or "--" in argv:
        raise ValueError("参数重复或不合法")
    args = parser.parse_args(argv)
    if args.detach:
        args.background = True
    if args.reschedule is not None:
        args.mode = "reschedule"
    elif args.worker is not None:
        args.mode = "worker"
    elif not args.mode:
        args.mode = "schedule"
    if args.current_only != (args.expect_title is not None) or (args.current_only and args.pinned_title):
        raise ValueError("--current-only 与 --expect-title 必须配对，且不能与 --pinned-title 混用")
    if args.current_only and args.mode not in ("run_now", "test", "inspect"):
        raise ValueError("当前会话限定只能用于立即执行、测试或诊断")
    if args.pinned_title and args.mode not in ("run_now", "test"):
        raise ValueError("置顶标题限定只能用于立即执行或测试")
    for name in args.pinned_title + ([args.expect_title] if args.current_only else []):
        if not name.strip() or name.startswith("--") or not name.isprintable():
            raise ValueError("会话标题为空、含控制字符或以 -- 开头")
    if args.yes and (args.mode != "run_now" or not (args.current_only or args.pinned_title)):
        raise ValueError("--yes 仅允许在 --run-now 明确指定目标后使用")
    if args.mode not in ("schedule", "schedule_inspect") and (
        args.background is not None
        or args.no_notify
        or args.idle is not None
        or args.wake_before is not None
    ):
        raise ValueError("这些参数仅适用于预约")
    if args.mode not in ("schedule", "schedule_inspect", "run_now") and (
        args.timeout is not None or args.interval is not None
    ):
        raise ValueError("执行参数与当前模式冲突")
    return args


def targets(args):
    if args.current_only:
        return ["--current-only", "--expect-title", args.expect_title]
    return [arg for title in dict.fromkeys(args.pinned_title) for arg in ("--pinned-title", title)]


def select(items, answer):
    answer = answer.strip()
    if not answer:
        return list(items)
    if not re.fullmatch(r"-?[1-9]\d*(?:[,，]\s*[1-9]\d*)*", answer):
        raise ValueError("请输入编号，如 1,3 或 -2,4")
    chosen = {int(item) for item in re.split("[,，]", answer.lstrip("-"))}
    if max(chosen) > len(items):
        raise ValueError("编号超出范围")
    result = [item for i, item in enumerate(items, 1) if (i in chosen) != answer.startswith("-")]
    if not result:
        raise ValueError("请至少保留一个目标")
    return result
