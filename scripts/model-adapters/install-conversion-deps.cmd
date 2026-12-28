@echo off
REM 转换依赖安装脚本入口：默认只生成计划；加 -Apply 才执行 pip 安装。
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-conversion-deps.ps1" %*
