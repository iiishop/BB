"""The launcher screen: configure once, then press start."""

from __future__ import annotations

from pathlib import Path
from typing import ClassVar

from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import Horizontal, Vertical, VerticalScroll
from textual.widgets import Button, Checkbox, Footer, Input, Label, RichLog, Static

from .actions import (
    Launcher,
    detect_environment,
    lan_address,
    port_in_use,
    prepare,
    repo_root,
)
from .config import DeployConfig, config_path


class SetupApp(App[None]):
    TITLE = "BB 启动器"
    SUB_TITLE = "第一次配置 + 日常启动"

    CSS = """
    Screen { background: $surface; }
    #titlebar {
        height: 3; padding: 0 2; content-align: left middle;
        background: $primary 12%; color: $text; text-style: bold;
    }
    #body { height: 1fr; padding: 0 1; }
    #form { width: 56; border: round $primary 40%; padding: 1 2; }
    #logs { border: round $primary 40%; padding: 0 1; }
    .field { height: auto; margin-bottom: 1; }
    .field Label { color: $text-muted; }
    .row { height: auto; }
    .row Checkbox { width: auto; margin-right: 2; }
    .row Input { width: 1fr; }
    .hint { color: $text-muted; height: auto; }
    #actions, #actions-2 { height: auto; margin-bottom: 1; }
    #actions Button, #actions-2 Button { width: 1fr; margin-right: 1; }
    #status { height: 1; padding: 0 2; color: $text-muted; }
    """

    BINDINGS: ClassVar[list[Binding]] = [
        Binding("ctrl+s", "save", "保存"),
        Binding("f5", "toggle", "启动/停止"),
        Binding("ctrl+r", "recheck", "重新检查"),
        Binding("q", "quit", "退出"),
    ]

    def __init__(self, root: Path | None = None, config: DeployConfig | None = None):
        super().__init__()
        self.root = root or repo_root()
        self.config = config or DeployConfig.load()
        self.launcher: Launcher | None = None

    # ---- layout -----------------------------------------------------------
    def compose(self) -> ComposeResult:
        yield Static("BB 启动器 · 配置一次，之后按 F5 启动", id="titlebar")
        with Horizontal(id="body"):
            with VerticalScroll(id="form"):
                with Vertical(classes="field"):
                    yield Label("数据目录")
                    yield Input(value=self.config.data_directory, id="data_directory")
                    yield Static("账号、消息、图片和两份数据库都放这里", classes="hint")
                with Vertical(classes="field"):
                    yield Label("服务端口")
                    yield Input(value=str(self.config.server_port), id="server_port")
                with Vertical(classes="field"):
                    with Horizontal(classes="row"):
                        yield Checkbox(
                            "启用管理后台",
                            value=self.config.admin_enabled,
                            id="admin_enabled",
                        )
                        yield Input(value=str(self.config.admin_port), id="admin_port")
                    yield Static("关掉只跑服务端；开着要先构建一次页面", classes="hint")
                with Vertical(classes="field"), Horizontal(classes="row"):
                    yield Checkbox(
                        "允许局域网访问", value=self.config.admin_lan, id="admin_lan"
                    )
                    yield Input(
                        value=self.config.lan_address or lan_address(),
                        id="lan_address",
                        placeholder="192.168.x.x",
                    )
                with Horizontal(id="actions"):
                    yield Button("保存", id="save")
                    yield Button("初始化", id="prepare")
                with Horizontal(id="actions-2"):
                    yield Button("启动", id="start", variant="primary")
                    yield Button("停止", id="stop", disabled=True)
            yield RichLog(id="logs", wrap=True, highlight=False, markup=False)
        yield Static("", id="status")
        yield Footer()

    # ---- lifecycle --------------------------------------------------------
    def on_mount(self) -> None:
        self.query_one("#logs", RichLog).border_title = "日志"
        self.query_one("#form", VerticalScroll).border_title = "配置"
        self.log_line(f"仓库 {self.root}")
        self.log_line(f"配置 {config_path()}")
        self.refresh_environment()
        if self.config.database.is_file():
            self.log_line("已找到现有数据库，可以直接按 F5 启动。")
        else:
            self.log_line("第一次配置：确认目录和端口，按「初始化」建库。")

    def refresh_environment(self) -> None:
        environment = detect_environment(self.root)
        self.log_line(
            "环境 uv {uv} · node {node} · 依赖 {venv} · 页面 {assets}".format(
                uv="有" if environment.uv else "缺失",
                node="有" if environment.node else "缺失",
                venv="已装" if environment.virtualenv_ready else "未装",
                assets="已构建" if environment.admin_assets_ready else "未构建",
            )
        )
        busy = []
        if port_in_use(self.config.server_port):
            busy.append(f"{self.config.server_port} 被占用")
        if self.config.admin_enabled and port_in_use(self.config.admin_port):
            busy.append(f"{self.config.admin_port} 被占用")
        self.log_line("端口：" + ("、".join(busy) if busy else "空闲"))
        ready = "可以启动" if environment.uv else "先装 uv"
        self.query_one("#status", Static).update(
            f"{ready} · {self.config.server_url()} · 配置存于 {config_path()}"
        )

    def log_line(self, message: str) -> None:
        self.query_one("#logs", RichLog).write(message)

    # ---- form -------------------------------------------------------------
    def read_form(self) -> DeployConfig | None:
        data_directory = self.query_one("#data_directory", Input).value.strip()
        server_port = self.query_one("#server_port", Input).value.strip()
        admin_port = self.query_one("#admin_port", Input).value.strip()
        admin_enabled = self.query_one("#admin_enabled", Checkbox).value
        admin_lan = self.query_one("#admin_lan", Checkbox).value
        address = self.query_one("#lan_address", Input).value.strip()

        if not data_directory:
            self.log_line("数据目录不能为空。")
            return None
        try:
            server_value, admin_value = int(server_port), int(admin_port)
        except ValueError:
            self.log_line("端口必须是数字。")
            return None
        for value in (server_value, admin_value):
            if not 1 <= value <= 65535:
                self.log_line("端口要在 1–65535 之间。")
                return None
        if admin_enabled and server_value == admin_value:
            self.log_line("服务端口和管理端口不能相同。")
            return None
        if admin_lan and not address:
            self.log_line("局域网访问需要填本机地址，例如 192.168.1.20。")
            return None
        return DeployConfig(
            data_directory=str(Path(data_directory).expanduser()),
            server_host="127.0.0.1",
            server_port=server_value,
            admin_enabled=admin_enabled,
            admin_port=admin_value,
            admin_lan=admin_lan,
            lan_address=address,
        )

    def apply(self) -> bool:
        config = self.read_form()
        if config is None:
            return False
        if (
            self.launcher
            and self.launcher.running
            and (
                config.server_port != self.config.server_port
                or config.data_directory != self.config.data_directory
            )
        ):
            self.log_line("正在运行，先停止再改端口或数据目录。")
            return False
        self.config = config
        self.log_line(f"配置已保存 {config.save()}")
        self.query_one("#status", Static).update(
            f"配置存于 {config_path()} · {config.server_url()}"
        )
        return True

    # ---- actions ----------------------------------------------------------
    def action_save(self) -> None:
        self.apply()

    def action_recheck(self) -> None:
        self.refresh_environment()

    def action_toggle(self) -> None:
        if self.launcher and self.launcher.running:
            self.run_worker(self._stop(), exclusive=True)
        else:
            self.run_worker(self._start(), exclusive=True)

    async def _start(self) -> None:
        if not self.apply():
            return
        start_button = self.query_one("#start", Button)
        start_button.disabled = True
        self.launcher = Launcher(self.config, self.root, self.log_line)
        if not await prepare(
            self.config,
            self.root,
            self.log_line,
            environment=detect_environment(self.root),
        ):
            start_button.disabled = False
            return
        if await self.launcher.start():
            self.query_one("#stop", Button).disabled = False
        else:
            start_button.disabled = False

    async def _stop(self) -> None:
        if self.launcher:
            await self.launcher.stop()
        self.query_one("#start", Button).disabled = False
        self.query_one("#stop", Button).disabled = True

    async def on_button_pressed(self, event: Button.Pressed) -> None:
        if event.button.id == "save":
            self.apply()
        elif event.button.id == "prepare":
            if not self.apply():
                return
            event.button.disabled = True
            try:
                await prepare(self.config, self.root, self.log_line)
            finally:
                event.button.disabled = False
        elif event.button.id == "start":
            await self._start()
        elif event.button.id == "stop":
            await self._stop()

    async def on_unmount(self) -> None:
        if self.launcher:
            await self.launcher.stop()


def run(root: Path | None = None) -> None:
    SetupApp(root=root).run()
