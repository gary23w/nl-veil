"""Test an installed launcher with a disposable, space-containing profile."""
from contextlib import contextmanager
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


def environment(work, state=None):
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    env = dict(os.environ, HOME=str(work), NL_PORT=str(port), APPIMAGE_EXTRACT_AND_RUN="1",
               NL_TUNNEL="0", NL_BIND="127.0.0.1", NL_NO_OLLAMA_TUNE="1",
               NL_MODELS_DIR=str(work / "models"))
    env.pop("NEURON_LOOPS_DATA", None)
    if state is not None:
        env["NEURON_LOOPS_DATA"] = str(state)
    return env


def healthy(port, version):
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v1/health", timeout=2) as r:
            health = json.load(r)
        return health.get("ok") is True and health.get("version") == version
    except OSError:
        return False


@contextmanager
def server(launcher, work, env):
    # Keep all server output, including first-start account details, out of CI logs.
    process = subprocess.Popen([str(launcher.resolve()), "--server-only"], cwd=work, env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               start_new_session=os.name != "nt")
    try:
        yield process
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


@contextmanager
def running(launcher, version, work, state=None):
    env = environment(work, state)
    actual = subprocess.check_output([str(launcher.resolve()), "--build-version"],
                                     env=env, cwd=work, timeout=30)
    if actual.decode().strip() != version:
        raise RuntimeError(f"Version mismatch, expected {version}")
    with server(launcher, work, env) as process:
        for _ in range(150):
            if process.poll() is not None:
                raise RuntimeError(f"Server exited with code {process.returncode}")
            if healthy(env["NL_PORT"], version):
                yield env["NL_PORT"]
                return
            time.sleep(0.5)
        raise RuntimeError("Server did not become healthy")


def check(launcher, version, profile=None):
    with tempfile.TemporaryDirectory(prefix="Agent Garrett ") as test:
        work = Path(test)
        state = (profile or work) / "saved profile"
        marker = state / "test.txt"
        if not state.exists():
            state.mkdir()
            marker.write_text("do not erase")
        elif not (state / "auth.sqlite").is_file():
            raise RuntimeError("Previous installation's database disappeared")
        with running(launcher, version, work, state):
            if marker.read_text() != "do not erase" or not (state / "auth.sqlite").exists():
                raise RuntimeError("State path was not preserved")
    print("PASS launcher, version, isolated writable state and server health")


if __name__ == "__main__":
    check(Path(sys.argv[1]), sys.argv[2])
