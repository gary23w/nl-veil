"""Exercise real package defaults, then hold a profile while a second package starts."""
from contextlib import closing
import os
from pathlib import Path
import runpy
import sqlite3
import sys
import tempfile

smoke = runpy.run_path(str(Path(__file__).with_name("smoke-managed.py")))
running, server = smoke["running"], smoke["server"]


def verify(state, marker):
    if (state / "installation-test").read_text() != marker:
        raise RuntimeError("Profile marker changed")
    db = (state / "auth.sqlite").as_uri() + "?mode=ro"
    with closing(sqlite3.connect(db, uri=True)) as conn:
        if conn.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise RuntimeError("Database integrity check failed")


def exercise(first, second, version, work):
    windows = os.name == "nt"
    if windows:
        # Unpackaged Windows binaries write next to the executable. Never start a real install.
        if os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
            raise RuntimeError("Use a disposable hosted Windows runner")
        left, right = first.parent / "data", second.parent / "data"
        if left.resolve() == right.resolve():
            raise RuntimeError("Windows installs unexpectedly share a profile")
    else:
        left = right = work / ".local/share/garrett/data"
    for state in {left, right}:
        if (state / "auth.sqlite").exists():
            raise RuntimeError("Expected a fresh profile")
        state.mkdir(parents=True, exist_ok=True)
        with (state / "installation-test").open("x") as file:
            file.write(state.parent.name)

    # Distinct ephemeral ports ensure a port conflict cannot masquerade as a profile lock.
    for holder, contender, profile in [(first, second, left), (second, first, right)]:
        with running(holder, version, work) as port:
            verify(profile, profile.parent.name)
            if windows:
                other = right if profile == left else left
                with running(contender, version, work):
                    verify(other, other.parent.name)
                    verify(profile, profile.parent.name)
            env = smoke["environment"](work, profile if windows else None)
            if env["NL_PORT"] == port:
                raise RuntimeError("Unexpected port reuse")
            with server(contender, work, env) as process:
                if process.wait(timeout=30) != 75:
                    raise RuntimeError("A second writer was not refused with EX_TEMPFAIL")
            if not smoke["healthy"](port, version):
                raise RuntimeError("Second launch disrupted the original server")
        verify(profile, profile.parent.name)
    print("PASS default paths, writer exclusion, handover in both directions and database integrity")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="Agent Garrett home ") as tmp:
        exercise(Path(sys.argv[1]).absolute(), Path(sys.argv[2]).absolute(), sys.argv[3], Path(tmp))
