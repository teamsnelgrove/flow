#!/usr/bin/env python3
"""Run a command attached to a fresh pty, draining its output to a log file.

Unlike script(1) this never reads from stdin, so it is safe to run as a
background job. Usage: pty_run.py <logfile> <command> [args...]
"""
import fcntl
import os
import struct
import sys
import termios

log_path, argv = sys.argv[1], sys.argv[2:]
pid, fd = os.forkpty()
if pid == 0:
    os.execvp(argv[0], argv)

# forkpty gives a 0x0 window; set a real size so the TUI can lay out.
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

with open(log_path, "wb", buffering=0) as log:
    while True:
        try:
            data = os.read(fd, 65536)
        except OSError:
            break
        if not data:
            break
        log.write(data)
os.waitpid(pid, 0)
