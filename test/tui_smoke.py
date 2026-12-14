"""Run the actual escript in a private PTY against cli_smoke.sh's fake Codex."""
import json
import os
import pty
import select
import subprocess
import sys
import termios
import time

master, slave = pty.openpty()
termios.tcsetwinsize(slave, (24, 80))
original = termios.tcgetattr(slave)
os.environ.update(TERM="xterm-256color", NO_COLOR="1")
args = ["./norn", "chat", "--provider", "codex", "--model", "gpt-astra-3",
        "--workspace", sys.argv[1], "--approve", "--ephemeral"]
proc = subprocess.Popen(args, stdin=slave, stdout=slave, stderr=slave)
pending = b""


def expect(text):
    global pending
    mark = text.encode()
    end = time.monotonic() + 12
    while mark not in pending:
        if time.monotonic() >= end or proc.poll() is not None:
            raise AssertionError(f"Expected {text!r} in {pending[-2500:]!r}")
        if select.select([master], [], [], 0.1)[0]:
            pending += os.read(master, 65536)
    pending = pending.split(mark, 1)[1]


def send(keys):
    os.write(master, keys.encode())


try:
    expect("gpt-astra-3 is not listed")
    expect("model-b")
    send("\x1b[B\r")
    expect("codex  /  model-b")
    send("$fixture\r@a.md")
    expect("› a.md")
    send("\rreview this")
    expect("$fixture   @a.md")
    send("\r")
    expect("Approval required")
    send("y\r")
    expect("· @a.md")
    expect("Approval required")
    send("y\r")
    expect("30 tokens")
    send("\x10")
    expect("Choose a model")
    send("\x1b")
    expect("Message Norn")
    send("\x1b[A")
    expect("review this")
    send("\x03")
    expect("Message Norn")
    send("/permissions\r")
    expect("Workspace permissions")
    send("agent\r")
    expect("Agent · ask edits + Bash")
    send("/tools\r")
    expect("bash")
    send("/permissions\rread\r")
    expect("Read  ·")
    send("/memory\r")
    expect("Persistent memory is disabled")
    send("\x04")
    expect("\x1b[?1049l")
    assert proc.wait(timeout=5) == 0
    assert original == termios.tcgetattr(slave), "Terminal modes not restored"

    # Leave an approval pending, disconnect, then resume in a fresh BEAM instance.
    def cli(*args):
        return subprocess.check_output(["./norn", *args], text=True, timeout=12).strip()

    sid = cli("session", "new", "--provider", "codex", "--model", "model-b",
              "--workspace", sys.argv[1], "--approve")
    cli("submit", "--session", sid, "--skill", "fixture", "--file", "a.md", "review this")
    for attempt in range(2):
        pending = b""
        proc = subprocess.Popen(["./norn", "tui", "--session", sid],
                                stdin=slave, stdout=slave, stderr=slave)
        expect("NORN · service")
        expect("codex  /  model-b")
        expect("Approval required")
        if attempt == 0:
            key = json.loads(cli("session", "info", sid))["approval"]["id"]
        else:
            assert json.loads(cli("session", "info", sid))["approval"]["id"] == key
            send("y\r")
            expect("· @a.md")
            expect("Approval required")
            send("y\r")
            expect("30 tokens")
        send("\x04")
        expect("\x1b[?1049l")
        assert proc.wait(timeout=5) == 0
        assert original == termios.tcgetattr(slave)
    saved = json.loads(cli("session", "info", sid))
    assert saved["history"][-1]["content"] == "Norn"
    assert saved["active"] is None
    cli("session", "close", sid)
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    os.close(slave)
    os.close(master)
print("TUI smoke test passed")
