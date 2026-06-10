# Env Takeout

Find every `.env` on your machine. Pack the keys into one bundle. Restore them anywhere.

![screenshot](screenshot.png)

## Build

```sh
nimble install naylib
nim c -d:release env_takeout.nim
```

Needs Nim 2.x. Fonts ship in `assets/`.

## Use

```sh
./env_takeout
```

1. **Scan** — type a folder (`~`, `~/dev`), hit Scan. Stop anytime.
2. **Pick** — check the files you want. Click a file to see its keys. Click a key to copy `KEY=value`.
3. **Export** — one bundle file, grouped by source path, `chmod 600`.

## Move machines

```sh
./env_takeout --restore env-takeout-2026-06-10.env   # puts every file back
./env_takeout --restore bundle.env --force            # overwrite existing
```

## Script it

```sh
./env_takeout --export ~/dev --to keys.env
```

## Trust

- Local only — no network code exists.
- Values masked until you ask.
- Everything written `chmod 600`.
- Symlinks never followed; `node_modules`, build dirs, `*.example` ignored.
- The bundle is plaintext. Treat it like a key. Delete after restoring.
