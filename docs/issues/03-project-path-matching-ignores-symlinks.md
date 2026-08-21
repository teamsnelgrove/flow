# Project-relative path matching is a string compare, so symlinked paths open duplicate buffers

**Type:** bug
**Component:** `src/project_manager.zig`

## Summary

`normalize_file_path_project` decides whether a file belongs to the current
project by comparing path *strings*. The project directory is stored fully
resolved (via `realPathFile`), but a file path arriving from the command line
or an external tool is not resolved. When any component of the path is a
symlink, the prefix compare fails, the path is not made project-relative, and
the file is opened as a second buffer keyed by its absolute path — separate
from the buffer for the same file keyed by its relative path.

On macOS this is the default for anything under `/tmp` or `/var`
(`/tmp` -> `/private/tmp`), so it is easy to hit with `mktemp -d`.

## Reproduction

```
mkdir -p /tmp/proj && printf 'alpha\n' > /tmp/proj/a.txt
flow --project /tmp/proj /tmp/proj/a.txt
```

Flow resolves the project to `/private/tmp/proj`, but the file argument stays
`/tmp/proj/a.txt`. Observed state (via the control socket's `session_info`):

```
{"project":"/private/tmp/proj","file":"/tmp/proj/a.txt", ...}
```

Now navigate to the same file by its project-relative name (`a.txt`, e.g.
from the file picker or a goto-definition result). A **second** buffer is
created for the same file on disk, with its own undo history and its own
dirty flag.

**Expected:** one buffer per file on disk; `file` reported as `a.txt`.

## Cause

`normalize_file_path_project` (`src/project_manager.zig:1275-1285`) is a pure
string prefix test:

```zig
else if (std.mem.eql(u8, project, file_path[0..project.len]) and
         file_path[project.len] == std.fs.path.sep)
    file_path[project.len + 1 ..]
```

while the project name itself comes from `realPathFile` in
`project_manager.open` (`src/project_manager.zig:78-81`). The two sides of
the comparison are therefore not normalized the same way.

`Buffer.Manager` keys buffers by path string (`src/buffer/Manager.zig:9`), so
two spellings of the same file are two independent buffers.

## Impact

- Duplicate buffers for one file: edits in one are invisible to the other,
  and the second save silently clobbers the first.
- Undo history is split across the two buffers.
- Anything keyed on the buffer path misses: file-watcher reload matching, LSP
  document sync, MRU/cursor restore.

## Suggested fix

Resolve file paths through the same normalization as the project root before
matching and before using them as buffer keys — i.e. `realPath` the file (or
at least its existing parent directory, since the file may not exist yet)
rather than comparing raw strings. A cheaper partial fix is to retry the
prefix match against both the resolved and unresolved forms of the project
root, but that leaves the buffer-key duplication in place.

## Notes

Surfaced while writing an end-to-end test whose workdir came from
`mktemp -d`; the test now calls `pwd -P` to resolve the temp dir up front,
which sidesteps it. It also masked an unrelated bug during that work: an undo
that should have failed appeared to succeed, because the reopened file was
actually a different, fresh buffer.
