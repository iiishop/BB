"""Exercise loopback UDP under the exact Runner release entitlements on macOS."""

import os
from contextlib import redirect_stdout
from pathlib import Path
import plistlib
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory


def exchange(binary, label, mode):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as echo:
        echo.bind(("127.0.0.1", 0))
        echo.settimeout(3)
        port = echo.getsockname()[1]
        with subprocess.Popen(
            [binary, mode, str(port)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        ) as process:
            replied = False
            try:
                payload, sender = echo.recvfrom(8)
            except socket.timeout:
                pass
            else:
                if payload == b"ping":
                    replied = echo.sendto(b"pong", sender) == 4

            try:
                output, _ = process.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                raise
            print(f"{label} {mode}: peer_replied={replied} exit={process.returncode}")
            print(output.rstrip())
            if replied and process.returncode == 0 and output.strip() == "received pong":
                return "round-trip"
            if label == "release" and process.returncode == 1 and "errno=" in output:
                return "socket-error"
            raise RuntimeError(f"{label} {mode}: inconclusive UDP probe")


def run(entitlements, work):
    expected = plistlib.loads(entitlements.read_bytes())
    for key in ("app-sandbox", "network.client", "device.audio-input"):
        if expected.get(f"com.apple.security.{key}") is not True:
            raise ValueError(f"missing release entitlement {key}")
    if "com.apple.security.network.server" in expected:
        raise ValueError("unexpected network.server in release signature")

    app = work / "WebRTCUdpProbe.app"
    binary = app / "Contents/MacOS/bb-webrtc-udp-probe"
    binary.parent.mkdir(parents=True)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "ai.bb.webrtc-udp-probe",
        "CFBundleName": "WebRTCUdpProbe",
        "CFBundleExecutable": binary.name,
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1",
    }))
    source = Path(__file__).with_suffix(".c")
    subprocess.run(
        ["xcrun", "clang", "-Wall", "-Wextra", "-Werror", source, "-o", binary],
        check=True,
    )
    modes = ("connected", "bound")
    for mode in modes:
        exchange(binary, "control", mode)

    subprocess.run(
        ["codesign", "--force", "--sign", "-", "--generate-entitlement-der",
         "--entitlements", entitlements, app],
        check=True,
    )
    subprocess.run(["codesign", "--verify", "--strict", app], check=True)
    signed = subprocess.check_output(
        ["codesign", "-d", "--entitlements", "-", "--xml", binary]
    )
    if plistlib.loads(signed) != expected:
        raise RuntimeError("signed UDP probe entitlements differ from Runner")
    print(f"Signed entitlements match Runner: {sorted(expected)}")
    for mode in modes:
        result = exchange(binary, "release", mode)
        print(f"release {mode} result={result}")


def record(entitlements, directory, log):
    with log.open("w") as sink, redirect_stdout(sink):
        try:
            run(entitlements, directory)
        except (OSError, ValueError, subprocess.SubprocessError, RuntimeError) as error:
            print(f"INCONCLUSIVE: {error}")
            sink.flush()
            subprocess.run(
                ["log", "show", "--last", "2m", "--style", "compact", "--predicate",
                 'eventMessage CONTAINS[c] "bb-webrtc-udp-probe"'],
                stdout=sink, stderr=subprocess.STDOUT, check=False, timeout=15,
            )


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bb-webrtc-udp-") as directory:
        workspace = os.environ.get("GITHUB_WORKSPACE")
        if workspace:
            evidence = Path(workspace, "macos-evidence")
            evidence.mkdir(exist_ok=True)
            # Preserve the verdict even if the packaging or auth smoke later fails.
            record(Path(sys.argv[1]), Path(directory), evidence / "webrtc-udp.log")
        else:
            run(Path(sys.argv[1]), Path(directory))
