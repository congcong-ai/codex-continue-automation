import datetime as dt
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
spec = importlib.util.spec_from_file_location(
    "schedule", Path(__file__).resolve().parents[1] / "schedule.py"
)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class ScheduleTests(unittest.TestCase):
    now = dt.datetime(2026, 10, 21, 12, 0)

    def test_future(self):
        epoch, rollover = m.parse_time("13:40", self.now)
        self.assertEqual(
            dt.datetime.fromtimestamp(epoch, m.BEIJING).replace(tzinfo=None),
            dt.datetime(2026, 10, 21, 13, 40),
        )
        self.assertFalse(rollover)

    def test_rollover(self):
        epoch, rollover = m.parse_time("01:40", self.now)
        self.assertEqual(
            dt.datetime.fromtimestamp(epoch, m.BEIJING).replace(tzinfo=None),
            dt.datetime(2026, 10, 22, 1, 40),
        )
        self.assertTrue(rollover)

    def test_full(self):
        epoch, rollover = m.parse_time("2026-10-22 01:40", self.now)
        self.assertEqual(
            dt.datetime.fromtimestamp(epoch, m.BEIJING).replace(tzinfo=None),
            dt.datetime(2026, 10, 22, 1, 40),
        )
        self.assertFalse(rollover)

    def test_invalid(self):
        for value in [
            "2026-10-20 01:40",
            "2026-02-30 01:40",
            "25:00",
            "12:60",
            "继续",
            "2026-10-21 12:00",
        ]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                m.parse_time(value, self.now)

    def test_new_year(self):
        epoch, _ = m.parse_time("01:00", dt.datetime(2026, 12, 31, 23, 59))
        self.assertEqual(
            dt.datetime.fromtimestamp(epoch, m.BEIJING).replace(tzinfo=None), dt.datetime(2027, 1, 1, 1)
        )

    def test_morning_input_noon_stays_today(self):
        epoch, rollover = m.parse_time("12:40", dt.datetime(2026, 10, 25, 8, 57))
        self.assertEqual(m.format_beijing(epoch), "2026-10-25 12:40")
        self.assertFalse(rollover)
        self.assertEqual(epoch, dt.datetime(2026, 10, 25, 4, 40, tzinfo=dt.timezone.utc).timestamp())

    def test_midnight_and_noon_are_twelve_hours_apart(self):
        now = dt.datetime(2026, 10, 25, 0, 10)
        midnight, rollover = m.parse_time("0:40", now)
        noon, _ = m.parse_time("12:40", now)
        self.assertFalse(rollover)
        self.assertEqual(m.format_beijing(midnight), "2026-10-25 00:40")
        self.assertEqual(noon - midnight, 12 * 60 * 60)

    def test_timezone_aware_now_is_converted_to_beijing(self):
        epoch, rollover = m.parse_time("12:40", dt.datetime(2026, 10, 25, 0, 57, tzinfo=dt.timezone.utc))
        self.assertFalse(rollover)
        self.assertEqual(m.format_beijing(epoch), "2026-10-25 12:40")

    def test_system_timezone_cannot_change_beijing_schedule(self):
        # 每个时区单独启动解释器，兼容未提供 time.tzset 的 Python 发行版。
        script = (
            "import datetime as dt, schedule as m\n"
            "epoch, rollover = m.parse_time('12:40', dt.datetime(2026, 10, 25, 8, 57))\n"
            "print(m.format_beijing(epoch), rollover, int(epoch))"
        )
        expected = int(dt.datetime(2026, 10, 25, 4, 40, tzinfo=dt.timezone.utc).timestamp())
        for timezone in ["UTC", "America/Los_Angeles", "Asia/Shanghai"]:
            with self.subTest(timezone=timezone):
                output = subprocess.check_output(
                    [sys.executable, "-B", "-c", script], cwd=m.BASE,
                    env=dict(os.environ, TZ=timezone), text=True, timeout=15,
                )
                self.assertEqual(output.strip(), f"2026-10-25 12:40 False {expected}")

    def test_log_uses_simple_beijing_time(self):
        import contextlib
        import io
        import tempfile
        from unittest.mock import patch

        with tempfile.TemporaryDirectory(prefix="codex-beijing-log-") as folder:
            output = io.StringIO()
            with patch.object(m, "BASE", Path(folder)), contextlib.redirect_stdout(output):
                m.log("已预约一次执行", 输入时间="12:40", 预约时间="2026-10-25 12:40（北京时间）")
            row = json.loads((Path(folder) / "logs/预约.jsonl").read_text())
            self.assertRegex(row["时间"], r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$")
            self.assertIn("2026-10-25 12:40（北京时间）", output.getvalue())
            self.assertNotIn("+08:00", output.getvalue())
            self.assertNotIn("CST", output.getvalue())


def target(name="目标甲"):
    return {"title": name, "pinned": True, "fingerprint": "a" * 64}


def evidence(name="目标甲"):
    return {
        "event": "target_ready",
        "version": 1,
        "会话": name,
        "目标": target(name),
        "发送按钮可用": True,
    }


def summary(n=1, skipped=0):
    return {"event": "summary", "version": 1, "总数": n + skipped, "预检通过数": n, "已尝试数": 0}


class Isolated(unittest.TestCase):
    def setUp(self):
        import contextlib
        import io

        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.addCleanup(self.temp.cleanup)
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.output = io.StringIO()
        stack.enter_context(contextlib.redirect_stdout(self.output))
        stack.enter_context(patch.object(m, "BASE", self.root))
        stack.enter_context(
            patch.multiple(
                m.db,
                HOME=self.root,
                STATE=self.root / "state",
                ACTIVE=self.root / "state/active.json",
                CONFIG=self.root / "config.json",
                HISTORY=self.root / "history",
                boot=Mock(return_value="本次开机"),
            )
        )
        stack.enter_context(patch.dict(os.environ, {}, clear=True))

    def job(self, **kwargs):
        record = {
            "id": "测试预约",
            "phase": "等待中",
            "mode": "schedule",
            "epoch": 1000,
            "deadline": 1300,
            "idle": 60,
            "interval": 15,
            "targets": [target()],
            "config": m.db.DEFAULTS,
            "boot": "本次开机",
            "pid": 123,
            "created": 999,
        }
        record.update(kwargs)
        m.db.save(m.db.ACTIVE, record)
        return record


class ExecutionTests(Isolated):
    def test_targets_are_frozen_and_submitted_once(self):
        args = m.cli.parse(["--interval", "10"])
        config = m.db.configuration(args)
        with (
            patch.object(m, "read_time", return_value=1001),
            patch.object(m, "launch", side_effect=lambda job: dict(job, phase="等待中")) as launch,
            patch.object(m, "follow", return_value=0) as follow,
        ):
            self.assertEqual(m.create(args, config, [target()]), 0)
            launch.assert_called_once()
            follow.assert_called_once()
        m.db.save(m.db.CONFIG, m.db.DEFAULTS)
        saved = m.db.load(m.db.ACTIVE)
        self.assertEqual(saved["interval"], 10)
        self.assertEqual(saved["targets"], [target()])
        self.assertEqual(saved["deadline"], 1301)

    def test_follow_keeps_original_target_and_reports_real_exit_code(self):
        job = self.job()
        live = dict(job, epoch=1020, deadline=1320, progress="等待用户空闲，已空闲 12/60 秒")
        report = dict(live, started=1100, phase="部分成功", code=6,
                      results={"目标甲": "已确认新增界面历史", "目标乙": "跳过，身份改变"})
        m.db.save(m.db.HISTORY / "测试预约.json", report)
        with (
            patch.object(m.db, "active", side_effect=[live, self.job(id="下一份预约")]),
            patch.object(m.time, "sleep"),
        ):
            self.assertEqual(m.follow(job), 6)
        output = self.output.getvalue()
        for text in ["预约已改期", "12/60 秒", "实际开始时间", "部分成功", "目标甲", "目标乙", "身份改变"]:
            self.assertIn(text, output)
        self.assertNotIn("下一份预约", output)
        self.assertNotIn("\033", output)

    def test_interrupt_viewer_preserves_worker(self):
        job = self.job()
        with m.db.acquire(), patch.object(m.time, "sleep", side_effect=KeyboardInterrupt):
            self.assertEqual(m.follow(job), 130)
        self.assertEqual(m.db.load(m.db.ACTIVE), job)
        self.assertIn("未取消预约", self.output.getvalue())

    def test_countdown_shows_deadline_after_start(self):
        job = self.job()
        with patch.object(m.time, "time", side_effect=[990, 1010, 1301]):
            self.assertEqual(m.countdown(job), "距开始 10 秒")
            self.assertEqual(m.countdown(job), "距截止 290 秒")
            self.assertEqual(m.countdown(job), "距截止 0 秒")

    def test_detach_only_for_background_schedules(self):
        self.assertTrue(m.cli.parse(["--detach"]).background)
        for option in ("--run-now", "--status", "--foreground"):
            with self.assertRaises(ValueError):
                m.cli.parse([option, "--detach"])

    def test_readonly_schedule_does_not_submit(self):
        results = {}
        with patch.object(m.subprocess, "run", return_value=Mock(returncode=0)) as run:
            code, _ = m.execute(self.job(mode="inspect", targets=[{"title": "目标甲"}]), results)
        self.assertEqual(code, 0)
        self.assertEqual(run.call_args.args[0][-4:], ["--inspect", "--current-only", "--expect-title", "目标甲"])
        self.assertEqual(results, {"目标甲": "只读诊断完成，未发送消息"})
        run.assert_called_once()

    def test_readonly_rejects_missing_or_multiple_targets(self):
        with patch.object(m.subprocess, "run") as run:
            for items in ([], [target(), target("目标乙")]):
                with self.assertRaisesRegex(ValueError, "唯一会话"):
                    m.execute(self.job(mode="inspect", targets=items), {})
            run.assert_not_called()

    def test_late_schedule_never_executes(self):
        with patch.object(m.time, "time", return_value=1301), patch.object(m, "events") as run:
            with self.assertRaises(ValueError):
                m.execute(self.job(), {})
            run.assert_not_called()

    def test_desktop_timeout_never_calls_send(self):
        with (
            patch.object(m, "wait_for_start", side_effect=ValueError("已超时")),
            patch.object(m, "probe", return_value=Mock(returncode=0)),
            patch.object(m, "execute") as run,
            patch.object(m, "notification"),
        ):
            self.job(phase="启动中", created=m.time.time(), pid=0)
            self.assertEqual(m.worker("测试预约"), 2)
            run.assert_not_called()
            self.assertFalse(m.db.ACTIVE.exists())

    def test_failed_check_never_prompts_or_waits(self):
        for code in (2, 3):
            with (
                patch.object(m.sys, "argv", ["schedule.py", "--foreground"]),
                patch.object(m, "preflight", return_value=(code, [], [])),
                patch("builtins.input") as prompt,
                patch.object(m, "worker") as run,
            ):
                self.assertEqual(m.main(), code)
                prompt.assert_not_called()
                run.assert_not_called()

    def test_preflight_only_never_prompts_or_schedules(self):
        with (
            patch.object(m.sys, "argv", ["schedule.py", "--preflight"]),
            patch.object(m, "preflight", return_value=(0, [target()], [])),
            patch("builtins.input") as prompt,
            patch.object(m, "create") as run,
        ):
            self.assertEqual(m.main(), 0)
            prompt.assert_not_called()
            run.assert_not_called()

    def test_failure_and_uncertainty_are_propagated_without_retry(self):
        for code in (2, 3, 4, 6):
            targets = [target(), target("目标乙")]
            job = self.job(phase="执行中", pid=os.getpid(), targets=targets)
            results = {item["title"]: "未发送" for item in targets}

            def simulate(args, timeout, consume, code=code):
                self.assertEqual(args, ["--execute", "测试预约"])
                if code in (4, 6):
                    nonce = str(m.uuid.uuid4())
                    receipt = consume(dict(event="attempt", 会话="目标甲", run=job["id"], nonce=nonce))
                    self.assertEqual(receipt, f"测试预约 {nonce}")
                    self.assertEqual(m.db.load(m.db.ACTIVE)["attempts"], ["目标甲"])
                    consume(dict(event="uncertain" if code == 4 else "confirmed", 会话="目标甲"))
                else:
                    consume(dict(event="skipped", 会话="目标甲", 原因="已跳过"))
                consume(dict(event="skipped", 会话="目标乙", 原因="已跳过"))
                consume(dict(event="summary", 已确认提交数=int(code == 6),
                             跳过数=2-int(code in (4, 6)), 不确定数=int(code == 4)))
                return code

            with (
                patch.object(m.time, "time", return_value=1001),
                patch.object(m, "events", side_effect=simulate) as run,
            ):
                self.assertEqual(m.execute(job, results)[0], code)
                run.assert_called_once()

    def test_no_receipt_for_replay_or_changed_job(self):
        for change in (
            {"attempts": ["目标甲"]}, {"phase": "取消中"}, {"idle": 1},
            {"mode": "now"}, {"targets": [target("目标乙")]}, {"deadline": 1400},
        ):
            job = self.job(phase="执行中", pid=os.getpid())
            m.db.save(m.db.ACTIVE, dict(job, **change))
            with patch.object(m.time, "time", return_value=1001), self.assertRaises(ValueError):
                m.update(job["id"], expected=job, attempt="目标甲")

    def test_unverified_summary_cannot_report_success(self):
        def fake(args, timeout, consume):
            consume(dict(event="summary", 已确认提交数=1, 不确定数=0, 跳过数=0))
            return 0

        with patch.object(m.time, "time", return_value=1001), patch.object(m, "events", side_effect=fake):
            with self.assertRaisesRegex(ValueError, "汇总"):
                m.execute(self.job(), {"目标甲": "未发送"})

    def test_recover_uncertain_after_worker_dies(self):
        job = self.job(phase="执行中", results={"目标甲": "结果不确定，勿重发"})
        with m.db.transaction():
            self.assertIsNone(m.db.active())
        report = m.db.load(m.db.HISTORY / (job["id"] + ".json"))
        self.assertEqual(report["code"], 4)
        self.assertIn("勿重发", report["phase"])

    def test_reports_interrupted_wait_without_recording_an_execution(self):
        job = self.job(phase="等待中", pid=9999)
        with m.db.transaction():
            self.assertIsNone(m.db.active())
        report = m.db.load(m.db.HISTORY / (job["id"] + ".json"))
        self.assertEqual(report["phase"], "预约等待中断，未开始执行")
        self.assertEqual(report["code"], 2)
        self.assertFalse(report.get("started"))

    def test_waiting_worker_is_only_recoverable_before_both_clocks_and_without_attempts(self):
        waiting = dict(waitRestarts=0, waitClock={"limit": 331, "corrected": 1})
        with (
            patch.object(m.db, "agent_loaded", return_value=True),
            patch.object(m.time, "time", return_value=980),
            patch.object(m.time, "monotonic", return_value=10),
        ):
            job = self.job(**waiting)
            with m.db.transaction():
                self.assertEqual(m.db.active(), job)
            for change in (
                {"phase": "执行中"}, {"started": 979}, {"attempts": ["目标甲"]},
                {"waitRestarts": 3}, {"boot": "上次开机"},
                {"epoch": 980}, {"waitClock": {"limit": 309, "corrected": 1}},
            ):
                with self.subTest(change=change):
                    self.job(**(waiting | change))
                    with m.db.transaction():
                        self.assertIsNone(m.db.active())
                    (m.db.HISTORY / "测试预约.json").unlink()

    def test_cancel_during_waiting_worker_restart_archives_cancellation(self):
        job = self.job(waitRestarts=0, waitClock={"limit": 350, "corrected": 0})
        with (
            patch.object(m.db, "agent_loaded", return_value=True),
            patch.object(m.time, "time", return_value=980),
            patch.object(m.time, "monotonic", return_value=10),
        ):
            cancelled = m.db.modify(job["id"])
        self.assertEqual(cancelled["code"], 130)
        self.assertFalse(m.db.ACTIVE.exists())

    def test_cancel_during_handoff_prevents_worker_claim(self):
        job = self.job(phase="启动中", pid=0, created=m.time.time())
        m.db.modify(job["id"])
        self.assertFalse(m.db.ACTIVE.exists())
        with self.assertRaises(ValueError):
            m.worker(job["id"])
        self.assertEqual(m.db.load(m.db.HISTORY / (job["id"] + ".json"))["code"], 130)

    def test_preflight_happens_before_time_input(self):
        calls = []

        def check(*args):
            calls.append("检查")
            return 0, [target()], []

        def cancel(prompt):
            if "执行时间" in prompt:
                calls.append("输入时间")
                raise EOFError()
            calls.append("选择")
            return ""

        with (
            patch.object(m.sys, "argv", ["schedule.py", "--foreground"]),
            patch.object(m, "preflight", side_effect=check),
            patch("builtins.input", side_effect=cancel),
            self.assertRaises(EOFError),
        ):
            m.main()
        self.assertEqual(calls, ["检查", "选择", "输入时间"])


class PreflightTests(unittest.TestCase):
    def setUp(self):
        import tempfile
        from unittest.mock import patch

        self.temp = tempfile.TemporaryDirectory(prefix="codex-preflight-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        patcher = patch.object(m, "BASE", self.root)
        patcher.start()
        self.addCleanup(patcher.stop)

    def check(self, rows, code=0, inspect=False):
        import io
        from contextlib import redirect_stdout

        output = io.StringIO()
        events = []
        for row in rows:
            kind = row.get("事件")
            if kind == "目标识别通过，未发送":
                events.append({**evidence(row["会话"]), **row})
            elif kind == "跳过":
                events.append(
                    dict(row, event="skipped",
                         reason=row.get("reason", "draft" if "草稿" in row["原因"] else "other"))
                )
            elif kind == "失败":
                events.append(dict(row, event="fatal"))
            elif row.get("项目") == "只读诊断目标":
                events.append(dict(row, event="inspect_ready"))
            else:
                events.append(dict(row, event="info"))
        if events and not inspect:
            events.append(
                summary(
                    sum(r["event"] == "target_ready" for r in events),
                    sum(r["event"] == "skipped" for r in events),
                )
            )

        def simulate(args, timeout, sink, **kw):
            for row in events:
                sink(row)
            return code

        with patch.object(m, "events", side_effect=simulate) as run, redirect_stdout(output):
            result, items, _ = m.preflight(inspect)
        return (result, [item["title"] for item in items]), output.getvalue(), run

    def test_duplicate_evidence_rejected(self):
        with self.assertRaises(ValueError):
            self.check([{"事件": "目标识别通过，未发送", "会话": "甲"}] * 2)

    def test_aliases_of_same_id_are_both_skipped(self):
        uid = str(m.uuid.uuid4())
        rows = [
            dict(事件="目标识别通过，未发送", 会话=name, 目标=dict(target(name), id=identifier))
            for name, identifier in [("甲", uid), ("乙", uid.upper()), ("丙", str(m.uuid.uuid4()))]
        ]
        result, output, _ = self.check(rows)
        self.assertEqual(result, (0, ["丙"]))
        self.assertIn("跳过 2 个", output)

    def test_ready_targets_are_unique_and_unready_targets_excluded(self):
        result, output, _ = self.check(
            [
                {"事件": "检查通过", "项目": "桌面状态", "详情": "未锁屏"},
                {"事件": "目标识别通过，未发送", "会话": "目标甲"},
                {"事件": "跳过", "会话": "目标乙", "原因": "composer 草稿不是恰好为继续"},
            ]
        )
        self.assertEqual(result, (0, ["目标甲"]))
        self.assertIn("可预约目标 1 个", output)
        self.assertIn("1. 目标甲  [可以发送]", output.split("检查完成")[-1])
        self.assertNotIn("不参与本次预约", output)
        self.assertNotIn("目标乙", output)
        self.assertNotIn("composer 草稿不是恰好为继续", output)

    def test_permissions_failure_explains_actual_terminal(self):
        from unittest.mock import patch

        with patch.dict(m.os.environ, {"TERM_PROGRAM": "iTerm.app"}):
            result, output, _ = self.check([{"事件": "失败", "原因": "缺少辅助功能权限"}], code=2)
        self.assertEqual(result, (2, []))
        self.assertIn("iTerm.app", output)
        self.assertIn("预约未建立", output)

    def test_zero_eligible_targets_blocks_scheduling(self):
        result, output, _ = self.check(
            [{"事件": "跳过", "会话": "目标甲", "原因": "composer 草稿不是恰好为继续"}], code=3
        )
        self.assertEqual(result, (3, []))
        self.assertIn("没有可预约目标", output)
        self.assertNotIn("目标甲", output)
        self.assertIn("已检查 1 个会话，均未检测到", output)
        self.assertIn("聊天历史中的「继续」不算草稿", output)
        self.assertNotIn("启动检查未通过", output)

    def test_other_failures_remain_visible(self):
        result, output, _ = self.check(
            [
                {"事件": "跳过", "会话": "异常目标", "原因": "切换后会话身份不符，禁止操作"},
                {"事件": "返回启动应用", "成功": False},
            ],
            code=3,
        )
        self.assertEqual(result, (3, []))
        self.assertIn("异常目标", output)
        self.assertIn("切换后会话身份不符", output)
        self.assertIn("请手动切回终端", output)
        self.assertIn("请先处理上方异常", output)
        self.assertNotIn("均未检测到", output)

    def test_disabled_send_button_still_allows_scheduling(self):
        result, output, _ = self.check(
            [
                {"事件": "目标识别通过，未发送", "会话": "额度耗尽目标", "发送按钮可用": False},
            ]
        )
        self.assertEqual(result, (0, ["额度耗尽目标"]))
        self.assertIn("发送按钮暂不可用，仍允许预约", output)
        self.assertIn("恢复可用后才发送", output)
        self.assertNotIn("预约未建立", output)

    def test_ordinary_chats_are_skipped_without_sidebar_advice(self):
        ordinary = dict(事件="跳过", 会话="普通对话", 原因="普通 ChatGPT 对话，不属于 Codex 会话",
                        reason="non_codex")
        result, output, _ = self.check([ordinary, dict(事件="目标识别通过，未发送", 会话="项目会话")])
        self.assertEqual(result, (0, ["项目会话"]))
        self.assertIn("1 个普通 ChatGPT 对话", output)
        self.assertNotIn("展开侧边栏", output)
        result, output, _ = self.check([ordinary], code=3)
        self.assertEqual(result, (3, []))
        self.assertIn("不会参与预约", output)

    def test_success_exit_without_evidence_is_rejected(self):
        result, _, _ = self.check([])
        self.assertEqual(result, (2, []))

    def test_readonly_checks_do_not_require_ready_draft(self):
        result, output, _ = self.check(
            [{"事件": "当前活动会话", "标题": "只读测试"},
             {"事件": "检查通过", "项目": "只读诊断目标", "详情": "会话可靠"}], inspect=True
        )
        self.assertEqual(result, (0, ["只读测试"]))
        self.assertIn("只读测试", output)
        self.assertIn("不要求草稿", output)

    def test_native_architecture_invocation(self):
        from unittest.mock import patch

        with patch.dict(m.os.environ, {"CODEX_CONTINUE_NATIVE_ARCH": "arm64"}):
            self.assertEqual(
                m.native_command("--preflight"),
                ["/usr/bin/arch", "-arm64", str(self.root / "bin/codex-continue"), "--preflight"],
            )
        with patch.dict(m.os.environ, {"CODEX_CONTINUE_NATIVE_ARCH": "invalid"}):
            self.assertEqual(
                m.native_command("--preflight"), [str(self.root / "bin/codex-continue"), "--preflight"]
            )

    def test_timeout_stops_check_and_explains_failure(self):
        import io
        import subprocess
        from contextlib import redirect_stdout
        from unittest.mock import patch

        output = io.StringIO()
        with (
            patch.object(
                m, "events", side_effect=subprocess.TimeoutExpired(["native"], 180, output=b"")
            ),
            redirect_stdout(output),
        ):
            self.assertEqual(m.preflight(), (2, [], []))
        self.assertIn("启动检查超时", output.getvalue())
        self.assertIn("预约未建立", output.getvalue())

    def test_human_output_and_structured_log(self):
        import io
        from contextlib import redirect_stdout

        output = io.StringIO()
        with redirect_stdout(output):
            m.log("已预约一次执行", 目标=["目标甲"], 返回码=0)
        self.assertIn("目标：目标甲", output.getvalue())
        self.assertFalse(output.getvalue().lstrip().startswith("{"))
        record = json.loads((self.root / "logs/预约.jsonl").read_text())
        self.assertEqual(record["目标"], ["目标甲"])


class StartupProcessTests(unittest.TestCase):
    def test_successful_preflight_only_process_does_not_schedule_or_send(self):
        import os
        import shlex
        import shutil
        import subprocess
        import sys
        import tempfile

        with tempfile.TemporaryDirectory(prefix="codex-ready-startup-") as directory:
            root = Path(directory)
            shutil.copyfile(m.__file__, root / "schedule.py")
            shutil.copytree(m.BASE / "automation", root / "automation")
            (root / "bin").mkdir()
            helper = root / "bin/codex-continue"
            payload = "\n".join(
                json.dumps(x, ensure_ascii=False) for x in [evidence("隔离测试目标"), summary()]
            )
            helper.write_text(
                '#!/bin/sh\n[ "$1" = "--preflight" ] || exit 99\nprintf \'%s\\n\' '
                + shlex.quote(payload)
                + "\n"
            )
            helper.chmod(0o700)
            env = os.environ.copy()
            env["CODEX_CONTINUE_HOME"] = str(root / "data")
            env.pop("CODEX_CONTINUE_NATIVE_ARCH", None)
            result = subprocess.run(
                [sys.executable, "-B", str(root / "schedule.py"), "--preflight"],
                check=False,
                input="",
                text=True,
                capture_output=True,
                env=env,
                timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("可预约目标 1 个", result.stdout)
            self.assertIn("未建立预约、未发送消息", result.stdout)
            self.assertNotIn("请输入执行时间", result.stdout)
            self.assertFalse((root / "logs/预约.jsonl").exists())

    def test_denied_preflight_stops_real_process_before_time_input(self):
        import os
        import shutil
        import subprocess
        import sys
        import tempfile

        with tempfile.TemporaryDirectory(prefix="codex-denied-startup-") as directory:
            root = Path(directory)
            shutil.copyfile(m.__file__, root / "schedule.py")
            shutil.copytree(m.BASE / "automation", root / "automation")
            (root / "bin").mkdir()
            helper = root / "bin/codex-continue"
            helper.write_text(
                '#!/bin/sh\nprintf \'%s\\n\' \'{"version":1,"event":"fatal","事件":"失败","原因":"缺少辅助功能权限"}\'\nexit 2\n'
            )
            helper.chmod(0o700)
            env = os.environ.copy()
            env["CODEX_CONTINUE_HOME"] = str(root / "data")
            env.pop("CODEX_CONTINUE_NATIVE_ARCH", None)
            result = subprocess.run(
                [sys.executable, "-B", str(root / "schedule.py"), "--foreground"],
                check=False,
                input="23:59\n",
                text=True,
                capture_output=True,
                env=env,
                timeout=10,
            )
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertNotIn("请输入执行时间", result.stdout)
            self.assertNotIn("已预约一次执行", result.stdout)
            self.assertIn("系统设置", result.stdout)
            records = [json.loads(line) for line in (root / "logs/预约.jsonl").read_text().splitlines()]
            self.assertEqual([row["事件"] for row in records], ["预约未建立"])


class DesktopWaitTests(Isolated):
    def replay_clock(self, samples):
        # 每个样本为（系统时间相对预约秒数，单调时钟秒数），使用真实等待逻辑。
        samples = iter(samples)
        wall, tick = next(samples)

        def advance(_):
            nonlocal wall, tick
            wall, tick = next(samples)

        def probe(option):
            self.assertGreaterEqual(wall, 0)
            return Mock(returncode=0, stdout="120")

        with (
            patch.object(m.time, "time", side_effect=lambda: 1000 + wall),
            patch.object(m.time, "monotonic", side_effect=lambda: tick),
            patch.object(m.time, "sleep", side_effect=advance),
            patch.object(m, "probe", side_effect=probe),
        ):
            return m.wait_for_start(self.job(), Mock())

    def test_intel_ntp_adjustment_keeps_beijing_window(self):
        correction = 4.178643465
        job = self.replay_clock([
            (-16920, 0), (-2976, 13944), (-2975 - correction, 13945),
            (-correction, 16920), (0, 16920 + correction),
        ])
        self.assertEqual((job["epoch"], job["started"], job["deadline"]), (1000, 1000, 1300))
        self.assertIn("到点前小幅校时", self.output.getvalue())

    def test_repeated_clock_adjustments_are_bounded(self):
        with self.assertRaisesRegex(ValueError, "时钟回拨"):
            self.replay_clock([(-100, 0), (-103, 1), (-106, 2), (-109, 3)])

    def test_waiting_restart_retains_previous_clock_corrections(self):
        job = self.job(waitClock={"limit": 408, "corrected": 8}, waitRestarts=1)
        with (
            patch.object(m.time, "time", return_value=899),
            patch.object(m.time, "monotonic", return_value=10),
            patch.object(m, "probe") as probe,
            self.assertRaisesRegex(ValueError, "时钟回拨"),
        ):
            m.wait_for_start(job, Mock())
        probe.assert_not_called()

    def test_correction_cannot_reopen_or_extend_started_window(self):
        for sample in [(-3, 11), (1, 15)]:
            with self.subTest(sample=sample), self.assertRaisesRegex(ValueError, "时钟回拨"):
                self.replay_clock([(-10, 0), sample])

    def test_expiry_after_ntp_adjustment_never_executes(self):
        with self.assertRaisesRegex(ValueError, "有效期"):
            self.replay_clock([(-120, 0), (-123, 1), (300, 424)])

    def simulate(self, codes, start=1000, idle=120, step=1, mode="schedule"):
        clock = [start]

        def sleep(_):
            clock[0] += step

        def probe(option):
            if option == "--idle":
                return Mock(returncode=0, stdout=str(idle))
            return Mock(returncode=codes.pop(0))

        power = Mock()
        with (
            patch.object(m.time, "time", side_effect=lambda: clock[0]),
            patch.object(m.time, "monotonic", side_effect=lambda: clock[0]),
            patch.object(m.time, "sleep", side_effect=sleep),
            patch.object(m, "probe", side_effect=probe),
        ):
            result = m.wait_for_start(self.job(mode=mode), power)
            self.assertEqual(result["phase"], "执行中")
            return power

    def test_unlocked_immediately(self):
        self.simulate([0])

    def test_readonly_observes_idle_and_reports_remaining_seconds(self):
        with self.assertRaisesRegex(ValueError, "有效期.*还需 11 秒"):
            self.simulate([0] * 5, idle=49, step=60, mode="inspect")

    def test_unlock_then_continue(self):
        self.simulate([5, 5, 0])
        self.assertIn("等待桌面解锁", self.output.getvalue())

    def test_locked_until_deadline_cancels(self):
        with self.assertRaisesRegex(ValueError, "有效期"):
            self.simulate([5] * 5, step=60)

    def test_already_late_does_not_probe(self):
        with self.assertRaisesRegex(ValueError, "有效期"):
            self.simulate([], start=1300)

    def test_probe_error_does_not_retry(self):
        with self.assertRaisesRegex(ValueError, "探测异常"):
            self.simulate([2])

    def test_busy_until_deadline_cancels(self):
        with self.assertRaisesRegex(ValueError, "有效期.*59/60 秒.*不补发"):
            self.simulate([0] * 5, idle=59, step=60)

    def test_untrusted_idle_rejected(self):
        for idle in ("inf", "nan", -1):
            with self.assertRaisesRegex(ValueError, "无法确定用户空闲时间"):
                self.simulate([0], idle=idle)

    def test_wake_before_start(self):
        power = self.simulate([0], start=880, step=60)
        self.assertEqual(
            [call.args for call in power.set.call_args_list],
            [("-i", True), ("-d", False), ("-d", True), ("-d", True)],
        )

    def test_clock_rollback_before_start_cannot_postpone_deadline(self):
        with (
            patch.object(m.time, "time", side_effect=[990, 990, 979]),
            patch.object(m.time, "monotonic", side_effect=[10, 11]),
            patch.object(m.time, "sleep"),
            self.assertRaisesRegex(ValueError, "时钟回拨"),
        ):
            m.wait_for_start(self.job(), Mock())

    def test_probe_timeout(self):
        with (
            patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired(["desktop"], 10)),
            self.assertRaisesRegex(ValueError, "超时"),
        ):
            m.probe("--check-desktop")


class SafetyTests(Isolated):
    def test_second_prompt_cannot_reuse_a_parallel_preflight(self):
        with m.db.preparing():
            with self.assertRaisesRegex(ValueError, "另一个终端"):
                with m.db.preparing():
                    self.fail("并行预检不应进入")
        with m.db.preparing():
            self.assertFalse(m.db.ACTIVE.exists())

    def test_switching_diagnostics_are_blocked_during_reservation(self):
        self.job()
        with m.db.acquire(), patch.object(m, "events") as events, patch.object(m.subprocess, "run") as run:
            for option in ("--preflight", "--test"):
                with patch.object(m.sys, "argv", ["schedule.py", option]), self.assertRaises(ValueError):
                    m.main()
            events.assert_not_called()
            run.assert_not_called()

    def test_bad_parameters(self):
        for line in [
            "--run-now --yes",
            "--run-now --expect-title 甲",
            "--run-now --self-test",
            "--expect-title --run-now",
            "--run-now --current-only",
            "--test --yes",
            "--test --pinned-title",
            "--run-now --current-only --expect-title 甲 --pinned-title 乙",
            "--inspect --pinned-title 甲",
            "--run-now --expect-title 甲 --expect-title 乙",
            "--timeout 2 --timeout 3",
            "--run-now --foreground",
            "--worker x --run-now",
        ]:
            with self.subTest(line=line), self.assertRaises(ValueError):
                m.cli.parse(line.split())

    def test_selection(self):
        items = ["甲", "乙", "丙"]
        for answer, result in [
            ("", items),
            ("1,3", ["甲", "丙"]),
            ("-2", ["甲", "丙"]),
            ("2，2", ["乙"]),
        ]:
            self.assertEqual(m.cli.select(items, answer), result)
        for answer in ["0", "4", "1,", "-1,2,3", "-2,-1"]:
            with self.assertRaises(ValueError):
                m.cli.select(items, answer)

    def test_user_config_and_override(self):
        with patch("builtins.input", side_effect=["600", "20", "90", "30", "n", "n"]):
            c = m.db.configuration(m.cli.parse(["--config-edit"]))
        self.assertEqual(c["schedule"]["validitySeconds"], 600)
        self.assertFalse(c["notifications"]["enabled"])
        once = m.db.configuration(m.cli.parse(["--timeout", "300", "--background"]))
        self.assertEqual(once["schedule"]["validitySeconds"], 300)
        self.assertTrue(once["runtime"]["background"])
        self.assertEqual(m.db.load(m.db.CONFIG), c)
        self.assertEqual(m.db.CONFIG.stat().st_mode & 0o777, 0o600)
        for flag in ["--idle", "--interval", "--timeout"]:
            with self.assertRaises(ValueError):
                m.db.configuration(m.cli.parse([flag, "0"]))

    def test_stale_and_reboot(self):
        for options in [{"pid": 9999}, {"boot": "上次开机", "pid": 0, "created": m.time.time()}]:
            self.job(**options)
            with m.db.transaction():
                self.assertIsNone(m.db.active())
            self.assertFalse(m.db.ACTIVE.exists())

    def test_active_lock_and_cancel(self):
        self.job(epoch=m.time.time() + 90)
        with m.db.acquire():
            with self.assertRaises(ValueError):
                m.db.ensure_free()
            with (
                patch.object(
                    m.sys, "argv", ["schedule.py", "--run-now", "--pinned-title", "甲", "--yes"]
                ),
                patch.object(m, "choose") as choose,
            ):
                with self.assertRaises(ValueError):
                    m.main()
                choose.assert_not_called()
            epoch = m.time.time() + 600
            self.assertEqual(m.db.modify("测试预约", epoch)["deadline"], epoch + 300)
            self.assertEqual(m.db.modify("测试预约")["phase"], "取消中")

    def test_notification_redaction(self):
        with patch.object(subprocess, "run") as notify:
            m.notification(self.job(), 4, {"机密标题": "结果不确定，请勿重发"})
            self.assertNotIn("机密标题", str(notify.call_args))
            self.assertIn("人工核对", str(notify.call_args))
            m.notification(self.job(config={"notifications": {"enabled": False}}), 0, {})
            notify.assert_called_once()

    def test_confirmation_default_no(self):
        args = m.cli.parse(["--run-now"])
        with patch("builtins.input", return_value=""), patch.object(m, "worker") as run:
            self.assertEqual(m.create(args, m.db.DEFAULTS, [target()]), 130)
            run.assert_not_called()

    def test_controlled_launch_failure(self):
        args = m.cli.parse([])
        with (
            patch.object(m, "read_time", return_value=2000),
            patch.object(subprocess, "run", side_effect=OSError("无法启动")),
            self.assertRaises(OSError),
        ):
            m.create(args, m.db.DEFAULTS, [target()])
        self.assertFalse(m.db.ACTIVE.exists())


if __name__ == "__main__":
    unittest.main()
