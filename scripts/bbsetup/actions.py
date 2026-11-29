"""Everything the launcher actually does: check the box, prepare data, start BB."""

from __future__ import annotations

import asyncio
import os
import shutil
import socket
import sys
from dataclasses import dataclass
from pathlib import Path

from .config import DeployConfig

MIGRATE_SNIPPET = (
    "import sys; sys.path.insert(0, 'src');"
    "from pathlib import Path;"
    "from bb_server.storage import migrate;"
    "migrate(Path(sys.argv[1]));"
    "print('migrate ok')"
)


def repo_root(start: Path | None = None) -> Path:
    """Walk up from this file until the server package shows up."""
    current = (start or Path(__file__).resolve()).parent
    for candidate in [current, *current.parents]:
        if (candidate / "server" / "pyproject.toml").is_file():
            return candidate
    raise SystemExit("找不到 BB 仓库根目录（需要包含 server/pyproject.toml）")


@dataclass
class Environment:
    uv: str | None
    node: str | None
    npm: str | None
    virtualenv_ready: bool
    admin_assets_ready: bool

    @property
    def ready(self) -> bool:
        return bool(self.uv and self.virtualenv_ready)


def detect_environment(root: Path) -> Environment:
    return Environment(
        uv=shutil.which("uv"),
        node=shutil.which("node"),
        npm=shutil.which("npm"),
        virtualenv_ready=(root / "server" / ".venv" / "pyvenv.cfg").is_file(),
        admin_assets_ready=(root / "admin-ui" / "dist" / "index.html").is_file(),
    )


def lan_address() -> str:
    """Best-effort private IPv4 of a real network interface.

    The proxy TUN (198.18.0.0/15), docker bridges and link-local addresses all
    answer ``getaddrinfo`` too, so they are ranked last on purpose.
    """
    candidates: list[str] = []
    if sys.platform != "win32":
        try:
            import fcntl
            import struct

            for _, name in socket.if_nameindex():
                if any(
                    skip in name.lower()
                    for skip in (
                        "lo",
                        "docker",
                        "br-",
                        "veth",
                        "tun",
                        "tap",
                        "wg",
                        "flclash",
                    )
                ):
                    continue
                request = struct.pack("256s", name[:15].encode())
                try:
                    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                        info = fcntl.ioctl(sock.fileno(), 0x8915, request)
                except OSError:
                    continue
                candidates.append(socket.inet_ntoa(info[20:24]))
        except (ImportError, OSError):
            pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            candidates.append(str(info[4][0]))
    except OSError:
        pass

    def rank(address: str) -> int:
        if address.startswith(("127.", "169.254.", "0.")):
            return -1
        if address.startswith(("198.18.", "198.19.")):
            return -1
        if address.startswith("192.168."):
            return 0
        if address.startswith("10."):
            return 1
        if address.startswith("172.") and 16 <= int(address.split(".")[1]) <= 31:
            return 2
        return 3

    ranked = sorted(
        ((rank(a), a) for a in dict.fromkeys(candidates) if rank(a) >= 0),
        key=lambda item: item[0],
    )
    return ranked[0][1] if ranked else ""


def port_in_use(port: int, host: str = "127.0.0.1") -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.4)
        return sock.connect_ex((host, port)) == 0


async def run_command(
    args: list[str],
    *,
    cwd: Path,
    env: dict[str, str] | None = None,
    log,
) -> int:
    """Stream a child process line by line into the log pane."""
    log(f"$ {' '.join(args)}")
    process = await asyncio.create_subprocess_exec(
        *args,
        cwd=str(cwd),
        env=child_environment(env),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,
    )
    assert process.stdout is not None
    async for raw in process.stdout:
        log(raw.decode("utf-8", "replace").rstrip())
    code = await process.wait()
    log(f"[exit {code}]")
    return code


def child_environment(extra: dict[str, str] | None = None) -> dict[str, str]:
    """The launcher itself runs inside a uv-managed env; children must not."""
    environment = {
        k: v for k, v in os.environ.items() if k not in ("VIRTUAL_ENV", "PYTHONHOME")
    }
    environment.update(extra or {})
    return environment


def uv_command(root: Path, *args: str) -> list[str]:
    return [shutil.which("uv") or "uv", "run", "--locked", "--no-sync", *args]


async def prepare(
    config: DeployConfig,
    root: Path,
    log,
    *,
    environment: Environment | None = None,
) -> bool:
    """Create data directories, install the venv if missing, run migrations."""
    environment = environment or detect_environment(root)
    if not environment.uv:
        log("缺少 uv：https://docs.astral.sh/uv/ 装好后再来。")
        return False

    for directory in (config.database.parent, config.avatars, config.media):
        directory.mkdir(parents=True, exist_ok=True)
        log(f"目录就绪 {directory}")

    if not environment.virtualenv_ready:
        log("第一次运行，正在安装服务端依赖（uv sync）…")
        if (
            await run_command(["uv", "sync", "--locked"], cwd=root / "server", log=log)
            != 0
        ):
            log("依赖安装失败，检查网络或 uv 版本。")
            return False

    if (
        await run_command(
            uv_command(root, "python", "-c", MIGRATE_SNIPPET, str(config.database)),
            cwd=root / "server",
            log=log,
        )
        != 0
    ):
        log("初始化数据库失败。")
        return False

    if (
        config.admin_enabled
        and not (root / "admin-ui" / "dist" / "index.html").is_file()
    ):
        if not environment.npm:
            log(
                "管理后台页面还没构建，而且这台机器没有 npm；先装 Node 或关掉管理后台。"
            )
            return False
        log("正在构建管理后台页面（npm ci && npm run build）…")
        if await run_command(["npm", "ci"], cwd=root / "admin-ui", log=log) != 0:
            return False
        if (
            await run_command(["npm", "run", "build"], cwd=root / "admin-ui", log=log)
            != 0
        ):
            return False
    return True


class Launcher:
    """Owns the child processes so the TUI can stop them again."""

    def __init__(self, config: DeployConfig, root: Path, log) -> None:
        self.config, self.root, self.log = config, root, log
        self.server: asyncio.subprocess.Process | None = None
        self.admin: asyncio.subprocess.Process | None = None

    @property
    def running(self) -> bool:
        return bool(self.server and self.server.returncode is None)

    async def start(self) -> bool:
        if self.running:
            self.log("服务端已经在运行。")
            return True
        if port_in_use(self.config.server_port):
            self.log(
                f"端口 {self.config.server_port} 已被占用，换一个端口或先停掉占用的进程。"
            )
            return False
        self.server = await self._spawn(
            uv_command(self.root, "python", "-m", "bb_server"),
            cwd=self.root / "server",
            env=self.config.server_environment(),
            prefix="server",
        )
        if self.config.admin_enabled:
            if port_in_use(self.config.admin_port):
                self.log(f"端口 {self.config.admin_port} 已被占用，管理后台没起。")
            else:
                self.admin = await self._spawn(
                    uv_command(self.root, "bb-admin"),
                    cwd=self.root / "server",
                    env=self.config.admin_environment(self.root / "admin-ui" / "dist"),
                    prefix="admin",
                )
        await asyncio.sleep(1.0)
        self.log(f"服务端 {self.config.server_url()}")
        if self.config.admin_enabled:
            self.log(f"管理后台 {self.config.admin_url()}（首次登录 admin/admin）")
        return True

    async def _spawn(self, args, *, cwd, env, prefix) -> asyncio.subprocess.Process:
        process = await asyncio.create_subprocess_exec(
            *args,
            cwd=str(cwd),
            env=child_environment(env),
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
        )
        asyncio.create_task(self._pump(process, prefix))
        return process

    async def _pump(self, process: asyncio.subprocess.Process, prefix: str) -> None:
        assert process.stdout is not None
        async for raw in process.stdout:
            self.log(f"{prefix} | {raw.decode('utf-8', 'replace').rstrip()}")
        self.log(f"{prefix} 已退出（code {process.returncode}）")

    async def stop(self) -> None:
        for name in ("admin", "server"):
            process = getattr(self, name)
            if process and process.returncode is None:
                process.terminate()
                try:
                    await asyncio.wait_for(process.wait(), timeout=8)
                except TimeoutError:
                    process.kill()
                self.log(f"{name} 已停止")
            setattr(self, name, None)


def platform_note() -> str:
    if sys.platform == "win32":
        return "Windows：数据目录默认在 %LOCALAPPDATA%\\bb"
    return "首次启动会自动建目录、装依赖、跑迁移"
