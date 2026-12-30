"""使用北京时间和 24 小时制的一次性前台或后台预约。"""

import datetime as dt
import json
import math
import os
import re
import signal
import subprocess
import sys
import threading
import time
import uuid
from collections import Counter
from contextlib import ExitStack
from pathlib import Path

from automation import cli
from automation import storage as db
from automation.macos import Power, background_permission, bootstrap, notification

BASE = Path(__file__).resolve().parent
BEIJING = dt.timezone(dt.timedelta(hours=8), "北京时间")
# 只在预约尚未到点时吸收小幅校时。有效期内沿用更严格的回拨保护。
PRESTART_CORRECTION_SECONDS = 10.0
CLOCK_TOLERANCE_SECONDS = 1.0


def format_beijing(epoch, *, seconds=False):
    return dt.datetime.fromtimestamp(epoch, BEIJING).strftime(
        "%Y-%m-%d %H:%M:%S" if seconds else "%Y-%m-%d %H:%M"
    )


def parse_time(value, now=None):
    if now is None:
        now = dt.datetime.now(BEIJING)
    elif now.tzinfo is None:
        now = now.replace(tzinfo=BEIJING)
    else:
        now = now.astimezone(BEIJING)
    value = value.strip()
    rollover = False
    if re.fullmatch(r"(?:[01]?\d|2[0-3]):[0-5]\d", value):
        hour, minute = map(int, value.split(":"))
        target = now.replace(hour=hour, minute=minute, second=0, microsecond=0)
        if target <= now:
            target += dt.timedelta(days=1)
            rollover = True
    elif re.fullmatch(r"\d{4}-\d{2}-\d{2} (?:[01]\d|2[0-3]):[0-5]\d", value):
        target = dt.datetime.strptime(value, "%Y-%m-%d %H:%M").replace(tzinfo=BEIJING)
        if target <= now:
            raise ValueError("完整日期时间已经过去，请输入未来时间。")
    else:
        raise ValueError("格式错误，请输入 HH:MM 或 YYYY-MM-DD HH:MM。")
    return target.timestamp(), rollover


def log(event, **fields):
    record = {
        "run": os.environ.get("CODEX_CONTINUE_RUN"),
        "时间": dt.datetime.now(BEIJING).strftime("%Y-%m-%d %H:%M:%S"),
        "事件": event,
        **fields,
    }
    line = json.dumps(record, ensure_ascii=False)
    print(f"\n[{record['时间']}] {event}", flush=True)
    for key, value in fields.items():
        if isinstance(value, (tuple, list)):
            value = "、".join(str(item) for item in value)
        print(f"  {key}：{value}", flush=True)
    directory = BASE / "logs"
    directory.mkdir(exist_ok=True, mode=0o700)
    with (directory / "预约.jsonl").open("a") as handle:
        handle.write(line + "\n")


def native_command(*arguments):
    executable = str(BASE / "bin/codex-continue")
    architecture = os.environ.get("CODEX_CONTINUE_NATIVE_ARCH")
    prefix = ["/usr/bin/arch", f"-{architecture}"] if architecture in ("arm64", "x86_64") else []
    return [*prefix, executable, *arguments]


def recovery_hint(reason):
    if "权限" in reason and ("辅助功能" in reason or "授权" in reason):
        terminal = os.environ.get("TERM_PROGRAM", "实际运行命令的终端")
        return f"在系统设置 → 隐私与安全性 → 辅助功能中开启 {terminal} 或系统列出的 codex-continue，然后回到同一个终端重新运行。"
    if "锁屏" in reason or "控制台" in reason:
        return "解锁这台 Mac，登录本机桌面后再运行；SSH、锁屏或退出登录时无法操作桌面。"
    if "实例" in reason:
        return "等待正在操作界面的实例结束，再重新运行；不要同时启动多个执行任务。"
    if "不可写" in reason:
        return f"检查项目和 logs 目录的所有者及写入权限：{BASE}。"
    if "AXApplication" in reason:
        return "重新登录后，打开 Codex 主窗口并运行 ./codex-continue.sh --preflight 复查。"
    if "前台" in reason or "焦点" in reason:
        return "保持 Codex 在前台；检查及执行期间不要切换应用。程序不会自动抢回焦点。"
    if "进程" in reason:
        return "先打开包含 Codex 模式的桌面应用（某些版本名为 ChatGPT）并登录，保留一个目标应用实例，再重新运行。"
    if "窗口" in reason:
        return "打开 Codex 主窗口，关闭弹出菜单，保持应用在前台，检查期间不要切换窗口。"
    if "草稿" in reason:
        return "在这个会话的输入框只写「继续」，不要发送；聊天历史中的继续或输入框占位文字不算草稿。其它内容请自行保留，不会自动覆盖。"
    if (
        "运行中" in reason
        or "正在执行" in reason
        or "排队" in reason
        or "禁用" in reason
        or "按钮不可用" in reason
    ):
        return "等当前任务结束或解除排队，查看应用的额度与登录提示，确认发送按钮恢复可用后再检查。"
    if "基线" in reason or "历史" in reason:
        return "等待会话历史加载完成后重试；仍失败时提供脱敏检查日志，不要反复执行发送。"
    if "置顶" in reason or "侧边栏" in reason or "会话" in reason or "身份" in reason:
        return "展开侧边栏和置顶分组；将目标保存并置顶，使用唯一标题，在输入框写好「继续」后重新运行。"
    if "发送按钮" in reason or "composer" in reason or "输入框" in reason:
        return "等待界面加载完成，关闭遮挡面板，确认消息输入框和发送按钮可见；检查是否需要登录或处理额度提示。"
    return "按上面的原因处理后重新运行。若仍失败，请附上脱敏日志与 macOS、芯片和应用版本。"


def events(arguments, timeout, sink, *, preflight_log=False):
    """流式读取事件，超时或中断时回收子进程，绝不重启发送程序。"""
    with ExitStack() as stack:
        if preflight_log:
            (BASE / "logs").mkdir(exist_ok=True, mode=0o700)
            output = stack.enter_context((BASE / "logs/preflight.log").open("w", encoding="utf-8"))
        proc = stack.enter_context(
            subprocess.Popen(
                native_command(*arguments),
                stdin=subprocess.PIPE if arguments[0] == "--execute" else subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
            )
        )
        expired = threading.Event()

        def stop():
            expired.set()
            proc.kill()

        timer = threading.Timer(timeout, stop)
        timer.start()
        try:
            for line in proc.stdout:
                if preflight_log:
                    output.write(line)
                try:
                    row = json.loads(line)
                except ValueError:
                    print(line.rstrip(), flush=True)
                    continue
                if isinstance(row, dict) and row.get("version") == 1:
                    receipt = sink(row)
                    if receipt is not None:
                        proc.stdin.write(receipt + "\n")
                        proc.stdin.flush()
            code = proc.wait()
        finally:
            timer.cancel()
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        if expired.is_set():
            raise subprocess.TimeoutExpired(arguments, timeout)
        return code


def preflight(inspect=False, filters=()):
    print("开始检查桌面应用与会话，不发送消息。", flush=True)
    records, candidates, skipped = [], [], []
    availability = {}
    current = "--current-only" in filters
    requested = set(filters[2:] if current else filters[1::2])

    def consume(row):
        records.append(row)
        kind = row["event"]
        if kind == "progress":
            print(
                f"检查进度 {row['序号']}/{row['数量']}",
                end="\r" if sys.stdout.isatty() else "\n", flush=True,
            )
        elif kind == "target_ready":
            target = row["目标"]
            title = target["title"]
            if (
                not isinstance(title, str)
                or (requested and title not in requested)
                or not title.isprintable()
                or not title.strip()
                or not re.fullmatch("[0-9a-f]{64}", target["fingerprint"])
                or target["pinned"] is not (not current)
                or title != row["会话"]
                or any(t["title"] == title for t in candidates)
            ):
                raise ValueError("预检目标凭据不完整或重复")
            if set(target) - {"title", "pinned", "fingerprint", "id"}:
                raise ValueError("拒绝在预约中存储未知字段")
            if "id" in target:
                identifier = target["id"]
                if not isinstance(identifier, str) or str(uuid.UUID(identifier)) != identifier.lower():
                    raise ValueError("预检会话标识无效")
            candidates.append(target)
            availability[title] = row["发送按钮可用"]
        elif kind in ("skipped", "fatal"):
            if kind == "skipped":
                skipped.append(row)
                if row.get("reason") in ("draft", "non_codex"):
                    return
            reason = row["原因"]
            print(f"\n{row.get('会话', '启动检查')}  {reason}\n{recovery_hint(reason)}", flush=True)
        elif row.get("事件") == "返回启动应用" and not row.get("成功"):
            print("请手动切回终端查看检查结果。")
        elif kind == "inspect_ready":
            print("只读诊断检查通过，不要求草稿或发送条件。")

    try:
        code = events(
            ["--preflight-inspect" if inspect else "--preflight", *filters],
            180,
            consume,
            preflight_log=True,
        )
    except subprocess.TimeoutExpired:
        log("预约未建立", 原因="启动检查超时（180 秒）")
        return 2, [], []
    if inspect:
        titles = [r.get("标题") for r in records if r.get("事件") == "当前活动会话"]
        valid = (
            len(titles) == 1
            and isinstance(titles[0], str)
            and titles[0].isprintable()
            and bool(titles[0].strip())
            and not titles[0].startswith("--")
            and any(r["event"] == "inspect_ready" for r in records)
        )
    else:
        summaries = [r for r in records if r["event"] == "summary"]
        valid = (
            bool(candidates)
            and len(summaries) == 1
            and summaries[0]["预检通过数"] == len(candidates)
            and summaries[0]["总数"] == len(candidates) + len(skipped)
            and summaries[0]["已尝试数"] == 0
        )
    if code or not valid or any(r["event"] == "fatal" for r in records):
        if code == 3 and skipped and all(r.get("reason") == "draft" for r in skipped):
            print(
                f"已检查 {len(skipped)} 个会话，均未检测到恰好为「继续」的未发送草稿。聊天历史中的「继续」不算草稿。"
            )
        elif code == 3 and skipped and all(r.get("reason") in ("draft", "non_codex") for r in skipped):
            print("没有合格的 Codex 草稿。普通 ChatGPT 对话不会参与预约。")
        elif code == 3:
            print("请先处理上方异常，或检查置顶列表是否为空。")
        log("预约未建立", 原因="没有可预约目标" if code == 3 else "启动检查未通过", 返回码=code or 2)
        return code or 2, [], skipped
    if inspect:
        print(f"只读预约会话  {titles[0]}  [不会发送消息]", flush=True)
        return 0, [{"title": titles[0]}], []
    ids = Counter(t["id"].lower() for t in candidates if "id" in t)
    for item in candidates.copy():
        if "id" in item and ids[item["id"].lower()] > 1:
            candidates.remove(item)
            skipped.append({"会话": item["title"], "原因": "同一会话 ID 对应多个标题"})
            print(f"跳过 {item['title']}，同一会话 ID 对应多个标题。")
    if not candidates:
        return 3, [], skipped
    print(f"\n检查完成，可预约目标 {len(candidates)} 个，跳过 {len(skipped)} 个。")
    ordinary = sum(r.get("reason") == "non_codex" for r in skipped)
    if ordinary:
        print(f"跳过的目标中有 {ordinary} 个普通 ChatGPT 对话，仅处理 Codex 会话。")
    for index, target in enumerate(candidates, 1):
        title = target["title"]
        state = (
            "可以发送" if availability[title] else "发送按钮暂不可用，仍允许预约，恢复可用后才发送"
        )
        print(f"  {index}. {title}  [{state}]", flush=True)
    return 0, candidates, skipped


def choose(args):
    while True:
        code, items, skipped = preflight(args.mode == "schedule_inspect", cli.targets(args))
        if code or args.mode in ("preflight", "schedule_inspect") or args.yes:
            return code, items
        while True:
            value = input(
                "回车全选，1,3 选中，-2,4 排除，a 查看跳过原因，r 重扫，q 退出\n请选择  "
            ).strip()
            if value == "q":
                return 130, []
            if value == "r":
                break
            if value == "a":
                for row in skipped:
                    print(row["会话"], row["原因"])
                continue
            try:
                return 0, cli.select(items, value)
            except ValueError as error:
                print(error)


def read_time(value=""):
    print(f"当前北京时间 {dt.datetime.now(BEIJING):%Y-%m-%d %H:%M}")
    value = value or input("请输入执行时间（北京时间，HH:MM 或 YYYY-MM-DD HH:MM）  ")
    epoch, rollover = parse_time(value)
    if rollover:
        print(f"今天的时刻已过，预约明天 {format_beijing(epoch)}。")
    return epoch


def countdown(job):
    now = time.time()
    if now < job["epoch"]:
        return f"距开始 {math.ceil(job['epoch'] - now)} 秒"
    return f"距截止 {max(0, math.ceil(job['deadline'] - now))} 秒"


def status(job, *, show_progress=True):
    if not job:
        print("当前没有有效预约。")
        return
    print(
        f"{job['phase']}  {job['id']}\n北京时间 {format_beijing(job['epoch'], seconds=True)}"
        f"  截止 {format_beijing(job['deadline'], seconds=True)}"
        f"  {countdown(job)}"
    )
    if job["mode"] in ("schedule", "inspect"):
        print(f"到点后需连续空闲 {job['idle']} 秒。键鼠操作会重置空闲计时，截止后不补发。")
    for target in job["targets"]:
        print("  ·", target["title"])
    if job["mode"] == "inspect":
        print("  只读诊断")
    if show_progress and job.get("progress"):
        print(job["progress"], flush=True)


def show_report(report):
    if report.get("started"):
        print("实际开始时间", format_beijing(report["started"], seconds=True))
    print("执行结果", report["phase"], flush=True)
    for title, outcome in report.get("results", {}).items():
        print(f"  · {title}  {outcome}", flush=True)
    return report.get("code", 2)


def follow(job):
    """只读跟踪本次预约，绝不领取任务或跟随下一份预约。"""
    token = job["id"]
    path = db.HISTORY / (token + ".json")
    tty = sys.stdout.isatty()
    last = None
    try:
        print(
            "正在跟踪预约。Ctrl+C 只退出查看。取消预约请另开终端运行 ./codex-continue.sh --cancel。",
            flush=True,
        )
        while True:
            with db.transaction():
                live = db.active()
            if not live or live["id"] != token:
                if tty:
                    print("\r\033[K", end="")
                if not path.exists():
                    print("预约已结束，未找到结果报告，请人工核对，勿重发。")
                    return 2
                return show_report(db.load(path))
            if live["epoch"] != job["epoch"]:
                print(
                    "\n预约已改期", format_beijing(live["epoch"], seconds=True),
                    "截止", format_beijing(live["deadline"], seconds=True),
                )
                job = live
            progress = live.get("progress") or live["phase"]
            if live["phase"] == "取消中":
                progress = "取消中"
            if progress != last:
                if tty:
                    print("\r\033[K", end="")
                if not tty or not progress.startswith("等待用户空闲"):
                    print(f"[{dt.datetime.now(BEIJING):%H:%M:%S}] {progress}", flush=True)
                last = progress
            if tty:
                idle = progress + "  " if progress.startswith("等待用户空闲") else ""
                print(f"\r\033[K{idle}{countdown(live)}", end="", flush=True)
            time.sleep(0.5)
    except KeyboardInterrupt:
        print("\n已退出查看，未取消预约。可用 ./codex-continue.sh --follow 重新查看。")
        return 130


def management(args):
    if args.mode == "history":
        for path in sorted(db.HISTORY.glob("*.json"), key=lambda f: f.stat().st_mtime, reverse=True)[
            :10
        ]:
            report = db.load(path)
            print(format_beijing(report["epoch"]), report["phase"], path)
            for title, outcome in report.get("results", {}).items():
                print("  ", title, outcome)
        return 0
    with db.transaction():
        job = db.active()
    if args.mode in ("status", "follow"):
        status(job, show_progress=args.mode == "status")
        if job and args.mode == "follow":
            return follow(job)
        return 0
    if not job:
        raise ValueError("没有有效预约")
    if args.mode == "cancel":
        db.modify(job["id"])
        print("已请求取消，未执行的发送将停止。")
    else:
        status(db.modify(job["id"], read_time(args.reschedule)))
    return 0


def probe(option):
    try:
        return subprocess.run(
            native_command(option), check=False, text=True, capture_output=True, timeout=10
        )
    except subprocess.TimeoutExpired:
        raise ValueError(f"桌面探测超时，已停止执行（{option}）") from None


def update(token, *, expected=None, attempt=None, **changes):
    with db.transaction():
        job = db.load(db.ACTIVE)
        if job["id"] != token or job["phase"] == "取消中" or job["boot"] != db.boot():
            raise ValueError("预约已取消")
        if expected is not None:
            verify_plan(expected, job, executing=attempt is not None)
        if attempt is not None:
            attempts = job.setdefault("attempts", [])
            if attempt in attempts or attempt not in [t["title"] for t in job["targets"]]:
                raise ValueError("已记录本次尝试或目标未授权，禁止提交")
            attempts.append(attempt)
        job.update(changes)
        db.save(db.ACTIVE, job)
        return job


def verify_plan(original, current, *, executing=False):
    # 等待时只允许按原有效期改期。执行后连起止时间也必须保持不变。
    keys = ("id", "mode", "pid", "boot", "targets", "idle", "interval", "config", "submissionProtocol")
    if any(original.get(k) != current.get(k) for k in keys):
        raise ValueError("预约目标或冻结配置发生变化，停止执行")
    if current["deadline"] != current["epoch"] + original["config"]["schedule"]["validitySeconds"]:
        raise ValueError("预约有效期不匹配")
    if executing and (
        current["phase"] != "执行中" or current["epoch"] != original["epoch"]
        or current["pid"] != os.getpid() or not current["epoch"] <= time.time() < current["deadline"]
    ):
        raise ValueError("执行凭据或时间窗口已失效")


def wait_for_start(job, power):
    power.set("-i", True)
    last = None
    tracked_epoch = limit = None
    corrected = 0.0
    while True:
        live = db.load(db.ACTIVE)
        if live["id"] != job["id"] or live["phase"] != "等待中":
            raise ValueError("预约已取消")
        verify_plan(job, live)
        epoch = live["epoch"]
        now = time.time()
        tick = time.monotonic()
        projected = tick + (live["deadline"] - now)
        checkpoint = live.get("waitClock")
        if tracked_epoch != epoch:
            tracked_epoch = epoch
            limit = checkpoint["limit"] if checkpoint else projected
            corrected = checkpoint["corrected"] if checkpoint else 0.0
        limit = min(limit, projected)
        if now >= live["deadline"] or tick >= limit:
            reason = f"（{last}）" if last else ""
            raise ValueError(f"预约有效期已过{reason}，取消剩余任务，不补发")
        drift = projected - limit
        if drift > CLOCK_TOLERANCE_SECONDS:
            # 北京时间和原单调时钟均尚未到点才可重新对齐。不能把已经开启的
            # 发送窗口移回等待阶段，也不修改预约时间、截止时间或执行次数。
            original_start = limit - (live["deadline"] - epoch)
            if now >= epoch or tick >= original_start or corrected + drift > PRESTART_CORRECTION_SECONDS:
                raise ValueError(f"检测到系统时钟回拨 {drift:.3f} 秒，停止预约，不补发")
            corrected += drift
            limit = projected
        if checkpoint and (
            corrected != checkpoint["corrected"]
            or checkpoint["limit"] - limit > CLOCK_TOLERANCE_SECONDS
        ):
            with db.transaction():
                latest = db.load(db.ACTIVE)
                if latest["id"] != job["id"] or latest["phase"] != "等待中":
                    raise ValueError("预约已取消")
                verify_plan(job, latest)
                if latest["epoch"] != epoch:
                    continue
                latest["waitClock"] = {"limit": limit, "corrected": corrected}
                db.save(db.ACTIVE, latest)
        if drift > CLOCK_TOLERANCE_SECONDS:
            log("到点前小幅校时，仍按原北京时间等待", 本次回拨秒数=round(drift, 3),
                累计回拨秒数=round(corrected, 3), 预约时间=format_beijing(epoch))
        power.set("-d", now >= epoch - live["config"]["schedule"]["wakeBeforeSeconds"])
        if now < epoch:
            message = "等待预约时间 " + format_beijing(epoch)
        else:
            desktop = probe("--check-desktop")
            if desktop.returncode == 5 and live["mode"] != "now":
                message = "等待桌面解锁"
            elif desktop.returncode:
                raise ValueError("桌面不可用或探测异常")
            else:
                available = True
                if live["mode"] in ("schedule", "inspect"):
                    idle = probe("--idle")
                    if idle.returncode:
                        raise ValueError("无法确定用户空闲时间")
                    seconds = float(idle.stdout)
                    if not math.isfinite(seconds) or seconds < 0:
                        raise ValueError("无法确定用户空闲时间")
                    available = seconds >= live["idle"]
                    remaining = max(0, live["idle"] - int(seconds))
                    message = f"等待用户空闲，已空闲 {int(seconds)}/{live['idle']} 秒，还需 {remaining} 秒"
                if available:
                    with db.transaction():
                        latest = db.load(db.ACTIVE)
                        if latest["id"] != job["id"] or latest["phase"] != "等待中":
                            raise ValueError("预约已取消")
                        verify_plan(job, latest)
                        if latest["epoch"] != epoch:
                            continue
                        started, start_tick = time.time(), time.monotonic()
                        if (
                            not epoch <= started < latest["deadline"] or start_tick >= limit
                            or latest["deadline"] - started > limit - start_tick + CLOCK_TOLERANCE_SECONDS
                        ):
                            raise ValueError("预约时间窗口已失效")
                        latest.update(phase="执行中", progress="已开始执行", started=started)
                        db.save(db.ACTIVE, latest)
                        return latest
        if last != message:
            print(message, flush=True)
            update(job["id"], progress=message)
            last = message
        if not live["config"]["runtime"]["background"] and sys.stdout.isatty():
            print(f"{countdown(live)}  ", end="\r", flush=True)
        time.sleep(min(1, max(0, live["deadline"] - time.time())))


def execute(job, results):
    if job["mode"] == "inspect":
        if len(job["targets"]) != 1:
            raise ValueError("只读预约缺少唯一会话，不执行诊断")
        title = job["targets"][0]["title"]
        result = subprocess.run(
            native_command("--inspect", "--current-only", "--expect-title", title),
            timeout=60, check=False,
        )
        message = "只读诊断完成" if result.returncode == 0 else "只读诊断失败，请核对当前会话和权限"
        results[title] = message + "，未发送消息"
        return result.returncode, message
    if job["mode"] not in ("now", "schedule"):
        raise ValueError("未知任务类型，拒绝执行")
    counts = {}
    errors = []
    attempted, finished = set(), set()

    def consume(row):
        event = row["event"]
        title = row.get("会话")
        if event == "summary":
            if counts:
                raise ValueError("重复的执行汇总，停止执行")
            counts.update(row)
        elif event == "fatal":
            errors.append(row["原因"])
        elif event in ("attempt", "uncertain", "confirmed", "skipped", "waiting"):
            if title not in results or title in finished or counts or errors:
                raise ValueError("执行事件与预约目标或当前状态不匹配")
            if event == "attempt":
                nonce = row.get("nonce")
                if (
                    title in attempted or row.get("run") != job["id"]
                    or not isinstance(nonce, str) or str(uuid.UUID(nonce)) != nonce.lower()
                ):
                    raise ValueError("重复提交或缺少有效的单次提交凭据")
                attempted.add(title)
            elif (event in ("confirmed", "uncertain")) != (title in attempted):
                raise ValueError("提交事件顺序异常，停止执行")
            if event not in ("attempt", "waiting"):
                finished.add(title)
            if event in ("attempt", "uncertain"):
                results[title] = "结果不确定，请人工核对，勿重发"
            elif event == "confirmed":
                results[title] = "已确认新增界面历史"
            elif event == "skipped":
                results[title] = "跳过，" + row["原因"]
            elif event == "waiting":
                results[title] = "发送按钮禁用，未发送"
            message = f"{title}  正在提交" if event == "attempt" else f"{title}  {results[title]}"
            # 先原子保存，再通过本次子进程的管道放行一次。中断后保留不确定标记。
            update(
                job["id"], expected=job, attempt=title if event == "attempt" else None,
                progress=message, results=results,
            )
            print(message, flush=True)
            if event == "attempt":
                return f"{job['id']} {nonce}"

    duration = job["deadline"] - time.time()
    if duration <= 0:
        raise ValueError("已到截止时间")
    code = events(["--execute", job["id"]], duration + 10, consume)
    if not counts:
        if not errors:
            for title, result in results.items():
                if result == "未发送":
                    results[title] = "结果不确定，执行进程异常退出，请勿重发"
        return 2, (errors or ["执行进程异常退出，请核对界面历史"])[-1]
    confirmed, uncertain, skipped = (counts[k] for k in ("已确认提交数", "不确定数", "跳过数"))
    if (
        confirmed != sum(s.startswith("已确认") for s in results.values())
        or uncertain != sum(s.startswith("结果不确定") for s in results.values())
        or confirmed + uncertain + skipped != len(results)
        or counts.get("已尝试数", len(attempted)) != len(attempted)
        or (code == 0 and (not confirmed or skipped or uncertain or errors))
    ):
        raise ValueError("执行汇总与逐会话记录不符，请人工核对，勿重发")
    label = {0: "全部成功", 2: "整轮停止", 3: "全部跳过", 4: "需要人工核对，勿重发", 6: "部分成功"}.get(
        code, "执行异常"
    )
    message = f"{label}，确认 {confirmed} 个，跳过 {skipped} 个，不确定 {uncertain} 个"
    if errors:
        message += "。" + errors[-1]
    return code, message


def worker(token):
    with db.transaction():
        job = db.active()
        if not job or job["id"] != token:
            raise ValueError("预约无效、已取消或已被领取")
        resumed = db.can_resume_wait(job)
        if not resumed and (job["pid"] or job["phase"] != "启动中"):
            raise ValueError("预约无效、已取消或已被领取")
        lease = db.acquire()
        job["pid"] = os.getpid()
        if resumed:
            job["waitRestarts"] += 1
        db.save(db.ACTIVE, job)
    os.environ["CODEX_CONTINUE_RUN"] = token
    results = {item["title"]: "未发送" for item in job["targets"]}
    code, message = 2, "执行异常"
    power = Power()
    try:
        if probe("--check-permissions").returncode:
            raise ValueError("执行进程缺少辅助功能权限，请检查系统设置中的辅助功能授权")
        if resumed:
            log("已接回后台预约", 预约时间=format_beijing(job["epoch"]), 接管次数=job["waitRestarts"])
        else:
            if job["mode"] != "now":
                log("已预约一次执行", 预约时间=format_beijing(job["epoch"]), 目标数量=len(job["targets"]))
            changes = {"phase": "等待中"}
            if "waitRestarts" in job:
                changes["waitClock"] = db.wait_clock(job["deadline"])
            job = update(token, expected=job, **changes)
        job = wait_for_start(job, power)
        log("实际开始执行", 预约时间=format_beijing(job["epoch"]))
        code, message = execute(job, results)
    except KeyboardInterrupt:
        code, message = 130, "用户取消执行"
    except (ValueError, OSError, TypeError, KeyError, subprocess.SubprocessError) as error:
        code, message = 2, str(error)
    finally:
        power.close()
        with db.transaction():
            live = db.load(db.ACTIVE)
            if live["id"] == token:
                if live["phase"] == "取消中":
                    code, message = 130, "用户取消执行"
                if any(value.startswith("结果不确定") for value in results.values()) and code != 4:
                    code, message = 4, message + "。存在不确定的尝试，请人工核对，勿重发"
                live.update(phase=message, code=code, results=results, ended=time.time())
                db.save(db.HISTORY / (token + ".json"), live)
                db.ACTIVE.unlink()
            lease.close()
        notification(job, code, results)
        log("一次预约结束" if job["mode"] != "now" else "立即执行结束", 返回码=code, 结果=message)
    return code


def launch(job):
    token = job["id"]
    try:
        output = bootstrap(token, ["--worker", token], restart_on_failure=True)
        start = time.monotonic()
        while time.monotonic() - start < 15:
            with db.transaction():
                current = db.active()
                if not current or current["id"] != token:
                    report = db.HISTORY / (token + ".json")
                    if report.exists():
                        return db.load(report)
                    raise ValueError("后台进程异常退出")
                if current["phase"] in ("等待中", "执行中"):
                    return current
            time.sleep(0.2)
        raise ValueError(f"后台启动超时，请检查辅助功能权限和 {output}")
    except BaseException:
        with db.transaction():
            if db.ACTIVE.exists():
                current = db.load(db.ACTIVE)
                if current["id"] == token:
                    if current["pid"]:
                        current["phase"] = "取消中"
                        db.save(db.ACTIVE, current)
                    else:
                        db.ACTIVE.unlink()
        raise


def create(args, config, items, *, preparation=None):
    mode = {"run_now": "now", "schedule_inspect": "inspect"}.get(args.mode, "schedule")
    if not items:
        raise ValueError("未选中目标")
    if mode == "now":
        if not args.yes:
            print("即将发送的目标  " + "、".join(item["title"] for item in items))
            if input("确认立即执行？[y/N]  ").strip().lower() not in ("y", "yes"):
                return 130
        epoch = time.time()
    else:
        epoch = read_time()
    settings = config["schedule"]
    token = os.environ.get("CODEX_CONTINUE_RUN") or str(uuid.uuid4())
    job = {
        "id": token,
        "boot": db.boot(),
        "mode": mode,
        "submissionProtocol": 1,
        "pid": 0,
        "phase": "启动中",
        "targets": items,
        "config": config,
        "epoch": epoch,
        "created": time.time(),
        "deadline": epoch + settings["validitySeconds"],
        "idle": settings["idleThresholdSeconds"],
        "interval": settings["pollIntervalSeconds"],
    }
    background = mode != "now" and config["runtime"]["background"]
    if background:
        job["waitRestarts"] = 0
    with db.transaction():
        if db.active():
            raise ValueError("已有预约或正在执行，禁止重复创建")
        db.save(db.ACTIVE, job)
    if preparation is not None:
        preparation.close()
    if background:
        # 交接完成后，终端中断或输出失败都不能触发启动失败清理。
        current = launch(job)
        if current["phase"] not in ("等待中", "执行中"):
            return show_report(current)
        status(current, show_progress=args.detach)
        if args.detach:
            print("后台预约已建立。可用 ./codex-continue.sh --follow 查看结果。")
            return 0
        return follow(current)
    if mode != "now":
        print("前台预约已建立，关闭终端或 Ctrl+C 将取消。")
        status(job)
    return worker(token)


def main():
    args = cli.parse(sys.argv[1:])
    if args.mode == "help":
        print(cli.HELP)
        return 0
    if args.mode in ("check_background_permissions", "request_background_permissions"):
        return background_permission(args.mode == "request_background_permissions")
    if args.mode == "worker":
        if os.getppid() != 1:
            raise ValueError("工作进程只允许由 launchd 启动")
        try:
            return worker(args.worker)
        finally:
            if re.fullmatch("[0-9a-f-]{36}", args.worker):
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                subprocess.run(
                    [
                        "/bin/launchctl",
                        "bootout",
                        f"gui/{os.getuid()}/local.codex-continue.{args.worker}",
                    ],
                    check=False,
                    timeout=5,
                )
    if args.mode in ("status", "cancel", "follow", "reschedule", "history"):
        return management(args)
    if args.mode == "test":
        with db.preparing():
            return subprocess.run(native_command("--test", *cli.targets(args)), check=False).returncode
    if args.mode in (
        "check_permissions",
        "request_permissions",
        "check_desktop",
        "self_test",
        "inspect",
    ):
        return subprocess.run(
            native_command("--" + args.mode.replace("_", "-"), *cli.targets(args)), check=False
        ).returncode
    config = db.configuration(args)
    if args.mode.startswith("config"):
        print("用户配置文件", db.CONFIG)
        for fields in config.values():
            for key, value in fields.items():
                if isinstance(value, bool):
                    value = "开启" if value else "关闭"
                print(f"  {db.LABELS[key]}  {value}")
        return 0
    with db.preparing() as preparation:
        return prepare(args, config, preparation)


def prepare(args, config, preparation):
    os.environ["CODEX_CONTINUE_RUN"] = str(uuid.uuid4())
    print("Codex 自动继续  " + os.environ.get("CODEX_CONTINUE_MACHINE", ""))
    if (
        args.mode in ("schedule", "schedule_inspect")
        and config["runtime"]["background"]
        and background_permission()
    ):
        return 2
    code, items = choose(args)
    if code or args.mode == "preflight":
        if args.mode == "preflight":
            print("检查结束，未建立预约、未发送消息。")
        return code
    return create(args, config, items, preparation=preparation)


def interrupt(*_):
    raise KeyboardInterrupt()


if __name__ == "__main__":
    os.umask(0o077)
    signal.signal(signal.SIGHUP, interrupt)
    signal.signal(signal.SIGTERM, interrupt)
    try:
        sys.exit(main())
    except (EOFError, KeyboardInterrupt):
        print("已取消。")
        sys.exit(130)
    except (ValueError, OSError, TypeError, KeyError, subprocess.SubprocessError) as error:
        print(f"未能完成操作。{error}", file=sys.stderr)
        sys.exit(2)
