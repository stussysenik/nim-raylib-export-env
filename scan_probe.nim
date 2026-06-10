## scan_probe — instrument the env_takeout scan to find WHERE it blocks.
## Replicates stepScan's walk exactly, but times every walkDir + readFile and
## flags iCloud "dataless" (evicted) files WITHOUT reading them.
##
##   nim c -d:release scan_probe.nim
##   ./scan_probe ~        # or any root
##
## Prints: slowest directory listings, slowest file reads, and every dataless
## file it would have blocked on. No secret values are printed.

import std/[os, strutils, sets, times, algorithm]

const
  MaxDepth = 12
  MaxDirs  = 200_000
  SkipDirs = toHashSet([
    "node_modules", "Library", "Applications", "Pictures", "Music", "Movies",
    "venv", "__pycache__", "dist", "build", "target", "vendor", "Pods",
    "DerivedData", "site-packages", "bower_components", "out"])

# macOS st_flags: SF_DATALESS (0x40000000) marks an APFS file whose contents
# live only in iCloud. open()/read() on it BLOCKS the thread on materialization.
const SF_DATALESS = 0x40000000'u32

{.emit: """
#include <sys/stat.h>
static unsigned int probe_stflags(const char* p) {
  struct stat st;
  if (lstat(p, &st) != 0) return 0;
  return (unsigned int)st.st_flags;
}
""".}

proc probe_stflags(p: cstring): uint32 {.importc, nodecl.}

proc isDataless(path: string): bool =
  (probe_stflags(path.cstring) and SF_DATALESS) != 0

proc isEnvName(name: string): bool =
  let n = name.toLowerAscii
  for noise in ["example", "sample", "template"]:
    if noise in n: return false
  if n == ".env": return true
  if n.startsWith(".env."):
    return n[5..^1] notin ["dist", "defaults", "schema", "test"]
  n.len > 4 and n.endsWith(".env")

proc ms(a, b: float): float = (b - a) * 1000.0

var
  slowDirs: seq[(float, string)]
  slowReads: seq[(float, string)]
  datalessHits: seq[string]
  totalDirs, totalFiles, totalReadBytes: int

let root = if paramCount() >= 1: paramStr(1).expandTilde() else: getHomeDir()
echo "probe root: ", root
echo "started:    ", now().format("HH:mm:ss")
let t0 = epochTime()

var stack = @[(root, 0)]
while stack.len > 0 and totalDirs < MaxDirs:
  let (dir, depth) = stack.pop()
  inc totalDirs

  # FIX under test: skip directories whose listing lives only in iCloud.
  # lstat (isDataless) never blocks; readdir on a dataless dir blocks forever.
  if isDataless(dir):
    datalessHits.add dir & "  (dir)"
    continue

  # Time the directory listing itself (walkDir reads all entries at once).
  let dStart = epochTime()
  var entries: seq[(PathComponent, string)]
  for kind, path in walkDir(dir, checkDir = false):
    entries.add (kind, path)
  let dMs = ms(dStart, epochTime())
  if dMs > 50: slowDirs.add (dMs, dir & "  (" & $entries.len & " entries)")

  for (kind, path) in entries:
    let name = path.lastPathPart
    case kind
    of pcDir:
      if depth < MaxDepth and not name.startsWith(".") and name notin SkipDirs:
        stack.add (path, depth + 1)
    of pcFile:
      if isEnvName(name):
        inc totalFiles
        # KEY CHECK: is this file evicted to iCloud? If so, reading it blocks.
        if isDataless(path):
          datalessHits.add path
          echo "  DATALESS (would block): ", path
          continue   # probe refuses to block; the real app does NOT — it reads
        let rStart = epochTime()
        try:
          let raw = readFile(path)
          totalReadBytes += raw.len
        except CatchableError:
          discard
        let rMs = ms(rStart, epochTime())
        if rMs > 50: slowReads.add (rMs, path)
    else: discard

let elapsed = ms(t0, epochTime())
echo "---"
echo "dirs walked:   ", totalDirs
echo "env files:     ", totalFiles
echo "bytes read:    ", totalReadBytes
echo "dataless hits: ", datalessHits.len, "   <-- each would freeze the UI thread"
echo "total time:    ", elapsed.int, " ms"
echo "---"
slowDirs.sort(proc(a, b: (float, string)): int = cmp(b[0], a[0]))
slowReads.sort(proc(a, b: (float, string)): int = cmp(b[0], a[0]))
echo "slowest directory listings:"
for (t, d) in slowDirs[0 ..< min(10, slowDirs.len)]:
  echo "  ", t.int, " ms  ", d
echo "slowest file reads:"
for (t, p) in slowReads[0 ..< min(10, slowReads.len)]:
  echo "  ", t.int, " ms  ", p
