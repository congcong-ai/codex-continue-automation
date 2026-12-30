# Codex Continue Automation · macOS 一次性自动继续

提前在 Codex 的目标会话中写好「继续」，工具可以在指定的北京时间，或你确认立即执行后，逐个检查并尝试发送。它不会代写草稿，也不会循环催促模型。

适用于 macOS 14 及更新版本，支持 Intel、Apple Silicon 和 Rosetta 终端。Swift 通过 macOS 辅助功能接口操作本机桌面应用，Python 标准库管理预约。无第三方运行依赖，无需 API Key。社区项目，与 OpenAI 无隶属关系。

**默认预约**　后台运行，原终端持续显示进度和结果。看到“正在跟踪预约”后，关闭终端或按 Ctrl+C 只会退出查看。要停止后台预约，请执行 `./codex-continue.sh --cancel`。

[启动检查与故障排查](docs/preflight.md) · [验证记录](docs/verification.md) · [贡献指南](CONTRIBUTING.md) · [项目检索说明](docs/discoverability.md)

## 快速开始

需要 Xcode Command Line Tools 和 Python 3.9 或更新版本。缺少工具链时先运行 `xcode-select --install`。

```bash
git clone https://github.com/congcong-ai/codex-continue-automation.git
cd codex-continue-automation
./install.sh --universal
./codex-continue.sh --help
```

`./install.sh` 只构建本机架构。`--universal` 同时生成 x86_64 和 arm64 两个架构。启动器在二进制缺失、源码更新或架构不匹配时自动重建。路径可包含空格。

### 1. 分别检查终端与后台权限

```bash
./codex-continue.sh --check-permissions
./codex-continue.sh --check-background-permissions
```

哪一项未通过就申请对应权限，在「系统设置 → 隐私与安全性 → 辅助功能」中核对并开启系统实际列出的启动项，再运行对应检查。

```bash
./codex-continue.sh --request-permissions
./codex-continue.sh --request-background-permissions
```

后台预约会先检查用户级 launchd 进程的权限。尚未授权时可以用 `--foreground` 在已授权的终端预约。重新编译、更换解释器或移动目录后需重新检查。

### 2. 准备目标并预检

打开并登录包含 Codex 模式的本机桌面应用。给已保存的目标会话设置唯一标题，置顶，在底部输入框只写「继续」，保留草稿。先用以下命令确认识别情况。

```bash
# 仅读取焦点窗口，不激活应用、不切换会话
./codex-continue.sh --inspect

# 可切换会话、展开侧栏及置顶组，不发送
./codex-continue.sh --preflight
./codex-continue.sh --test --pinned-title '我的任务'
```

`--test` 要求发送按钮当前可用。`--preflight` 允许按钮暂时禁用，但必须能明确读取其状态，其余条件仍须全部满足。预检期间请勿操作窗口。

### 3. 预约与选择目标

```bash
./codex-continue.sh
```

扫描完成后，终端集中列出所有合格会话的编号、名称和发送按钮状态。普通 ChatGPT 对话会单独统计并跳过。回车全选，输入 `1,3` 只选第 1、3 项，`-2,4` 排除第 2、4 项。`a` 查看跳过原因，`r` 重新扫描，`q` 退出。没有合格目标时不会询问时间。

输入 `12:40` 或 `2027-01-01 12:40`，固定采用北京时间和 24 小时制。只填时分且今天该时刻已过时顺延至明天，已过期的完整日期时间会被拒绝。预约期间请保持登录，勿移动项目目录或替换程序。

原终端会显示选中会话、距开始或截止的秒数、等待原因、实际开始时间和各会话结果。看到“等待用户空闲，已空闲 12/60 秒”时，机器还需保持空闲 48 秒。键鼠操作会重置空闲计时，截止时间不延长。若一直未达到阈值，任务到期后结束，不补发。

| 命令 | 用途 |
| --- | --- |
| `./codex-continue.sh --status` | 查看预约时间、截止时间、目标和进度 |
| `./codex-continue.sh --follow` | 退出查看后重新跟踪当前预约，直至显示结果 |
| `./codex-continue.sh --reschedule 14:30` | 修改尚未到点的预约时间，保留目标和已冻结的配置 |
| `./codex-continue.sh --cancel` | 请求停止剩余操作，已触发的动作无法撤销 |
| `./codex-continue.sh --history` | 查看最近十份报告及每个目标的结果 |
| `./codex-continue.sh --foreground` | 前台等待，关闭终端或 Ctrl+C 取消 |
| `./codex-continue.sh --background` | 本次强制后台运行 |
| `./codex-continue.sh --detach` | 后台预约建立后立即返回命令行，不持续跟踪 |
| `./codex-continue.sh --schedule-inspect` | 预约一次只读诊断，显示当前会话名称、空闲倒计时与结果。到点后复核标题，不切换会话或发送消息 |
| `./codex-continue.sh --check-desktop` | 只检查登录、锁屏和控制台状态 |

同一 macOS 用户同时只能有一个预约或立即执行任务。预检和选择目标期间请在同一个终端完成操作。已有预约时，会切换会话的 `--preflight` 和 `--test` 暂停使用，仍可用 `--status`、`--follow` 查看进度。后台采用本次登录的临时 LaunchAgent。后台进程在预约时间前异常退出时，launchd 可接回等待，最多 3 次，并沿用原预约时间、有效期和目标。已到预约时间、已开始执行或系统已重启时，异常中断的任务会按失效处理，不补发。

## 立即执行

```bash
# 先筛选，再输入 y 确认。直接回车取消最终确认
./codex-continue.sh --run-now

# 只考虑指定的置顶会话
./codex-continue.sh --run-now --pinned-title '任务甲' --pinned-title '任务乙'

# 已明确指定目标时可以跳过交互确认
./codex-continue.sh --run-now --pinned-title '任务甲' --yes

# 仅处理当前已保存的会话，允许不置顶
./codex-continue.sh --test --current-only --expect-title '独立测试'
./codex-continue.sh --run-now --current-only --expect-title '独立测试'
```

已有预约时禁止立即执行。立即执行跳过启动前的空闲等待，执行中检测到用户操作仍会停止。`--expect-title` 必须与 `--current-only` 配套，不能和 `--pinned-title` 混用。禁止无目标的 `--yes`。请使用 Shell 入口，原生程序不接受直接传入的 `--run-now`。

## 个人配置

```bash
./codex-continue.sh --config
./codex-continue.sh --config-edit
./codex-continue.sh --config-reset
# 仅本次将有效期改为 10 分钟、间隔改为 30 秒，并关闭通知
./codex-continue.sh --timeout 600 --interval 30 --no-notify
```

| 设置 | 默认值 | 本次覆盖 |
| --- | --- | --- |
| 有效期 | 300 秒 | `--timeout` |
| 禁用按钮轮询间隔 | 15 秒 | `--interval` |
| 预约执行所需空闲时间 | 60 秒 | `--idle` |
| 提前唤醒显示器 | 60 秒 | `--wake-before` |
| 后台运行 | 开启 | `--foreground` 或 `--background` |
| 预约结束汇总通知 | 开启 | `--no-notify` |

命令行参数优先于个人配置，未配置时使用内置默认值。秒数接受 1 到 86400 的整数，提前唤醒可以设为 0。建立预约时冻结配置和所选目标，后续修改配置只影响新任务。

## 发送边界

- 只处理 Bundle ID 为 `com.openai.codex` 的唯一应用实例。置顶列表无法可靠解析时停止，不降级到普通会话。
- 优先识别带会话语义的稳定 ID，同时核验标题、侧栏行、工具栏、可用的选中状态及用户历史摘要。新版固定应用窗口名会使用唯一应用内网页的标题。缺少稳定 ID 时，多重证据仍有局限，标题和可读历史完全相同的替代会话可能无法区分。
- 草稿去除首尾空白后必须恰好为「继续」。系统提供的字符数或范围文本与输入框取值冲突、检测到附件移除控件、同一会话 ID 出现多个候选标题时，跳过相关目标。重名、改名、取消置顶、历史变化、草稿修改、运行中或排队也只影响对应目标。
- 先处理可以发送的会话。只有发送按钮明确禁用且其他条件全部满足的目标进入下一轮。轮询只重读状态，每个目标每轮任务最多点击一次发送按钮。
- 等待期间阻止系统空闲睡眠，允许显示器休眠。默认提前 60 秒尝试唤醒显示器，完成或取消后释放断言。不会自动解锁或修改系统锁屏策略。
- 到点后等待桌面解锁及用户空闲。按住鼠标主键、右键、中键或常用修饰键时会继续等待。执行过程中检测到键鼠操作、焦点切换、锁屏、进程或权限异常时停止剩余操作。
- 程序同时核对系统时间和单调时钟。两者都未到预约时刻时，允许累计最多 10 秒的小幅向后校时，原定北京时间和截止时间保持不变。任一计时已到点后，超过 1 秒的回拨仍会停止任务。过期不补发。
- 每轮点击前，后台进程先写入该目标的尝试记录并返回一次性回执。未收到匹配回执时禁止点击。取消和点击共用状态锁，已生效的取消会阻止后续点击。已触发的点击无法撤回。中断可能发生在记录尝试后、实际点击前，因此“结果不确定”也可能表示尚未点击。
- 发送动作成功返回，且原有可读用户消息顺序不变、末尾恰好追加一条「继续」，才确认界面成功。界面证据不能证明服务器接收。**出现不确定结果请先人工核对，切勿直接重跑。**

## 状态、日志与隐私

个人文件保存在 `~/Library/Application Support/CodexContinue/`。其中 `config.json` 保存设置，`state/` 保存预约状态、进程锁和后台输出，`history/` 保存报告。历史特征使用 SHA-256 摘要，不保存聊天正文。系统通知只包含结果及数量，通知显示受系统权限和专注模式影响。

项目内 `logs/preflight.log` 保存最近一次预检输出，`logs/执行.jsonl` 与 `logs/预约.jsonl` 保存事件。日志及报告可能包含标题、标识、摘要和本机路径，分享前请脱敏。`Sources/Probe.swift` 是开发探针，可能输出聊天内容。

| 退出码 | 含义 |
| --- | --- |
| 0 | 操作成功。持续跟踪时返回本次任务的最终退出码，使用 `--detach` 时只表示预约已建立 |
| 2 | 整体错误、超时、参数或权限异常 |
| 3 | 没有合格目标或全部跳过 |
| 4 | 存在不确定结果，禁止自动重发 |
| 5 | 独立桌面检查发现当前桌面不可用 |
| 6 | 部分成功，其余目标跳过 |
| 130 | 用户取消，或按 Ctrl+C 退出跟踪。退出跟踪不会取消后台预约 |

## 开发与验证

```bash
for script in install.sh codex-continue.sh scripts/runtime.sh; do bash -n "$script" || exit 1; done
./install.sh --universal
./codex-continue.sh --self-test
python3 -B -m unittest discover -s tests -p 'test_*.py'
```

`Sources/Accessibility/` 负责桌面和 AX 快照，`Sources/Codex/` 负责会话、输入区和历史识别，`Sources/Execution/` 负责参数、执行计划和发送。Python 入口为 `schedule.py`，`automation/` 负责命令行、状态存储和 macOS 集成。回归测试及脱敏样本在 `tests/`。

项目采用 [MIT 许可证](LICENSE)。欢迎提交脱敏的 [问题报告](https://github.com/congcong-ai/codex-continue-automation/issues)。
