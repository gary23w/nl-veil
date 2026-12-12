"""Smoke test the actual installed launcher with a disposable, space-containing profile."""
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request


def check(launcher, version, profile=None):
    with tempfile.TemporaryDirectory(prefix="Agent Garrett ") as test:
        work = Path(test)
        state = (profile or work) / "saved profile"
        state.mkdir(exist_ok=True)
        marker = state / "test.txt"
        if not marker.exists():
            marker.write_text("do not erase")
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        env = dict(os.environ, HOME=str(work), NEURON_LOOPS_DATA=str(state), NL_PORT=str(port),
                   APPIMAGE_EXTRACT_AND_RUN="1",
                   NL_TUNNEL="0", NL_BIND="127.0.0.1", NL_MODELS_DIR=str(work / "models"))
        base = [str(launcher.resolve())]
        actual = subprocess.check_output(base + ["--build-version"], env=env, cwd=test, timeout=30)
        if actual.decode().strip() != version:
            raise RuntimeError(f"Version mismatch, expected {version}")
        with (work / "output.log").open("wb") as log:
            process = subprocess.Popen(base + ["--server-only"], cwd=work, env=env, stdout=log,
                                       stderr=log, start_new_session=os.name != "nt")
            try:
                for _ in range(150):
                    if process.poll() is not None:
                        raise RuntimeError(f"Server exited with code {process.returncode}")
                    try:
                        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v1/health", timeout=2) as r:
                            health = json.load(r)
                        if health.get("ok") is True and health.get("version") == version:
                            break
                    except OSError:
                        pass
                    time.sleep(0.5)
                else:
                    raise RuntimeError("Server did not become healthy")
                if marker.read_text() != "do not erase" or not (state / "auth.sqlite").exists():
                    raise RuntimeError("State path was not preserved")
            finally:
                if process.poll() is None:
                    if os.name == "nt":
                        subprocess.run(["taskkill", "/PID", str(process.pid), "/T", "/F"], check=False,
                                       stdout=subprocess.DEVNULL, timeout=15)
                    else:
                        os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=12)
                    except subprocess.TimeoutExpired:
                        if os.name != "nt":
                            os.killpg(process.pid, signal.SIGKILL)
                        else:
                            process.kill()
                        process.wait(timeout=8)
    print("PASS launcher, version, isolated writable state and server health")


if __name__ == "__main__":
    check(Path(sys.argv[1]), sys.argv[2])
