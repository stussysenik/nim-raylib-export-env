# Lessons

## L1 — A "chunked, non-blocking" loop can still block on a single syscall

**Symptom:** `env_takeout` "got stuck in execution" — the window froze, the Stop
button was dead. Non-deterministic: sometimes fine, sometimes a hard hang.

**Wrong first instinct:** blame the file *reads* (`parseEnvFile`/`readFile`).

**Root cause (proven by instrumentation, not guessing):** the freeze was in
`readdir()` / `__getdirentries64`, i.e. `walkDir` *listing a directory* — not
reading a file. `~/Desktop` is an iCloud "Desktop & Documents" managed folder.
Directories whose contents are evicted to iCloud carry the macOS `dataless`
st_flag (`SF_DATALESS = 0x40000000`). Enumerating such a directory blocks the
calling thread while the File Provider fetches the listing from the server —
observed 11+ minutes, effectively forever when iCloud is slow/throttled/offline.
Because the app runs the walk on raylib's single main thread, the whole UI froze.

**Why the per-frame budget didn't help:** `DirsPerFrame` bounds *how many
directories are popped* per frame, but a single `walkDir` of one dataless
directory blocks the entire frame. Bounding the count of operations does nothing
if one operation has unbounded latency.

**Fix:** before `walkDir(dir)` or `readFile(path)`, call `isDataless()` —
an `lstat`-only check that reads the st_flag WITHOUT triggering materialization,
so it never blocks. Skip dataless nodes and surface a count in the UI. Result:
scan of the real home went from "hangs forever" to **3.4 s, 18,587 dirs, 57
dataless nodes skipped**.

### Debugging rules this taught (apply from first principles next time)

1. **Prove WHERE it blocks before fixing.** A hung process at 0% CPU in state
   `S` is *sleeping on a syscall*, not computing. Use:
   - `ps aux | grep proc` → confirm 0% CPU + `S`/`U` state = blocked on I/O.
   - `sample <pid> 2` → the top-of-stack frame names the exact blocking syscall
     (here: `__getdirentries64`, not `read`). This single step killed a wrong
     hypothesis (file reads) and found the real one (dir enumeration).
   - `lsof -p <pid>` → the open `DIR`/`REG` fd names the exact path it's stuck on.
2. **On macOS, suspect iCloud for any FS hang under `~/Desktop` or `~/Documents`.**
   Check `brctl status com.apple.CloudDocs` (is it managed & syncing?) and
   `ls -ldO <path>` (look for the `dataless` flag). `ls -ldO` on the dir node is
   safe; `ls -laO` (enumerate) re-triggers the same block.
3. **Never run blocking FS I/O on a UI/render thread.** Immediate-mode loops have
   no other thread to fall back on; one slow syscall = frozen app.
4. **`lstat`/flag checks don't materialize; `open`/`readdir` do.** Detect-then-skip
   beats try-then-block.
5. **Keep `scan_probe.nim` around** — it's the reusable harness that times every
   `walkDir`/`readFile` and flags dataless nodes. Re-run it to verify any future
   scan change stays non-blocking.

## L2 — Verify the fix against the real failing input, not a clean fixture

The bug only reproduces against an iCloud-managed tree with evicted files. A
`/tmp` fixture would have passed while the real app hung. Verification ran the
*actual* `~` walk: before = infinite hang, after = 3.4 s with 57 skips. Evidence
before assertions.
