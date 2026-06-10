## env_takeout — collect your scattered .env keys into one portable bundle.
##
##   Build:    nim c -d:release env_takeout.nim
##   Run:      ./env_takeout
##   Restore:  ./env_takeout --restore <bundle.env> [--force]
##
## Design notes
##   • Layout is built by *cutting* rectangles (cutTop/cutLeft/...) — every
##     region owns its space, nothing is absolutely positioned, so the UI
##     reflows cleanly when the window resizes.
##   • Widgets are immediate-mode: each one reads input and draws in the
##     same call. No retained widget tree, no callbacks.
##   • The folder scan is chunked: a fixed budget of directories is walked
##     per frame, so the UI never blocks and a Stop button always works.
##   • Privacy: nothing leaves this machine. Values are masked by default,
##     the exported bundle is written with permissions 0600, and symlinks
##     are never followed (no cycle / escape surprises).

import raylib
import std/[os, strutils, strformat, times, unicode, algorithm, sets, math]

# ── Theme ────────────────────────────────────────────────────────────────────

proc hex(v: int): Color =
  Color(r: uint8(v shr 16 and 0xFF), g: uint8(v shr 8 and 0xFF),
        b: uint8(v and 0xFF), a: 255)

const
  cBg        = hex 0xFAF9F7   # warm paper
  cWhite     = hex 0xFFFFFF
  cHair      = hex 0xE7E4DE   # hairline borders
  cHairSoft  = hex 0xF1EFEA   # row separators
  cInk       = hex 0x1C1B19
  cMuted     = hex 0x8B867D
  cFaint     = hex 0xB7B2A8
  cAccent    = hex 0x0F766E   # deep teal
  cAccentHov = hex 0x0C5F58
  cAccentBg  = hex 0xE7F2F0
  cRowSel    = hex 0xF3F1EB
  cRowHov    = hex 0xF8F6F2
  cOk        = hex 0x2F7D4F
  cOkBg      = hex 0xE9F3EC
  cErr       = hex 0xB4543A
  cErrBg     = hex 0xF9ECE7
  cDisabled  = hex 0xEAE7E1

# ── Layout: rectangle cutting ────────────────────────────────────────────────

proc rc(x, y, w, h: float32): Rectangle =
  Rectangle(x: x, y: y, width: w, height: h)

proc cutTop(r: var Rectangle, h: float32): Rectangle =
  result = rc(r.x, r.y, r.width, h); r.y += h; r.height -= h

proc cutBottom(r: var Rectangle, h: float32): Rectangle =
  result = rc(r.x, r.y + r.height - h, r.width, h); r.height -= h

proc cutLeft(r: var Rectangle, w: float32): Rectangle =
  result = rc(r.x, r.y, w, r.height); r.x += w; r.width -= w

proc cutRight(r: var Rectangle, w: float32): Rectangle =
  result = rc(r.x + r.width - w, r.y, w, r.height); r.width -= w

proc pad(r: Rectangle, n: float32): Rectangle =
  rc(r.x + n, r.y + n, r.width - 2*n, r.height - 2*n)

proc padXY(r: Rectangle, px, py: float32): Rectangle =
  rc(r.x + px, r.y + py, r.width - 2*px, r.height - 2*py)

# ── Fonts & text ─────────────────────────────────────────────────────────────

var fTitle, fUI, fUIMed, fMono, fMonoMed: Font

proc fontCodepoints(): seq[int32] =
  for c in 32..126: result.add c.int32
  for c in [0x00B7, 0x2013, 0x2014, 0x2022, 0x2026, 0x2192, 0x2713]:
    result.add c.int32

proc loadCrisp(name: string, size: int32): Font =
  # Rasterize at 2× and draw at 1× — crisp glyphs on HighDPI displays.
  let path = getAppDir() / "assets" / name
  result = loadFont(path, size * 2, fontCodepoints())
  setTextureFilter(result.texture, TextureFilter.Bilinear)

proc loadFonts() =
  fTitle   = loadCrisp("Inter-SemiBold.ttf", 22)
  fUI      = loadCrisp("Inter-Regular.ttf", 15)
  fUIMed   = loadCrisp("Inter-Medium.ttf", 15)
  fMono    = loadCrisp("JetBrainsMono-Regular.ttf", 13)
  fMonoMed = loadCrisp("JetBrainsMono-Medium.ttf", 13)

proc text(f: Font, s: string, x, y, size: float32, col: Color) =
  drawText(f, s, Vector2(x: x.round, y: y.round), size, 0, col)

proc textW(f: Font, s: string, size: float32): float32 =
  measureText(f, s, size, 0).x

proc textVC(f: Font, s: string, r: Rectangle, size: float32, col: Color) =
  ## Vertically centered in r, left aligned.
  text(f, s, r.x, r.y + (r.height - size) / 2 - 1, size, col)

proc fitText(f: Font, s: string, size, maxW: float32): string =
  ## Truncate with an ellipsis to fit maxW. Estimates a cut point first so
  ## we measure only a handful of times per string.
  if textW(f, s, size) <= maxW: return s
  let avg = textW(f, s, size) / s.len.float32
  var n = min(s.len, max(1, int(maxW / avg)))
  while n > 1 and textW(f, s[0 ..< n] & "…", size) > maxW: dec n
  s[0 ..< n] & "…"

proc roundedRect(r: Rectangle, rad: float32, col: Color) =
  let m = min(r.width, r.height)
  drawRectangleRounded(r, min(1.0'f32, rad / (m / 2)), 8, col)

proc card(r: Rectangle) =
  roundedRect(r, 10, cHair)
  roundedRect(r.pad(1), 9, cWhite)

# ── Immediate-mode UI context & widgets ──────────────────────────────────────

type
  FieldId = enum fNone, fRoot, fDest
  Ui = object
    mouse: Vector2
    pressed, down: bool
    focus: FieldId
    cursor: MouseCursor

proc hot(ui: var Ui, r: Rectangle): bool =
  result = checkCollisionPointRec(ui.mouse, r)
  if result: ui.cursor = MouseCursor.PointingHand

proc button(ui: var Ui, r: Rectangle, label: string,
            primary = false, enabled = true): bool =
  let hover = enabled and ui.hot(r)
  if primary:
    let fill = if not enabled: cDisabled
               elif hover: cAccentHov else: cAccent
    roundedRect(r, 8, fill)
    let col = if enabled: cWhite else: cFaint
    text(fUIMed, label, r.x + (r.width - textW(fUIMed, label, 14)) / 2,
         r.y + (r.height - 14) / 2 - 1, 14, col)
  else:
    roundedRect(r, 8, if hover: cMuted else: cHair)
    roundedRect(r.pad(1), 7, if hover: cRowHov else: cWhite)
    text(fUIMed, label, r.x + (r.width - textW(fUIMed, label, 13)) / 2,
         r.y + (r.height - 13) / 2 - 1, 13, cInk)
  result = hover and ui.pressed

proc linkButton(ui: var Ui, x, y: float32, label: string): bool =
  let w = textW(fUIMed, label, 12.5)
  let r = rc(x, y - 4, w, 20)
  let hover = ui.hot(r)
  text(fUIMed, label, x, y, 12.5, if hover: cAccent else: cMuted)
  result = hover and ui.pressed

proc checkbox(ui: var Ui, r: Rectangle, on: var bool): bool =
  let hover = ui.hot(r)
  if on:
    roundedRect(r, 5, if hover: cAccentHov else: cAccent)
    text(fUIMed, "✓", r.x + (r.width - textW(fUIMed, "✓", 12)) / 2,
         r.y + (r.height - 12) / 2 - 1, 12, cWhite)
  else:
    roundedRect(r, 5, if hover: cMuted else: cHair)
    roundedRect(r.pad(1), 4, cWhite)
  if hover and ui.pressed:
    on = not on
    result = true

proc textField(ui: var Ui, r: Rectangle, id: FieldId, s: var string,
               placeholder: string): bool =
  ## Returns true when Enter is pressed while this field has focus.
  let hover = checkCollisionPointRec(ui.mouse, r)
  if hover: ui.cursor = MouseCursor.Ibeam
  if ui.pressed:
    if hover: ui.focus = id
    elif ui.focus == id: ui.focus = fNone
  let focused = ui.focus == id

  if focused:
    while true:
      let ch = getCharPressed()
      if ch <= 0: break
      s.add Rune(ch).toUTF8
    if (isKeyPressed(KeyboardKey.Backspace) or
        isKeyPressedRepeat(KeyboardKey.Backspace)) and s.len > 0:
      let (_, sz) = lastRune(s, s.high)
      s.setLen(s.len - sz)
    if (isKeyDown(KeyboardKey.LeftSuper) or isKeyDown(KeyboardKey.RightSuper)) and
        isKeyPressed(KeyboardKey.V):
      s.add getClipboardText()
    if isKeyPressed(KeyboardKey.Escape): ui.focus = fNone
    result = isKeyPressed(KeyboardKey.Enter)

  roundedRect(r, 8, if focused: cAccent elif hover: cMuted else: cHair)
  roundedRect(r.pad(1), 7, cWhite)
  let inner = r.padXY(12, 0)
  beginScissorMode(inner.x.int32, inner.y.int32,
                   inner.width.int32, inner.height.int32)
  if s.len == 0 and not focused:
    textVC(fUI, placeholder, inner, 14, cFaint)
  else:
    let tw = textW(fMono, s, 13)
    let tx = if tw > inner.width - 8: inner.x + inner.width - 8 - tw
             else: inner.x
    text(fMono, s, tx, inner.y + (inner.height - 13) / 2 - 1, 13, cInk)
    if focused and (raylib.getTime() * 2).int mod 2 == 0:
      drawRectangle(rc(tx + tw + 2, inner.y + (inner.height - 18) / 2, 1.5, 18),
                    cAccent)
  endScissorMode()

proc scrollArea(ui: var Ui, view: Rectangle, contentH: float32,
                scroll: var float32) =
  if checkCollisionPointRec(ui.mouse, view):
    scroll -= getMouseWheelMove() * 44
  scroll = clamp(scroll, 0, max(0'f32, contentH - view.height))
  if contentH > view.height:
    let sbH = max(28'f32, view.height * view.height / contentH)
    let sbY = view.y + (view.height - sbH) * (scroll / (contentH - view.height))
    roundedRect(rc(view.x + view.width - 5, sbY, 3, sbH), 2, cHair)

# ── Domain: finding & parsing .env files ─────────────────────────────────────

type
  EnvEntry = object
    key, val: string
  EnvFile = object
    path: string
    entries: seq[EnvEntry]
    selected: bool

const
  MaxDepth = 12
  MaxDirs = 200_000
  DirsPerFrame = 250
  SkipDirs = toHashSet([
    "node_modules", "Library", "Applications", "Pictures", "Music", "Movies",
    "venv", "__pycache__", "dist", "build", "target", "vendor", "Pods",
    "DerivedData", "site-packages", "bower_components", "out"])

# iCloud safety: a file/dir whose contents live only in iCloud carries the
# macOS SF_DATALESS st_flag. Enumerating (readdir) or reading (open) such a
# node BLOCKS the calling thread while the File Provider fetches it from the
# server — seconds to forever. Because the whole app runs on raylib's single
# main thread, one such call freezes the UI and kills the Stop button. We
# therefore lstat each node first (cheap, never blocks) and skip dataless ones.
const SF_DATALESS = 0x40000000'u32

{.emit: """
#include <sys/stat.h>
static unsigned int et_stflags(const char* p) {
  struct stat st;
  if (lstat(p, &st) != 0) return 0;   /* unreachable node: treat as non-dataless */
  return (unsigned int)st.st_flags;
}
""".}

proc et_stflags(p: cstring): uint32 {.importc, nodecl.}

proc isDataless(path: string): bool =
  ## True when `path` is evicted to iCloud. Uses lstat only, so it never
  ## triggers materialization (the thing that would block).
  (et_stflags(path.cstring) and SF_DATALESS) != 0

proc isEnvName(name: string): bool =
  let n = name.toLowerAscii
  for noise in ["example", "sample", "template"]:
    if noise in n: return false
  if n == ".env": return true
  if n.startsWith(".env."):
    return n[5..^1] notin ["dist", "defaults", "schema", "test"]
  n.len > 4 and n.endsWith(".env")

proc parseEnvFile(path: string): seq[EnvEntry] =
  var raw: string
  try: raw = readFile(path)
  except CatchableError: return
  if raw.len > 1_000_000: raw.setLen(1_000_000)  # sanity cap
  for rawLine in raw.splitLines:
    var line = rawLine.strip()
    if line.len == 0 or line[0] == '#': continue
    if line.startsWith("export "): line = line[7..^1].strip()
    let eq = line.find('=')
    if eq <= 0: continue
    let key = line[0 ..< eq].strip()
    if key.len == 0: continue
    var valid = true
    for ch in key:
      if ch notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '.', '-'}:
        valid = false; break
    if valid:
      result.add EnvEntry(key: key, val: line[eq + 1 .. ^1].strip())

# ── App state ────────────────────────────────────────────────────────────────

type
  StatusKind = enum skNone, skInfo, skOk, skErr
  Scanner = object
    active: bool
    stack: seq[(string, int)]
    dirs: int
    skipped: int   # iCloud-only (dataless) dirs/files skipped to avoid blocking
  App = object
    root, dest: string
    files: seq[EnvFile]
    sel: int
    scan: Scanner
    reveal: bool
    listScroll, detailScroll: float32
    status: string
    statusKind: StatusKind

proc homePath(): string = getHomeDir().strip(chars = {'/'}, leading = false)

proc display(path: string): string =
  let home = homePath()
  if path.startsWith(home): "~" & path[home.len .. ^1] else: path

proc selCounts(app: App): (int, int) =
  for f in app.files:
    if f.selected:
      inc result[0]
      result[1] += f.entries.len

proc setStatus(app: var App, kind: StatusKind, msg: string) =
  app.status = msg
  app.statusKind = kind

proc startScan(app: var App) =
  let root = app.root.strip().expandTilde()
  if not dirExists(root):
    app.setStatus(skErr, "Folder not found: " & app.root.strip())
    return
  app.files.setLen 0
  app.sel = -1
  app.listScroll = 0
  app.detailScroll = 0
  app.scan = Scanner(active: true, stack: @[(root, 0)])
  app.setStatus(skInfo, "Scanning…")

proc finishScan(app: var App, capped: bool) =
  app.scan.active = false
  app.files.sort(proc(a, b: EnvFile): int = cmp(a.path, b.path))
  app.sel = if app.files.len > 0: 0 else: -1
  var keys = 0
  for f in app.files: keys += f.entries.len
  let icloud = if app.scan.skipped > 0:
                 &" · {app.scan.skipped} iCloud-only skipped" else: ""
  if app.files.len == 0:
    app.setStatus(skInfo, "No .env files found" & icloud)
  else:
    let note = if capped: " (scan capped)" else: ""
    app.setStatus(skOk,
      &"Found {app.files.len} files · {keys} keys{icloud}{note}")

proc stepScan(app: var App) =
  ## Walk a bounded number of directories per frame so the UI stays live.
  ## Symlinks are deliberately ignored: no cycles, no walking out of root.
  if not app.scan.active: return
  var budget = DirsPerFrame
  while budget > 0:
    if app.scan.stack.len == 0:
      app.finishScan(capped = false)
      return
    if app.scan.dirs >= MaxDirs:
      app.finishScan(capped = true)
      return
    let (dir, depth) = app.scan.stack.pop()
    inc app.scan.dirs
    dec budget
    # Guard 1: never readdir() a directory whose listing lives only in iCloud —
    # that call blocks the main thread until the File Provider fetches it.
    if isDataless(dir):
      inc app.scan.skipped
      continue
    for kind, path in walkDir(dir, checkDir = false):
      let name = path.lastPathPart
      case kind
      of pcDir:
        if depth < MaxDepth and not name.startsWith(".") and
            name notin SkipDirs:
          app.scan.stack.add (path, depth + 1)
      of pcFile:
        if isEnvName(name):
          # Guard 2: same hazard for an evicted file — open()/read() would block.
          if isDataless(path):
            inc app.scan.skipped
            continue
          let entries = parseEnvFile(path)
          app.files.add EnvFile(path: path, entries: entries,
                                selected: entries.len > 0)
      else:
        discard  # never follow symlinks

# ── Export bundle ────────────────────────────────────────────────────────────

proc buildBundle(app: App): string =
  let (nFiles, nKeys) = app.selCounts()
  result = "# env-takeout bundle\n"
  result.add "# created " & now().format("yyyy-MM-dd HH:mm") & "\n"
  result.add &"# {nFiles} files · {nKeys} keys\n"
  result.add "# format: each section starts with '## source: <original path>'\n"
  result.add "# restore: env_takeout --restore <this file>\n"
  for f in app.files:
    if not f.selected: continue
    result.add "\n## source: " & f.path & "\n"
    for e in f.entries:
      result.add e.key & "=" & e.val & "\n"

proc lockDown(path: string) =
  setFilePermissions(path, {fpUserRead, fpUserWrite})  # 0600

proc doExport(app: var App) =
  let (nFiles, _) = app.selCounts()
  if nFiles == 0:
    app.setStatus(skErr, "Nothing selected to export")
    return
  let destRaw = app.dest.strip()
  if destRaw.len == 0:
    app.setStatus(skErr, "Choose a destination path")
    return
  let dest = destRaw.expandTilde().absolutePath()
  try:
    createDir(dest.parentDir)
    writeFile(dest, app.buildBundle())
    dest.lockDown()
    app.setStatus(skOk, "Saved → " & display(dest))
  except CatchableError as e:
    app.setStatus(skErr, "Export failed: " & e.msg)

# ── Restore (CLI, no GUI needed when moving to a new machine) ────────────────

proc runRestore(bundle: string, force: bool): int =
  var src: string
  try: src = readFile(bundle.expandTilde())
  except CatchableError as e:
    stderr.writeLine "cannot read bundle: " & e.msg
    return 1
  var path = ""
  var buf = ""
  proc flush() =
    if path.len == 0: return
    if fileExists(path) and not force:
      echo "skip (exists, use --force): " & path
    else:
      try:
        createDir(path.parentDir)
        writeFile(path, buf)
        path.lockDown()
        echo "restored: " & path
      except CatchableError as e:
        echo "failed:   " & path & " (" & e.msg & ")"
    path = ""
    buf = ""
  for line in src.splitLines:
    if line.startsWith("## source: "):
      flush()
      path = line[11..^1].strip()
    elif path.len > 0 and line.strip().len > 0 and not line.startsWith("#"):
      buf.add line & "\n"
  flush()

# ── Frame: header / scan bar / list / detail / footer ────────────────────────

proc drawStatusChip(ui: var Ui, app: App, r: Rectangle) =
  if app.statusKind == skNone or app.status.len == 0: return
  let (bg, fg) = case app.statusKind
    of skOk: (cOkBg, cOk)
    of skErr: (cErrBg, cErr)
    else: (cAccentBg, cAccent)
  let label = fitText(fUIMed, app.status, 12.5, r.width - 24)
  let w = textW(fUIMed, label, 12.5) + 24
  let chip = rc(r.x + r.width - w, r.y + (r.height - 26) / 2, w, 26)
  roundedRect(chip, 13, bg)
  text(fUIMed, label, chip.x + 12, chip.y + (26 - 12.5) / 2 - 1, 12.5, fg)

proc drawListPanel(ui: var Ui, app: var App, panel: Rectangle) =
  card(panel)
  var inner = panel.pad(1)
  var head = inner.cutTop(46).padXY(16, 0)
  drawRectangle(rc(inner.x, inner.y, inner.width, 1), cHairSoft)

  text(fTitle, "Sources", head.x, head.y + 15, 15, cInk)
  let countLbl = if app.scan.active: &"{app.files.len} so far"
                 else: $app.files.len
  text(fUI, countLbl, head.x + textW(fTitle, "Sources", 15) + 10,
       head.y + 18, 12.5, cMuted)
  if app.files.len > 0:
    if ui.linkButton(head.x + head.width - 84, head.y + 17, "All"):
      for f in app.files.mitems: f.selected = true
    if ui.linkButton(head.x + head.width - 44, head.y + 17, "None"):
      for f in app.files.mitems: f.selected = false

  let view = inner.padXY(6, 6)
  if app.files.len == 0:
    let msg = if app.scan.active: "Looking for .env files…"
              else: "No scan yet.\nPoint at a folder above and hit Scan."
    var y = view.y + 28
    for line in msg.splitLines:
      text(fUI, line, view.x + 12, y, 13.5, cMuted)
      y += 22
    return

  const rowH = 56'f32
  let contentH = app.files.len.float32 * rowH
  ui.scrollArea(view, contentH, app.listScroll)
  beginScissorMode(view.x.int32, view.y.int32,
                   view.width.int32, view.height.int32)
  for i in 0 ..< app.files.len:
    let y = view.y + i.float32 * rowH - app.listScroll
    if y + rowH < view.y or y > view.y + view.height: continue
    let row = rc(view.x, y, view.width - 10, rowH)
    let cbRect = rc(row.x + 14, row.y + (rowH - 18) / 2, 18, 18)
    let overCb = checkCollisionPointRec(ui.mouse, cbRect)
    let hover = checkCollisionPointRec(ui.mouse, row)

    if i == app.sel: roundedRect(row, 8, cRowSel)
    elif hover: roundedRect(row, 8, cRowHov)
    if hover and not overCb: ui.cursor = MouseCursor.PointingHand
    if hover and ui.pressed and not overCb:
      app.sel = i
      app.detailScroll = 0

    discard ui.checkbox(cbRect, app.files[i].selected)
    let tx = row.x + 44
    let keysLbl = $app.files[i].entries.len & (
      if app.files[i].entries.len == 1: " key" else: " keys")
    let keysW = textW(fMono, keysLbl, 11.5)
    text(fUIMed, fitText(fUIMed, app.files[i].path.lastPathPart, 14,
         row.width - 44 - keysW - 28), tx, row.y + 11, 14, cInk)
    text(fMono, keysLbl, row.x + row.width - keysW - 14, row.y + 13, 11.5, cMuted)
    text(fMono, fitText(fMono, display(app.files[i].path.parentDir), 11.5,
         row.width - 44 - 14), tx, row.y + 32, 11.5, cMuted)
    if i < app.files.len - 1:
      drawRectangle(rc(row.x + 44, y + rowH - 0.5, row.width - 56, 1), cHairSoft)
  endScissorMode()

proc drawDetailPanel(ui: var Ui, app: var App, panel: Rectangle) =
  card(panel)
  var inner = panel.pad(1)
  var head = inner.cutTop(46).padXY(16, 0)
  drawRectangle(rc(inner.x, inner.y, inner.width, 1), cHairSoft)

  if app.sel < 0 or app.sel >= app.files.len:
    textVC(fUIMed, "Keys", head, 15, cInk)
    text(fUI, "Select a file on the left to inspect its keys.",
         inner.x + 22, inner.y + 28, 13.5, cMuted)
    return

  let revealLbl = if app.reveal: "Hide values" else: "Show values"
  let btn = head.cutRight(108)
  if ui.button(rc(btn.x + 8, btn.y + 8, 100, 30), revealLbl):
    app.reveal = not app.reveal
  textVC(fMono, fitText(fMono, display(app.files[app.sel].path), 12.5,
         head.width - 12), head, 12.5, cInk)

  let view = inner.padXY(6, 6)
  let entries = app.files[app.sel].entries
  if entries.len == 0:
    text(fUI, "No keys in this file (comments only).",
         view.x + 16, view.y + 22, 13.5, cMuted)
    return

  const rowH = 34'f32
  let contentH = entries.len.float32 * rowH
  ui.scrollArea(view, contentH, app.detailScroll)
  let keyColW = min(view.width * 0.42'f32, 280'f32)
  beginScissorMode(view.x.int32, view.y.int32,
                   view.width.int32, view.height.int32)
  for i in 0 ..< entries.len:
    let y = view.y + i.float32 * rowH - app.detailScroll
    if y + rowH < view.y or y > view.y + view.height: continue
    let row = rc(view.x, y, view.width - 10, rowH)
    let hover = checkCollisionPointRec(ui.mouse, row)
    if hover:
      roundedRect(row, 6, cRowHov)
      ui.cursor = MouseCursor.PointingHand
    if hover and ui.pressed:
      # Power-user shortcut: click a row to copy KEY=value.
      setClipboardText(entries[i].key & "=" & entries[i].val)
      app.setStatus(skOk, "Copied " & entries[i].key)
    text(fMonoMed, fitText(fMonoMed, entries[i].key, 13, keyColW - 24),
         row.x + 14, row.y + (rowH - 13) / 2 - 1, 13, cInk)
    let shown = if app.reveal: entries[i].val
                else: "•".repeat(clamp(entries[i].val.len, 4, 22))
    text(fMono, fitText(fMono, shown, 13, row.width - keyColW - 26),
         row.x + keyColW, row.y + (rowH - 13) / 2 - 1, 13,
         if app.reveal: cMuted else: cFaint)
    if i < entries.len - 1:
      drawRectangle(rc(row.x + 14, y + rowH - 0.5, row.width - 28, 1), cHairSoft)
  endScissorMode()

proc frame(ui: var Ui, app: var App) =
  app.stepScan()
  ui.mouse = getMousePosition()
  ui.pressed = isMouseButtonPressed(MouseButton.Left)
  ui.down = isMouseButtonDown(MouseButton.Left)
  ui.cursor = MouseCursor.Default

  beginDrawing()
  clearBackground(cBg)
  var root = rc(0, 0, getScreenWidth().float32, getScreenHeight().float32)

  # Header — identity left, live status right.
  var header = root.cutTop(82).padXY(28, 0)
  text(fTitle, "Env Takeout", header.x, header.y + 20, 22, cInk)
  text(fUI, "Collect your scattered .env keys into one portable bundle.",
       header.x, header.y + 51, 13.5, cMuted)
  ui.drawStatusChip(app, rc(header.x + 360, header.y, header.width - 360,
                            header.height))

  # Scan bar — folder field owns the flexible space, button takes what it needs.
  var scanRow = root.cutTop(58).padXY(28, 0)
  let scanBtn = scanRow.cutRight(112)
  discard scanRow.cutRight(12)
  let fieldR = rc(scanRow.x, scanRow.y + 9, scanRow.width, 40)
  let submitted = ui.textField(fieldR, fRoot, app.root,
                               "Folder to scan — e.g. ~/dev")
  let scanLbl = if app.scan.active: "Stop" else: "Scan"
  if ui.button(rc(scanBtn.x, scanBtn.y + 9, scanBtn.width, 40), scanLbl,
               primary = true) or submitted:
    if app.scan.active: app.finishScan(capped = false)
    else: app.startScan()
  if app.scan.active:
    app.setStatus(skInfo, &"Scanning… {insertSep($app.scan.dirs, ',')} folders")
    let sweepW = 180'f32
    let sx = (raylib.getTime() * 380).float32.floorMod(root.width + sweepW) - sweepW
    drawRectangle(rc(sx, scanRow.y + 56, sweepW, 2), cAccent)

  # Footer — selection summary, destination field, export.
  var footer = root.cutBottom(76)
  drawRectangle(rc(footer.x, footer.y, footer.width, 1), cHair)
  footer = footer.padXY(28, 0)
  let (nFiles, nKeys) = app.selCounts()
  let summary = footer.cutLeft(300)
  text(fUIMed, &"{nFiles} of {app.files.len} files · {nKeys} keys selected",
       summary.x, summary.y + 18, 14, cInk)
  text(fUI, "Local only — bundle is written chmod 600.",
       summary.x, summary.y + 42, 12, cMuted)
  let exportBtn = footer.cutRight(150)
  discard footer.cutRight(12)
  if ui.textField(rc(footer.x, footer.y + 18, footer.width, 40), fDest,
                  app.dest, "Destination, e.g. ~/Desktop/keys.env"):
    app.doExport()
  if ui.button(rc(exportBtn.x, exportBtn.y + 18, exportBtn.width, 40),
               "Export bundle", primary = true,
               enabled = nFiles > 0 and not app.scan.active):
    app.doExport()

  # Body — list owns 42% of the width, detail takes the rest.
  var body = root.padXY(28, 16)
  let listPanel = body.cutLeft(max(340'f32, body.width * 0.42'f32))
  discard body.cutLeft(18)
  ui.drawListPanel(app, listPanel)
  ui.drawDetailPanel(app, body)

  setMouseCursor(ui.cursor)
  endDrawing()

# ── Demo data (used by --shot --demo for visual verification) ────────────────

proc loadDemo(app: var App) =
  let home = homePath()
  proc f(rel: string, kv: openArray[(string, string)]): EnvFile =
    result.path = home / rel
    result.selected = true
    for (k, v) in kv: result.entries.add EnvEntry(key: k, val: v)
  app.files = @[
    f("dev/acme-web/.env", {
      "DATABASE_URL": "postgres://acme:s3cr3t@localhost:5432/acme",
      "NEXTAUTH_SECRET": "Kq83hF92mNxP4vT7wZ1cY6bA5dE0gJ2u",
      "STRIPE_SECRET_KEY": "sk_live_51HxT2mKj9qLpW3nR8vC4yB6z",
      "STRIPE_WEBHOOK_SECRET": "whsec_8fK2mP9xT4vW7zC1yB5nQ3jL",
      "REDIS_URL": "redis://localhost:6379/0",
      "S3_ACCESS_KEY_ID": "AKIAIOSFODNN7EXAMPLE",
      "S3_SECRET_ACCESS_KEY": "wJalrXUtnFEMI/K7MDENG/bPxRfiCY",
      "SENTRY_DSN": "https://abc123@o4505.ingest.sentry.io/450"}),
    f("dev/acme-web/.env.local", {
      "NEXT_PUBLIC_API_URL": "http://localhost:3000/api",
      "OPENAI_API_KEY": "sk-proj-Xk29fJm3nQ8pW5vT7zC4yB6a",
      "ANTHROPIC_API_KEY": "sk-ant-api03-9fK2mP4xT7vW"}),
    f("dev/billing-service/.env", {
      "PORT": "8080",
      "JWT_SECRET": "u8Hq3kF9mZx2PvT5wY7cB4nA6dE1gJ0s",
      "POSTGRES_PASSWORD": "hunter2-but-longer",
      "SMTP_PASSWORD": "app-specific-password-here"}),
    f("dev/scraper/prod.env", {
      "PROXY_URL": "http://user:pass@proxy.example.com:8080",
      "API_TOKEN": "tok_9f8e7d6c5b4a3210"}),
    f("work/infra/terraform/.env", {
      "AWS_ACCESS_KEY_ID": "AKIA2E4XAMPLE9KEY",
      "AWS_SECRET_ACCESS_KEY": "9fJ3kQ8mZx2PvT5wY7cB4nA6dE1g",
      "TF_VAR_db_password": "correct-horse-battery"}),
  ]
  app.sel = 0
  app.setStatus(skOk, "Found 5 files · 20 keys")

# ── Entry point ──────────────────────────────────────────────────────────────

proc runHeadlessExport(rootDir, dest: string): int =
  ## `env_takeout --export <dir> [--to <bundle>]` — same engine, no window.
  var app = App(sel: -1, root: rootDir, dest: dest)
  app.startScan()
  if not app.scan.active:
    stderr.writeLine app.status
    return 1
  while app.scan.active:
    app.stepScan()
  echo app.status
  app.doExport()
  echo app.status
  if app.statusKind == skErr: 1 else: 0

proc runGui(shotPath: string, demo: bool) =
  if shotPath.len > 0:
    # HighDPI framebuffer capture is unreliable on macOS; plain DPI for shots.
    setConfigFlags(flags(WindowResizable, Msaa4xHint, VsyncHint))
  else:
    setConfigFlags(flags(WindowResizable, WindowHighdpi, Msaa4xHint, VsyncHint))
  initWindow(1120, 700, "Env Takeout")
  setWindowMinSize(920, 560)
  setExitKey(KeyboardKey.Null)  # Esc blurs fields instead of quitting
  setTargetFPS(120)
  loadFonts()

  var app = App(sel: -1, root: "~",
                dest: "~/Desktop/env-takeout-" &
                      now().format("yyyy-MM-dd") & ".env")
  app.setStatus(skNone, "")
  if demo: app.loadDemo()

  var ui = Ui()  # lives across frames so field focus persists
  var frames = 0
  while not windowShouldClose():
    frame(ui, app)
    if shotPath.len > 0:
      inc frames
      if frames >= 10:
        takeScreenshot(shotPath)
        break
  closeWindow()

proc main() =
  var shotPath = ""
  var demo = false
  var restorePath = ""
  var force = false
  var exportRoot = ""
  var exportTo = "~/Desktop/env-takeout-" & now().format("yyyy-MM-dd") & ".env"
  let params = commandLineParams()
  var i = 0
  while i < params.len:
    case params[i]
    of "--shot":
      inc i
      shotPath = if i < params.len: params[i] else: "shot.png"
    of "--demo": demo = true
    of "--restore":
      inc i
      restorePath = if i < params.len: params[i] else: ""
    of "--force": force = true
    of "--export":
      inc i
      exportRoot = if i < params.len: params[i] else: ""
    of "--to":
      inc i
      exportTo = if i < params.len: params[i] else: exportTo
    else: discard
    inc i
  if restorePath.len > 0:
    quit(runRestore(restorePath, force))
  if exportRoot.len > 0:
    quit(runHeadlessExport(exportRoot, exportTo))
  runGui(shotPath, demo)

main()
