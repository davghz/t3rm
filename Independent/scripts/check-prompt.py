#!/usr/bin/env python3
"""Verify shell startup with the built launcher, a controlling PTY and private dotfiles."""
import os
from pathlib import Path
import pty
import pwd
import select
import signal
import socket
import subprocess
import tempfile
import time

package = Path(__file__).resolve().parents[1]
bin_path = subprocess.check_output(
    ["swift", "build", "--package-path", str(package), "-c", "release", "--show-bin-path"], text=True
).strip()
launcher = Path(bin_path) / "T3ShellLauncher"


def read_until(fd, expected):
    data = bytearray()
    end = time.monotonic() + 5
    while expected not in data and time.monotonic() < end:
        if select.select([fd], [], [], 0.2)[0]:
            chunk = os.read(fd, 32768)
            if not chunk:
                break
            data.extend(chunk)
    if expected not in data:
        raise AssertionError(f"Missing {expected!r} in zsh PTY: {data!r}")


def check(root, custom, missing_home=False):
    physical = root / "physical-home"
    physical.mkdir()
    home = root / "logical-home"
    home.symlink_to(physical, target_is_directory=True)
    config = root / "my-dotfiles" if custom else home
    if custom:
        config.mkdir()
    env = dict(PATH="/usr/bin:/bin", TERM="xterm-256color", HOME="/", HISTFILE="/dev/null")
    if custom:
        env["ZDOTDIR"] = str(config)
    # GLOBAL_RCS would otherwise load host-specific startup files on the test runner.
    (config / ".zshenv").write_text("unsetopt GLOBAL_RCS\nT3_ORDER+=E\n")
    (config / ".zprofile").write_text("T3_ORDER+=P\n")
    (config / ".zshrc").write_text("T3_ORDER+=R\n" + ("PROMPT='custom%%> '\n" if custom else ""))
    (config / ".zlogin").write_text("T3_ORDER+=L\n")
    # First panes use the account home; later panes can open in an explicit directory.
    directory = str(root) if custom and not missing_home else ""
    configured_home = root / "missing" if missing_home else home
    expected_home = pwd.getpwuid(os.getuid()).pw_dir if missing_home else str(home)
    master, slave = pty.openpty()
    report = os.open(os.devnull, os.O_WRONLY)
    try:
        actions = [(os.POSIX_SPAWN_DUP2, slave, fd) for fd in (0, 1, 2)]
        actions.append((os.POSIX_SPAWN_DUP2, report, 3))
        pid = os.posix_spawn(launcher, ["t3rm-pty-helper", "/bin/zsh", directory, "en_US.UTF-8", str(configured_home)],
                             env, file_actions=actions)
    finally:
        os.close(report)
        os.close(slave)
    try:
        default_host = socket.gethostname().split(".")[0].encode()
        read_until(master, b"custom%> " if custom else default_host)
        os.write(master, b"""printf 'START%s|%s|%s|%s\\n' "$T3_ORDER" "$HOME" "$PWD" '100%'\r""")
        read_until(master, f"STARTEPRL|{expected_home}|{directory or expected_home}|100%".encode())
    finally:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        os.close(master)


for custom_prompt, missing_home in [(False, False), (True, False), (True, True)]:
    with tempfile.TemporaryDirectory() as temp:
        check(Path(temp), custom_prompt, missing_home=missing_home)
print("Account home, pane directory, login files, hostname, and custom zsh prompt passed.")
