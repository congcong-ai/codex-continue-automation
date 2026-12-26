# 贡献指南

感谢你帮助改进 Codex Continue Automation。提交问题前，请阅读 README 的发送条件、常见问题及验证边界。

## 报告问题

请提供 macOS 版本、Intel 或 Apple Silicon 架构、目标应用版本、执行命令、预期行为和实际结果。优先使用 `--inspect` 或指定目标的 `--test` 复现。删除日志中的会话标题、聊天正文、文件路径及其它个人信息后，再附上必要片段。

不要公开完整 AX 树、访问令牌或未脱敏聊天历史。开发探针可能输出完整界面内容。

## 提交修改

1. 从当前主分支创建分支，保持改动范围清晰。
2. 修改会话识别或提交逻辑时，为相关失败边界补充内置回归测试。
3. 修改预约逻辑时，更新 `tests/test_schedule.py`。
4. 执行以下检查，在提交说明中注明结果与尚未验证的部分。

```bash
for script in install.sh codex-continue.sh scripts/runtime.sh; do bash -n "$script" || exit 1; done
./install.sh
./codex-continue.sh --self-test
python3 -B -m unittest discover -s tests -p 'test_*.py'
```

涉及架构兼容性时另行运行 `./install.sh --universal`。编译通过只能证明构建成功，不能替代目标机器上的真实运行验证。

## 发送逻辑约束

保留精确草稿匹配、会话身份复核、运行状态检查、进程互斥和单次发送限制。无法确认目标时应跳过；结果不确定时不得自动重发。测试命令不得发送消息。

GUI 验收使用独立测试会话，避免业务会话。提交说明须区分自动测试、只读检查、真实发送及服务器接收证据。

## 文档与许可

文档使用中文，命令、参数和 API 名称保持原样。描述能力时以当前源码与可复验证据为准。贡献内容按仓库的 MIT 许可证分发。
