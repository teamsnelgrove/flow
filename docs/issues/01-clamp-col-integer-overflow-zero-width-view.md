# Panic: integer overflow in `View.clamp_col` when the view has zero columns

**Type:** bug (crash)
**Component:** `src/buffer/View.zig`

## Summary

Any cursor clamp against a zero-width view panics with `integer overflow`.
This happens whenever Flow runs on a terminal that reports a `0x0` window
size — most commonly a pty created by `forkpty()` without a subsequent
`TIOCSWINSZ`, which is the default in test harnesses and CI runners.

## Reproduction

Run Flow attached to a pty whose window size is never set, then trigger a
cursor clamp (e.g. any `navigate`/`goto_line`):

```python
# pty0.py — forkpty with no TIOCSWINSZ
import os, sys
pid, fd = os.forkpty()
if pid == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
while True:
    d = os.read(fd, 65536)
    if not d: break
    sys.stdout.buffer.write(d)
```

```
python3 pty0.py flow --project /tmp/proj /tmp/proj/a.txt
# then cause a clamp, e.g. via the control socket or a keybinding:
#   {"cmd":"navigate","args":{"file":"a.txt","line":1}}
```

**Actual:**

```
thread 49104041 panic: integer overflow
src/buffer/View.zig:122:50: 0x10531b17f in clamp_col (flow)
    } else if (cursor.col > self.col + self.cols - 1) {
                                                 ^
src/buffer/View.zig:134:19: in clamp_offset (flow)
```

**Expected:** no crash. A zero-width view should clamp to column 0 (or the
clamp should be a no-op) until a real window size arrives.

## Cause

`clamp_col` (`src/buffer/View.zig:119-124`) subtracts from `self.cols`
without guarding against zero:

```zig
} else if (cursor.col > self.col + self.cols - 1) {
    self.col = cursor.col - self.cols + 1;
}
```

With `self.cols == 0`, `self.col + self.cols - 1` underflows.

Note that the sibling `clamp_row` (`View.zig:114-116`) already uses
saturating subtraction (`-|`) for exactly this shape of expression, so this
looks like an inconsistency rather than an intentional invariant:

```zig
} else if (cursor.row > self.row + self.rows -| bottom_min_border_distance) {
    self.row = cursor.row + bottom_min_border_distance -| self.rows;
}
```

## Suggested fix

Mirror `clamp_row` and use saturating arithmetic in `clamp_col`, or return
early when `self.cols == 0`. Worth a quick audit for the same pattern
elsewhere in `View.zig`.

## Notes

Found while building an end-to-end test harness that drives Flow in a
headless pty (`test/pty_run.py` now sets an 80x24 window size specifically to
avoid this). The workaround is trivial for a harness we control, but the
panic is reachable by any embedder that forgets `TIOCSWINSZ`, and a resize to
zero from a real terminal would hit the same path.
