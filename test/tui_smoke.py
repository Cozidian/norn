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
    expect("\x1b[?1006h")
    expect("\x1b[?1000h")
    expect("gpt-astra-3 is not listed")
    expect("model-b")
    send("\x1b[B\r")
    expect("History off")
    expect("codex  /  model-b")
    send("$fixture\r@a.md")
    expect("› a.md")
    send("\rreview this")
    expect("$fixture   @a.md")
    send("\x0brename Draft notes")
    expect("/rename Draft notes")
    send("\r")
    expect("Conversation renamed")
    send("\x0bsave /unused")
    expect("Esc return to draft")
    send("\x1b")
    expect("review this")
    send("\r")
    expect("Approval required")
    send("y\r")
    expect("· @a.md")
    expect("Approval required")
    send("y\r")
    expect("30 tokens")
    send("/context\r")
    expect("last model input")
    expect("Session tokens")
    send("/help\r")
    expect("/fork DIR")
    send("draft in progress")
    expect("draft in progress")
    send("\x1b[<64;12;8M" * 2)
    expect("Esc latest")
    send("\x0c")
    expect("draft in progress")
    expect("Esc latest")
    send("\x1b[<65;12;8M" * 2)
    expect("/fork DIR")
    send("\x15")
    expect("Message Norn")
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
    expect("Ask  ·  Agent · edits + Bash")
    send("/doctor\r")
    expect("Text · read ask · create ask")
    expect("Commands · bash ask · jobs ask")
    send("/tools\r")
    expect("bash")
    send("/permissions\rread\r")
    expect("Read  ·")
    send("/memory\r")
    expect("Persistent memory is disabled")
    send("\x04")
    expect("\x1b[?1000l")
    expect("\x1b[?1006l")
    expect("\x1b[?1049l")
    assert proc.wait(timeout=5) == 0
    assert original == termios.tcgetattr(slave), "Terminal modes not restored"

    # Queue a second turn and send a correction while the first one is streaming.
    pending = b""
    live_args = ["model-b" if arg == "gpt-astra-3" else arg for arg in args]
    proc = subprocess.Popen(live_args, stdin=slave, stdout=slave, stderr=slave,
                            env={**os.environ, "NORN_TEST_MODE": "tui-live"})
    expect("Message Norn")
    send("start\r")
    expect("Ready to steer")
    send("\x0c")  # Force a full repaint. Normal frames write only changed rows.
    expect("Tab steer")
    send("summarize next\r")
    expect("Queued · 1   summarize next")
    send("/queue\r")
    expect("Queue · in order")
    send("\x1b")
    expect("Tab steer")
    send("use bullets\tunfinished")
    expect("Bullets applied")
    expect("Queue finished")
    send(" draft")
    expect("unfinished draft")
    send("\x04")
    expect("\x1b[?1049l")
    assert proc.wait(timeout=5) == 0
    assert original == termios.tcgetattr(slave)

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
            item = cli("enqueue", "--session", sid, "withdraw me")
            cli("queue", sid, "pause")
            queue = json.loads(cli("queue", sid))
            assert queue["paused"] and queue["items"][0]["id"] == item
            cli("queue", sid, "remove", item)
            assert json.loads(cli("queue", sid))["items"] == []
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
    # The service owns model discovery. A broken client-side Codex executable
    # must have no bearing on the picker and must never be invoked.
    client_bin = os.path.join(os.environ["NORN_HOME"], "client-only")
    os.makedirs(client_bin)
    broken = os.path.join(client_bin, "codex")
    with open(broken, "w") as wrapper:
        wrapper.write('#!/bin/sh\ntouch "$0.invoked"\nexit 42\n')
    os.chmod(broken, 0o700)
    client_env = {**os.environ, "PATH": client_bin + os.pathsep + os.environ["PATH"]}
    pending = b""
    proc = subprocess.Popen(["./norn", "tui", "--session", sid],
                            stdin=slave, stdout=slave, stderr=slave, env=client_env)
    expect("Message Norn")
    send("\x12")
    expect("Prompt history")
    send("review\rhandoff\r")
    expect("Handoff through turn 1")
    send("codex\r")
    expect("model-a")
    send("\r")
    expect("Copy dialogue through turn 1?")
    expect("private text")
    send("\x1b[B\r")
    expect("codex  /  model-a")
    expect("Dialogue copied")
    assert not os.path.exists(broken + ".invoked")
    send("\x04")
    expect("\x1b[?1049l")
    assert proc.wait(timeout=5) == 0
    assert original == termios.tcgetattr(slave)
    assert json.loads(cli("session", "info", sid))["selection"]["model"] == "model-b"
    # Observe the same session from a fresh, non-interactive command.
    observer = subprocess.Popen(["./norn", "events", sid], stdout=subprocess.PIPE, text=True)
    try:
        assert select.select([observer.stdout], [], [], 10)[0], "Missing event snapshot"
        snapshot = json.loads(observer.stdout.readline())
        assert snapshot["type"] == "snapshot" and snapshot["info"]["history"] == []
        assert snapshot["info"]["id"] == sid
        cli("session", "rename", sid, "Reviewed")
        cli("session", "close", sid)
        lines, _ = observer.communicate(timeout=10)
        assert observer.returncode == 0
        assert [json.loads(line) for line in lines.splitlines()] == [
            {"type": "renamed", "name": "Reviewed", "run": None}, {"type": "closed"}
        ]
    finally:
        if observer.poll() is None:
            observer.kill()
            observer.wait()

    # No provider request is necessary to approve and inspect a background job.
    sid = cli("session", "new", "--provider", "codex", "--model", "model-b",
              "--workspace", sys.argv[1], "--mode", "agent")
    cli("job", "start", sid, "printf 'offline job'; sleep 25")
    pending = b""
    proc = subprocess.Popen(["./norn", "tui", "--session", sid],
                            stdin=slave, stdout=slave, stderr=slave)
    expect("HOST Bash")
    expect("Approval required")
    send("y\r")
    expect("Job running")
    send("/jobs\r")
    expect("Background jobs")
    send("\r")
    expect("Following output")
    jobs = json.loads(cli("jobs", sid))
    assert len(jobs) == 1
    job = jobs[0]["id"]
    assert json.loads(cli("job", "show", sid, job))["output"] == "offline job"
    send("xstop\r")
    expect("Job cancelled")
    send("\x1b")
    expect("Background jobs")
    send("\x1b")
    expect("Message Norn")
    # Submit a real edit through another client while the TUI is subscribed.
    cli("tool", sid, "replace_text", json.dumps({"path": "a.md", "old": "Norn", "new": "Draft"}))
    expect("Review workspace change")
    expect("Approval required")
    expect("Tab diff")
    send("\t")
    expect("Proposed change")
    expect("@@ line 1 @@")
    expect("Tab exact request")
    send("y\r")
    expect("Updated a.md")
    send("/changes\r")
    expect("Session changes")
    send("a.md\r")
    expect("- Norn")
    expect("+ Draft")
    edits = json.loads(cli("changes", sid))
    assert len(edits) == 1
    assert "+ Draft" in json.loads(cli("changes", sid, edits[0]["id"]))["preview"]
    send("u")
    expect("Restore the previous text?")
    send("\x1b[B\r")
    expect("Change undone")
    with open(os.path.join(sys.argv[1], "a.md"), encoding="utf-8") as draft:
        assert draft.read() == "Norn"
    assert json.loads(cli("changes", sid)) == []
    # A command can be remembered, but changing even one argument prompts.
    send("/auto\r")
    expect("Tool approvals · Auto")
    send("ask\r")
    expect("Ask · review every tool")
    send("/auto on\r")
    expect("Auto · review risky actions")
    cli("tool", sid, "bash", json.dumps({"command": "pwd"}))
    expect("exit status 0")
    cli("tool", sid, "bash", json.dumps({"command": "mkdir -p drafts && echo review > drafts/note.md && cat drafts/note.md"}))
    expect("exit status 0")
    with open(os.path.join(sys.argv[1], "drafts/note.md"), encoding="utf-8") as note:
        assert note.read() == "review\n"
    # Exercise output folding through the service and the real terminal.
    with open(os.path.join(sys.argv[1], "long.txt"), "w", encoding="utf-8") as report:
        report.write("data\n" * 9 + "end of report\n")
    cli("tool", sid, "bash", json.dumps({"command": "cat long.txt"}))
    expect("Output · 10 lines · exit status 0 · Ctrl+O expand")
    send("\x0f")
    expect("end of report")
    expect("Ctrl+O collapse")
    send("\x0f")
    expect("Ctrl+O expand")
    # A real narrow terminal should keep a JSON result readable and preserve
    # the draft while the user inspects the transcript.
    termios.tcsetwinsize(slave, (20, 44))
    with open(os.path.join(sys.argv[1], "settings.json"), "w", encoding="utf-8") as settings:
        settings.write('{"engine":"docker","network":false}\n')
    cli("tool", sid, "bash", json.dumps({"command": "cat settings.json"}))
    expect("╭─ json")
    expect('│   "network": false')
    send("keep my draft")
    expect("keep my draft")
    send("\x0f")
    expect("Ctrl+O compact")
    termios.tcsetwinsize(slave, (24, 140))
    expect("keep my draft")
    send("\x0f\x15")
    expect("Message Norn")
    termios.tcsetwinsize(slave, (24, 80))
    cli("tool", sid, "bash", json.dumps({"command": "ls -ld no-such-draft"}))
    expect("no-such-draft · not found · exit status 2")
    cli("tool", sid, "bash", json.dumps({"command": "set -e\nprintf 'one'\nprintf 'two'"}))
    expect("HOST Bash")
    expect("printf 'one'")
    expect("printf 'two'")
    expect("Always allow")
    send("a")
    expect("› a  Always allow")
    send("\r")
    expect("onetwo")
    assert json.loads(cli("session", "info", sid))["remembered"] == {"bash": 1}
    cli("tool", sid, "bash", json.dumps({"command": "set -e\nprintf 'different'"}))
    expect("Approval required")
    send("n\r")
    expect("bash · deny")
    send("/auto reset\r")
    expect("remembered approvals cleared")
    assert json.loads(cli("session", "info", sid))["remembered"] == {}
    send("\x04")
    expect("\x1b[?1049l")
    assert proc.wait(timeout=5) == 0
    assert original == termios.tcgetattr(slave)
    assert json.loads(cli("session", "info", sid))["history"] == []

    # The line client can answer the same pending request in one terminal.
    cli("tool", sid, "bash", json.dumps({"command": "sh -c 'printf line-client'"}))
    pending = b""
    proc = subprocess.Popen(["./norn", "session", "attach", sid],
                            stdin=slave, stdout=slave, stderr=slave)
    expect("HOST Bash")
    expect("Choose [N]")
    send("always\r")
    expect("exit status 0")
    expect("norn>")
    send("/quit\r")
    assert proc.wait(timeout=5) == 0
    assert json.loads(cli("session", "info", sid))["remembered"] == {"bash": 1}
    cli("approvals", sid, "reset")
    assert json.loads(cli("session", "info", sid))["remembered"] == {}
    cli("session", "close", sid)

    # Resume a local journal by its title without touching the original.
    if len(sys.argv) > 2:
        original_history = cli("history", sys.argv[2])
        pending = b""
        proc = subprocess.Popen(["./norn", "resume"], stdin=slave, stdout=slave, stderr=slave)
        expect("Saved conversations")
        expect("saved   line one line two")
        send("line one\r")
        expect("codex  /  fixture")
        expect("No workspace")
        expect("line two")
        send("/rename Draft review\r")
        expect("Conversation renamed")
        send("\x13")
        expect("Live conversations")
        expect("Draft review")
        # Continuing an older standalone transcript creates a shared copy.
        live_id, = (s["id"] for s in json.loads(cli("graph")) if s["name"] == "Draft review")
        path = os.path.join(os.environ["NORN_HOME"], "sessions", live_id + ".jsonl")
        os.utime(path, (1, 1))
        assert json.loads(cli("history", "prune", "--days", "30", "--apply"))["ids"] == []
        assert os.path.isfile(path)
        send("\x04")
        expect("\x1b[?1049l")
        assert proc.wait(timeout=5) == 0
        assert original == termios.tcgetattr(slave)
        assert cli("history", sys.argv[2]) == original_history
        assert cli("history").splitlines() == [sys.argv[2]]
        assert json.loads(cli("session", "info", live_id))["history"][-1]["content"] == "Norn"

    # Cold start from an ordinary project directory. The provider picker
    # must not mint a blank conversation just to attach to a service.
    cli("stop")
    pending = b""
    exe = os.path.abspath("./norn")
    proc = subprocess.Popen([exe], cwd=sys.argv[1], stdin=slave, stdout=slave, stderr=slave)
    expect("Choose a provider")
    assert json.loads(cli("graph")) == []
    send("codex\r")
    expect("model-b")
    send("model-b\r")
    expect("Workspace permissions")
    send("read\r")
    expect("Updated")
    send("/rename First ordinary chat\r")
    expect("Conversation renamed")
    send("\x04")
    expect("\x1b[?1049l")
    assert proc.wait(timeout=5) == 0
    active, = json.loads(cli("graph"))
    assert active["name"] == "First ordinary chat" and active["mode"] == "read"
    sid = active["id"]
    assert json.loads(cli("session", "info", sid))["environment"]["root"] == sys.argv[1]
    # Enter stops just the browser listener. A session started in an ordinary
    # terminal must still be alive on the very same service afterward.
    service_pid = json.loads(cli("status"))["pid"]
    pending = b""
    proc = subprocess.Popen([exe, "yggdrasil", "--no-open"], stdin=slave, stdout=slave, stderr=slave)
    expect("Press Enter to stop the browser server")
    send("\r")
    assert proc.wait(timeout=8) == 0
    assert json.loads(cli("status"))["pid"] == service_pid
    assert json.loads(cli("graph")) == [active]
    # No directory change or reconfiguration is required in another client.
    pending = b""
    other = os.path.join(sys.argv[1], "another")
    os.mkdir(other)
    proc = subprocess.Popen([exe, "resume", sid], cwd=other, stdin=slave, stdout=slave, stderr=slave)
    expect("First ordinary chat")
    send("/archive\r")
    expect("Archive for all clients?")
    send("archive\r")
    expect("Live conversations")
    assert json.loads(cli("graph")) == []
    # A new conversation after archive uses this client's current defaults,
    # even though the service was originally started in the parent folder.
    config = os.path.join(os.environ["NORN_HOME"], "config.json")
    with open(config) as file:
        original_config = json.load(file)
    with open(config, "w") as file:
        json.dump({"defaults": {"workspace": ".", "mode": "read", "container_engine": "docker"}}, file)
    send("\x1b")
    expect("Choose a provider")
    send("codex\r")
    expect("model-b")
    send("model-b\r")
    expect("codex  /  model-b")
    active, = json.loads(cli("graph"))
    new = json.loads(cli("session", "info", active["id"]))
    assert new["environment"]["root"] == other and new["container_engine"] == "docker"
    with open(config, "w") as file:
        json.dump(original_config, file)
    send("\x04")
    expect("\x1b[?1049l")
    assert proc.wait(timeout=5) == 0
    assert original == termios.tcgetattr(slave)
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    os.close(slave)
    os.close(master)
print("TUI smoke test passed")
