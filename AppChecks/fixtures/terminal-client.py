"""Drive the system SSH client through a PTY with isolated key and host verification files."""
import errno
import fcntl
import os
import pty
import shlex
import struct
import sys
import termios

command, identity, known_hosts, mode = sys.argv[1:]
options = [
    "/usr/bin/ssh", "-i", identity,
    "-oIdentitiesOnly=yes", "-oIdentityAgent=none", "-oBatchMode=yes",
    "-oUserKnownHostsFile=" + known_hosts, "-oGlobalKnownHostsFile=/dev/null",
]
argv = shlex.split(command)
assert argv[:2] == ["LANG=en_US.UTF-8", "/usr/bin/ssh"]
pid, fd = pty.fork()
if pid == 0:
    def size(columns, rows):
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("4H", rows, columns, 0, 0))
    size(82, 26)
    os.execve(options[0], options + argv[2:],
              {**os.environ, "LANG": "en_US.UTF-8", "TERM": "xterm-256color"})
else:
    output = bytearray()
    resize_sent = False
    typed = False
    while True:
        try:
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            output.extend(chunk)
        except OSError as exc:
            if exc.errno != errno.EIO:
                raise
            break
        if not typed and "会话已建立".encode() in output:
            typed = True
            os.write(fd, "你好\n".encode())
        if not resize_sent and "输入 你好".encode() in output:
            resize_sent = True
            print("INTERACTIVE", flush=True)
            if mode == "normal":
                fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("4H", 39, 103, 0, 0))
    _, raw = os.waitpid(pid, 0)
    status = os.waitstatus_to_exitcode(raw)
    print(output.decode("utf-8", "replace"), flush=True)
    if mode == "unknown-key":
        assert status == 255 and not typed and b"Host key verification failed" in output, status
    else:
        assert b"PTY 82x26" in output and typed and resize_sent
        if mode == "normal":
            assert b"RESIZE 103x39" in output and status == 37, status
        else:
            assert status == 255, status
    print("EXIT", status, flush=True)
