#!/usr/bin/env python3
"""Best-effort APFS copy-on-write (clonefile) seeding for git worktrees on macOS.

Populates files in a freshly created `--no-checkout` worktree by cloning regular
tracked files from the main project checkout whenever the path is clean in the
project checkout and has the exact same (mode, blob_sha) as the worktree's HEAD.
Caller then runs `git checkout-index --all` (without --force) to materialize any
remaining differing files, symlinks, or submodules.
"""

from __future__ import annotations

import ctypes
import errno
import os
import subprocess
import sys


def git_ls_tree(repo: str) -> dict[bytes, tuple[bytes, bytes]]:
    res = subprocess.run(
        ["git", "-C", repo, "ls-tree", "-r", "-z", "HEAD"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if res.returncode != 0:
        return {}
    entries: dict[bytes, tuple[bytes, bytes]] = {}
    for rec in res.stdout.split(b"\0"):
        if not rec:
            continue
        meta, sep, path = rec.partition(b"\t")
        if not sep or not path:
            continue
        parts = meta.split(b" ")
        if len(parts) != 3:
            continue
        mode, obj_type, sha = parts
        if obj_type == b"blob" and mode in (b"100644", b"100755"):
            entries[path] = (mode, sha)
    return entries


def git_dirty_paths(repo: str) -> set[bytes]:
    res = subprocess.run(
        ["git", "-C", repo, "status", "--porcelain", "-z", "--untracked-files=no"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if res.returncode != 0:
        # Fail closed: if status cannot be read, clone nothing so git handles checkout.
        return {b"*"}
    dirty: set[bytes] = set()
    parts = res.stdout.split(b"\0")
    i = 0
    while i < len(parts):
        rec = parts[i]
        i += 1
        if len(rec) < 4:
            continue
        status = rec[:2]
        path = rec[3:]
        dirty.add(path)
        if b"R" in status or b"C" in status:
            if i < len(parts):
                dirty.add(parts[i])
                i += 1
    return dirty


def main() -> int:
    if sys.platform != "darwin" or len(sys.argv) != 3:
        return 0

    project = os.fsencode(sys.argv[1])
    worktree = os.fsencode(sys.argv[2])
    if not os.path.isdir(project) or not os.path.isdir(worktree):
        return 0

    try:
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        clonefile = libc.clonefile
        clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
        clonefile.restype = ctypes.c_int
    except OSError:
        return 0

    dirty = git_dirty_paths(sys.argv[1])
    if b"*" in dirty:
        return 0

    src_tree = git_ls_tree(sys.argv[1])
    dst_tree = git_ls_tree(sys.argv[2])
    if not src_tree or not dst_tree:
        return 0

    made_dirs: set[bytes] = {worktree}
    for rel, dst_val in dst_tree.items():
        if rel in dirty or src_tree.get(rel) != dst_val:
            continue
        src_path = os.path.join(project, rel)
        dst_path = os.path.join(worktree, rel)
        if os.path.lexists(dst_path):
            continue
        parent = os.path.dirname(dst_path)
        if parent not in made_dirs:
            try:
                os.makedirs(parent, exist_ok=True)
            except OSError:
                continue
            made_dirs.add(parent)
        rc = clonefile(src_path, dst_path, 0)
        if rc != 0:
            err = ctypes.get_errno()
            # Not supported or cross-filesystem: stop trying and let git materialize files.
            if err in (errno.EXDEV, errno.ENOTSUP, getattr(errno, "EOPNOTSUPP", errno.ENOTSUP)):
                return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
