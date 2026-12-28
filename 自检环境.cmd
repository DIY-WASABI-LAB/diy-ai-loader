@echo off
chcp 65001 >nul
title DIY-AI模型装载 - 环境自检
echo.
echo   DIY-AI模型装载  环境自检
echo   ----------------------------------------
echo.
rem R5-W4-N19：-ExecutionPolicy Bypass 仅对本次 powershell 进程生效，不改全局执行策略；发布脚本建议数字签名。
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0模型装载器.ps1" -SelfTest
echo.
echo   判断标准：PowerShell 版本、CLR/.NET、WinForms 可用=True、本机 IPv4 有值、
echo   TCP 连接数、拉黑规则数、JSON 解析、HTTP+JSON 这几项都出结果，就说明本机环境没问题。
echo   “走 PS2 兜底分支”这一行平时显示 False，是正常；只有做兼容性测试时才会显示 True。
echo.
pause
