"""通过隔离目录和替代程序测试完整命令行流程，绝不调用真实聊天。"""

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

FAKE = r"""
import json, os, sys, uuid
from pathlib import Path
home=Path(os.environ['CODEX_CONTINUE_HOME'])
home.mkdir(exist_ok=True)
args=sys.argv[1:]
def emit(event,**fields):
    print(json.dumps(dict(event=event,version=1,**fields)),flush=True)
if args[0]=='--preflight':
    for name in ['甲','乙','丙']:
        emit('target_ready',会话=name,目标=dict(title=name,pinned=True,fingerprint='b'*64),发送按钮可用=name!='乙')
    emit('summary',总数=3,预检通过数=3,已尝试数=0)
elif args==['--check-desktop']:
    pass
elif args==['--idle']:
    print(120)
elif args==['--check-permissions']:
    emit('info',事件='辅助功能权限检查',已授权=True)
elif args[0]=='--execute':
    job=json.loads((home/'state/active.json').read_text())
    assert job['id']==args[1] and job['pid']==os.getppid()
    assert job['phase']=='执行中'
    with (home/'记录').open('x') as f:
        json.dump(job,f)
    for item in job['targets']:
        nonce=str(uuid.uuid4())
        emit('attempt',会话=item['title'],run=job['id'],nonce=nonce)
        assert sys.stdin.readline().strip()==job['id']+' '+nonce
        saved=json.loads((home/'state/active.json').read_text())
        assert saved['results'][item['title']].startswith('结果不确定')
        if job['interval']==99:
            sys.exit(1)
        emit('confirmed',会话=item['title'])
    emit('summary',已确认提交数=len(job['targets']),跳过数=0,不确定数=0)
else:
    sys.exit(99)
"""


@unittest.skipUnless(sys.platform == "darwin", "需使用 macOS caffeinate 与开机标识")
class IntegrationTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.home = self.root / "配置 目录"
        src = Path(__file__).resolve().parents[1]
        shutil.copytree(src / "automation", self.root / "automation")
        shutil.copy(src / "schedule.py", self.root)
        (self.root / "bin").mkdir()
        helper = self.root / "bin/codex-continue"
        helper.write_text("#!/usr/bin/python3\n" + FAKE)
        helper.chmod(0o700)
        self.env = dict(os.environ, CODEX_CONTINUE_HOME=str(self.home))
        self.env.pop("CODEX_CONTINUE_NATIVE_ARCH", None)

    def call(self, *options, stdin="", code=0):
        result = subprocess.run(
            [sys.executable, "-B", str(self.root / "schedule.py"), *options],
            check=False,
            input=stdin,
            capture_output=True,
            text=True,
            env=self.env,
            timeout=30,
        )
        self.assertEqual(result.returncode, code, result.stderr + result.stdout)
        return result.stdout

    def test_real_process_selection_and_report(self):
        self.call("--run-now", "--timeout", "10", stdin="-2\ny\n")
        job = json.loads((self.home / "记录").read_text())
        self.assertEqual([item["title"] for item in job["targets"]], ["甲", "丙"])
        self.assertEqual(job["deadline"] - job["epoch"], 10)
        self.assertIn("全部成功", self.call("--history"))
        self.assertFalse((self.home / "state/active.json").exists())

    def test_interrupted_attempt_is_uncertain(self):
        self.call("--run-now", "--interval", "99", stdin="1\ny\n", code=4)
        self.assertIn("请人工核对", self.call("--history"))

    def test_reject_broadened_scope(self):
        self.call("--run-now", "--yes", "--pinned-title", "甲", code=2)
        self.assertFalse((self.home / "记录").exists())

    @unittest.skipUnless(os.environ.get("CODEX_TEST_LAUNCHD") == "1", "仅在本机显式测试一次性后台任务")
    def test_launchd_lifecycle(self):
        try:
            # 指定完整的未来日期，避免测试跨分钟时刚好触发。
            self.call("--detach", "--no-notify", stdin="1\n2099-01-01 12:00\n")
            self.assertIn("等待中", self.call("--status"))
            self.call("--run-now", code=2)
            self.assertIn("12:30", self.call("--reschedule", "2099-01-01 12:30"))
            self.call("--config-reset")
            self.assertFalse(
                json.loads((self.home / "state/active.json").read_text())["config"]["notifications"][
                    "enabled"
                ]
            )
        finally:
            if (self.home / "state/active.json").exists():
                self.call("--cancel")
                for _ in range(50):
                    if not (self.home / "state/active.json").exists():
                        break
                    time.sleep(0.1)
        self.assertFalse((self.home / "记录").exists())
        self.assertIn("取消", self.call("--history"))

    @unittest.skipUnless(os.environ.get("CODEX_TEST_LAUNCHD") == "1", "仅在本机显式测试后台跟踪")
    def test_default_terminal_follows_launchd_through_waiting_worker_restart(self):
        active = self.home / "state/active.json"
        with subprocess.Popen(
            [sys.executable, "-B", str(self.root / "schedule.py"), "--no-notify"],
            env=self.env, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        ) as proc:
            try:
                proc.stdin.write("1,3\n2099-01-01 12:00\n")
                proc.stdin.flush()
                for _ in range(150):
                    if active.exists() and json.loads(active.read_text())["phase"] == "等待中":
                        break
                    if proc.poll() is not None:
                        self.fail(proc.stdout.read())
                    time.sleep(0.1)
                else:
                    self.fail("后台任务未就绪")
                first = json.loads(active.read_text())
                service = f"gui/{os.getuid()}/local.codex-continue.{first['id']}"
                launch = subprocess.run(
                    ["/bin/launchctl", "print", service], capture_output=True, text=True,
                    check=True, timeout=5,
                ).stdout
                self.assertIn(f"\tpid = {first['pid']}\n", launch)
                self.assertIn(str(self.home), launch)
                os.kill(first["pid"], signal.SIGKILL)
                self.assertIn("等待中", self.call("--status"))
                for _ in range(150):
                    resumed = json.loads(active.read_text())
                    if resumed["pid"] != first["pid"]:
                        break
                    time.sleep(0.1)
                else:
                    self.fail("launchd 未接回等待")
                self.assertEqual(resumed["waitRestarts"], 1)
                for field in ("id", "epoch", "deadline", "targets", "waitClock"):
                    self.assertEqual(resumed[field], first[field])
                # 仅在隔离目录中将模拟任务改到两秒后，不修改系统时钟。
                self.assertIsNone(proc.poll())
                subprocess.run(
                    [sys.executable, "-B", "-c",
                     "import time; from automation import storage as db; "
                     "db.modify(db.load(db.ACTIVE)['id'], time.time()+2)"],
                    cwd=self.root, env=self.env, check=True, timeout=5,
                )
                output, _ = proc.communicate(timeout=20)
                self.assertEqual(proc.returncode, 0, output)
                self.assertIn("正在跟踪预约", output)
                self.assertIn("执行结果 全部成功", output)
                self.assertIn("· 甲  已确认新增界面历史", output)
                self.assertIn("· 丙  已确认新增界面历史", output)
                self.assertNotIn("· 乙", output)
                self.assertFalse(active.exists())
            finally:
                if active.exists():
                    self.call("--cancel")
                if proc.poll() is None:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
