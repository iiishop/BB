# /// script
# requires-python = ">=3.12"
# dependencies = ["textual>=0.85"]
# ///
"""BB 启动器：第一次配置 + 日常启动，一个入口。

用 uv 跑就行：uv run scripts/bb_setup.py
配置会记住，下次直接按 F5 启动。
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from bbsetup.app import run

if __name__ == "__main__":
    run()
