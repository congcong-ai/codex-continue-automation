"""同一 macOS 用户的配置、单次预约和执行报告。"""

import copy
import fcntl
import json
import os
import re
import subprocess
import tempfile
import time
from contextlib import contextmanager
from functools import lru_cache
from pathlib import Path

HOME = Path(
    os.environ.get("CODEX_CONTINUE_HOME", Path.home() / "Library/Application Support/CodexContinue")
).resolve()
STATE = HOME / "state"
ACTIVE = STATE / "active.json"
CONFIG = HOME / "config.json"
HISTORY = HOME / "history"
DEFAULTS = {
    "schedule": {
        "validitySeconds": 300,
        "pollIntervalSeconds": 15,
        "idleThresholdSeconds": 60,
        "wakeBeforeSeconds": 60,
    },
    "runtime": {"background": True},
    "notifications": {"enabled": True},
}
LABELS = {
    "validitySeconds": "预约有效期（秒）",
    "pollIntervalSeconds": "轮询间隔（秒）",
    "idleThresholdSeconds": "空闲阈值（秒）",
    "wakeBeforeSeconds": "提前唤醒（秒）",
    "background": "后台运行",
    "enabled": "汇总通知",
}


def save(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(data, stream, ensure_ascii=False, indent=2, allow_nan=False)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def load(path):
    return json.loads(path.read_text(encoding="utf-8"))


def validate(config):
    if not isinstance(config, dict) or config.keys() != DEFAULTS.keys():
        raise ValueError("配置分组无效，请检查 config.json 或使用 --config-reset")
    for group, fields in DEFAULTS.items():
        section = config[group]
        if not isinstance(section, dict) or section.keys() != fields.keys():
            raise ValueError(f"配置分组 {group} 缺少字段或包含未知字段")
        for key, default in fields.items():
            value = section[key]
            if type(value) is not type(default):
                raise ValueError(f"{LABELS[key]} 类型错误")
            if type(value) is int and not (0 if key == "wakeBeforeSeconds" else 1) <= value <= 86400:
                raise ValueError(f"{LABELS[key]} 应为不超过 86400 的正整数，提前唤醒可为 0")
    return config


def configuration(args):
    if args.mode == "config_reset":
        save(CONFIG, DEFAULTS)
    config = validate(load(CONFIG)) if CONFIG.exists() else copy.deepcopy(DEFAULTS)
    if args.mode == "config_edit":
        print("回车保留原值，开关可输入 y 或 n。")
        for fields in config.values():
            for key, old in fields.items():
                value = input(f"{LABELS[key]} [{old}]  ").strip().lower()
                if value:
                    if isinstance(old, bool):
                        if value not in ("y", "n"):
                            raise ValueError("开关请输入 y 或 n")
                        fields[key] = value == "y"
                    else:
                        if not value.isdecimal():
                            raise ValueError("请输入整数秒数")
                        fields[key] = int(value)
        save(CONFIG, validate(config))
    for arg, key in [
        ("timeout", "validitySeconds"),
        ("interval", "pollIntervalSeconds"),
        ("idle", "idleThresholdSeconds"),
        ("wake_before", "wakeBeforeSeconds"),
    ]:
        value = getattr(args, arg)
        if value is not None:
            config["schedule"][key] = value
    if args.background is not None:
        config["runtime"]["background"] = args.background
    if args.no_notify:
        config["notifications"]["enabled"] = False
    return validate(config)


@lru_cache(maxsize=1)
def boot():
    value = subprocess.check_output(
        ["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"], text=True, timeout=5
    ).strip()
    if not value:
        raise ValueError("无法确认本次开机标识")
    return value


@contextmanager
def transaction():
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (STATE / "state.lock").open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        yield


def acquire():
    """工作进程整个生命周期持有独占锁，崩溃退出时由内核释放。"""
    lease = (STATE / "worker.lock").open("a")
    try:
        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BaseException:
        lease.close()
        raise
    return lease


def worker_running():
    try:
        acquire().close()
    except BlockingIOError:
        return True
    return False


def wait_clock(deadline):
    return {"limit": time.monotonic() + (deadline - time.time()), "corrected": 0.0}


def can_resume_wait(job):
    # 启动中的交接及执行阶段各有独立规则。只有尚未到点的等待可以接回。
    return (
        job["phase"] == "等待中"
        and job["mode"] in ("schedule", "inspect")
        and job["config"]["runtime"]["background"]
        and "waitClock" in job
        and 0 <= job.get("waitRestarts", -1) < 3
        and not job.get("started")
        and not job.get("attempts")
        and time.time() < job["epoch"]
        and time.monotonic() < job["waitClock"]["limit"] - (job["deadline"] - job["epoch"])
    )


def agent_loaded(token):
    if not re.fullmatch("[0-9a-f-]{36}", token):
        return False
    try:
        return subprocess.run(
            ["/bin/launchctl", "print", f"gui/{os.getuid()}/local.codex-continue.{token}"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3,
        ).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def active():
    """调用方持有 transaction。保留正在交接和等待 launchd 接管的预约。"""
    if not ACTIVE.exists():
        return None
    job = load(ACTIVE)
    report = HISTORY / (job["id"] + ".json")
    if job["boot"] == boot() and not report.exists():
        if not job["pid"] and 0 <= time.time() - job["created"] < 30:
            return job
        if worker_running() or (can_resume_wait(job) and agent_loaded(job["id"])):
            return job
    # 写完报告、删除活动记录之间若意外退出，不覆盖已完成的报告。
    if not report.exists():
        uncertain = any(r.startswith("结果不确定") for r in job.get("results", {}).values())
        phase = "已失效，禁止补发"
        if uncertain:
            phase = "执行中断，存在未确认提交，请人工核对，勿重发"
        elif job["phase"] == "等待中" and not job.get("started") and not job.get("attempts"):
            phase = "预约等待中断，未开始执行"
        job.update(
            phase=phase,
            code=4 if uncertain else 2,
            ended=time.time(),
        )
        save(report, job)
    ACTIVE.unlink()
    return None


def ensure_free():
    with transaction():
        if active():
            raise ValueError(
                "已有预约或正在执行。请使用 --status 查看，--reschedule 修改或 --cancel 取消。"
            )


@contextmanager
def preparing():
    """防止两个终端分别保留旧预检结果，之后依次提交同一份草稿。"""
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (STATE / "prepare.lock").open("a") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("另一个终端正在预检或选择目标，请先完成或退出该操作") from None
        ensure_free()
        yield handle


def modify(token, epoch=None):
    with transaction():
        job = active()
        if not job or job["id"] != token:
            raise ValueError("原预约已结束或已更换")
        if epoch is None:
            if not job["pid"] or not worker_running():
                job.update(phase="用户取消执行", code=130, ended=time.time())
                save(HISTORY / (token + ".json"), job)
                ACTIVE.unlink()
                return job
            job["phase"] = "取消中"
        else:
            if job["phase"] != "等待中" or job["mode"] == "now" or time.time() >= job["epoch"]:
                raise ValueError("仅可修改尚未到点的预约")
            if epoch <= time.time():
                raise ValueError("新时间必须在未来")
            deadline = epoch + job["config"]["schedule"]["validitySeconds"]
            if epoch != job["epoch"] and "waitClock" in job:
                job["waitClock"] = wait_clock(deadline)
            job.update(
                epoch=epoch,
                deadline=deadline,
                progress="已修改预约时间",
            )
        save(ACTIVE, job)
        return job
