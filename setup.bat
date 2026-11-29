@echo off
REM BB launcher: make sure uv exists, then hand over to the TUI.
setlocal
cd /d "%~dp0"

where uv >nul 2>nul
if errorlevel 1 (
  echo BB 启动器需要 uv ^(Python 包管理器^)。
  echo 可以先用官方脚本安装：
  echo   powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 ^| iex"
  echo.
  set /p ANSWER=现在要装吗？[y/N] 
  if /i not "%ANSWER%"=="y" (
    echo 装好 uv 后再运行 setup.bat
    exit /b 1
  )
  powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"
  set "PATH=%USERPROFILE%\.local\bin;%PATH%"
)

uv run --quiet scripts\bb_setup.py %*
