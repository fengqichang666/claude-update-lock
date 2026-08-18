# Claude Update Lock

Windows 下用于查看、禁止或恢复 Claude Desktop 与 Claude Code CLI 自动更新的 PowerShell 工具。

## 功能

- Claude Desktop：管理 `HKCU` 或 `HKLM` 下的 `SOFTWARE\Policies\Claude\disableAutoUpdates` 策略。
- Claude Code CLI：管理 `~/.claude/settings.json` 中的 `env.DISABLE_AUTOUPDATER`。
- 修改 CLI 配置前自动备份原 `settings.json`。
- 支持交互菜单，也支持命令行参数。

## 使用

双击 `claude-update-lock.cmd` 打开交互菜单。修改 Claude Desktop 策略时会请求管理员权限。

也可以在 PowerShell 中直接运行：

```powershell
# 查看状态，不修改任何设置
.\claude-update-lock.ps1 -Action status

# 禁止当前用户的自动更新
.\claude-update-lock.ps1 -Action lock

# 恢复当前用户的自动更新
.\claude-update-lock.ps1 -Action unlock

# 管理整台机器的 Claude Desktop 策略
.\claude-update-lock.ps1 -Action lock -Scope machine
.\claude-update-lock.ps1 -Action unlock -Scope machine

# 只处理 Claude Code CLI
.\claude-update-lock.ps1 -Action lock -CliOnly
.\claude-update-lock.ps1 -Action unlock -CliOnly
```

## 注意事项

- Windows 会保护 `SOFTWARE\Policies`，写入 `HKCU` 或 `HKLM` 的 Desktop 策略都可能需要管理员权限。
- Desktop 策略在完全退出并重新启动 Claude Desktop 后生效。
- 禁止自动更新后，安全和兼容性修复不会自动安装，请定期手动检查新版本。
- 解锁时工具只移除自身管理的值；策略键中若有其他内容，会予以保留。

## 系统要求

- Windows 10/11
- Windows PowerShell 5.1 或 PowerShell 7+

