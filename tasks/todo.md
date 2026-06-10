# Env Takeout — build log

```mermaid
mindmap
  root((Env Takeout))
    Scan
      chunked walk, stop button
      skip noise dirs + symlinks
    Review
      masked values, reveal toggle
      per-file include checkboxes
      click row → copy KEY=value
    Export
      single bundle, chmod 600
      restorable sections
    CLI
      --export / --to
      --restore / --force
```

## Plan
- [x] Toolchain check (Nim 2.2.6, naylib 26.08)
- [x] Typography: Inter + JetBrains Mono in `assets/`, 2× raster for HighDPI
- [x] Layout system: rect-cutting constraints, resizable window
- [x] Immediate-mode widgets: button, checkbox, text field, scroll areas
- [x] Chunked scanner: budget/frame, depth + dir caps, skip-list, no symlinks
- [x] Env parser: comments, `export` prefix, key validation, size cap
- [x] Export bundle: grouped by source, header docs, 0600 perms
- [x] Restore CLI: skip-existing default, `--force` override
- [x] Headless `--export` mode for scripting
- [x] Visual verification via `--shot --demo` screenshot loop
- [x] E2E test on fixtures (node_modules/example/symlink-loop edge cases)

## Review
Single file `env_takeout.nim` (~620 lines). All edge cases above verified by
running the binary against `/tmp/envtest` fixtures: skips vendored dirs and
example files, survives symlink loops, round-trips export → restore with
permissions intact. Screenshot verified light/minimal theme renders correctly.
Known quirk: raylib's `takeScreenshot` misreads the HighDPI framebuffer on
macOS, so shot mode runs at plain DPI (app itself runs HighDPI).

## Bugfix 2026-06-10 — UI froze ("stuck in execution") on scan
Root cause (proven, not guessed): `~/Desktop` is iCloud "Desktop & Documents"
managed; `walkDir`/`readdir` on an iCloud-evicted (`dataless`) directory blocks
the main thread forever while the File Provider fetches it. The /tmp fixtures
never exercised this. See `tasks/lessons.md` L1 for the full first-principles
trace (sample → `__getdirentries64`, lsof → exact stuck path).

Fix: added `isDataless()` (lstat-only, non-blocking) and skip dataless dirs/files
in `stepScan`, with a "N iCloud-only skipped" count in the status chip.
- [x] Instrumented `scan_probe.nim` to locate the blocking syscall
- [x] Confirmed block is in dir enumeration, not file reads
- [x] Guard both `walkDir` and `parseEnvFile` with `isDataless`
- [x] Verified: real `~` scan went from infinite hang → 3.4 s, 57 nodes skipped
- [ ] (optional) Add a way to force-download wanted dataless `.env` files before
      scanning (see iCloud notes) instead of silently skipping them.
