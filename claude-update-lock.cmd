@echo off
REM 双击启动 Claude 自动更新控制工具（交互菜单）
REM 需要管理员权限时（HKLM 选项），请右键此文件 -> 以管理员身份运行
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0claude-update-lock.ps1" %*
echo.
pause
