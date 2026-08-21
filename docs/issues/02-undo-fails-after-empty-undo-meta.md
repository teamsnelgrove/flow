# Undo breaks after "close without saving": `error.UndoMetaSyntaxError`

**Type:** bug
**Component:** `src/buffer/Buffer.zig`, `src/tui/editor.zig`

## Summary

`Buffer.reset_to_last_saved` pushes an undo node with empty metadata. The
editor's undo path cannot parse empty metadata, so the next undo on that
buffer fails with `error.UndoMetaSyntaxError` and the user's undo history
becomes unusable from that point back.

Reachable through ordinary UI commands: edit a file, close it without
saving, reopen it, press undo.

## Reproduction

With a project at `/private/tmp/proj` containing `a.txt`:

```
open a.txt
insert some text          (buffer is now dirty)
close_file_without_saving
navigate back to a.txt
undo
```

**Actual:** the undo command fails with `error.UndoMetaSyntaxError`.
Verified via the control socket:

```
close_without_saving: {"ok":true}
reopen:               {"ok":true}
undo:                 {"ok":false,"error":"error.UndoMetaSyntaxError"}
```

**Expected:** undo restores the previous buffer state (or, if the discarded
state is intentionally not undoable, the node should not be pushed at all).

## Cause

`reset_to_last_saved` (`src/buffer/Buffer.zig:1602-1609`) stores an undo node
with a zero-length meta blob:

```zig
pub fn reset_to_last_saved(self: *Self, now: std.Io.Timestamp) void {
    if (self.last_save) |last_save| {
        self.store_undo(&[_]u8{}) catch {};
        ...
```

Undo metadata is expected to be CBOR of the shape `[[pre-cursels],
[post-cursels]]`. `restore_undo_meta` (`src/tui/editor.zig:1010-1016`)
rejects anything that is not a 2-element array:

```zig
if ((cbor.decodeArrayHeader(&iter) catch return error.UndoMetaSyntaxError) != 2)
    return error.UndoMetaSyntaxError;
```

An empty slice fails that check. The `if (meta.len > 0)` guard on the line
above only skips clearing cursors; it does not skip the header decode.

The only caller today is `close_file_without_saving`
(`src/tui/editor.zig:6388-6395`), which is why this shows up on reopen: the
buffer stays in the manager (hidden, not deleted) with the malformed node on
top of its undo stack.

## Suggested fix

Either:

1. Have `reset_to_last_saved` store well-formed meta (the editor's
   `store_undo_meta` output, as `update_buf_and_eol_mode` does), or
2. Make `restore_undo_meta`/`restore_redo_meta` treat empty meta as "no
   cursor state to restore" and return successfully.

(2) is the more robust fix since it hardens every producer of undo nodes;
(1) preserves cursor positions across the undo. Doing both seems reasonable.

## Notes

Found while adding an external-reload path that also needs to push an undo
node. That new code works around this by serializing proper cursor meta via
`Editor.store_undo_meta`; a buffer-level reload path that has no editor uses
a hand-written minimal `[[],[]]` blob (`0x82 0x80 0x80`). Both workarounds
disappear if (2) lands.
