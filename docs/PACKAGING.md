# Packaging, versioning, tests and CI

How a playable Linux build is made, what is in it, how the version gets into
the game, how to run every test suite, and what CI does.

## 1. Packaged build

```sh
scripts/build.sh release                 # the release GDExtension (once, and after native/ changes)
scripts/package.sh --check               # says what is missing, prints the command to get it
scripts/package.sh                       # distributable build
scripts/package.sh --with-user-assets    # PRIVATE build with your local models and map data
```

Output, with `NAME = ebike-sim-<version>-<commit>-linux-x86_64[-private]`:

| Path | What |
|---|---|
| `build/dist/NAME/ebike-sim.x86_64` | Godot release export template (the engine, 76 MB) |
| `build/dist/NAME/ebike-sim.pck` | scripts, scenes, shaders, committed assets, `build_info.json` |
| `build/dist/NAME/libebike.linux.template_release.x86_64.so` | the GDExtension (physics core) |
| `build/dist/NAME/ebike-sim.sh` | launcher |
| `build/dist/NAME/install-desktop.sh`, `ebike-sim.png`, `ebike-sim.svg` | menu entry / shortcut installer and the icon |
| `build/dist/NAME/licenses/` | engine and third-party licence texts, `ATTRIBUTION.md` |
| `build/dist/NAME/README.txt`, `VERSION` | |
| `build/dist/NAME.tar.zst` | the folder, compressed (`--no-archive` skips it) |

`build/` is git-ignored. The project folder is never modified: `game/` is
copied to `build/package/stage`, the client preset
(`scripts/export_presets.client.cfg`, no secrets, nothing signed or
encrypted) is placed there as `export_presets.cfg`, and the export runs on
the copy with a private `XDG_DATA_HOME`, so the editor does not touch your
saves or settings. The dedicated-server presets in
`deploy/export_presets.server.cfg` are independent of this.

`package.sh` prints the elapsed time with every step and removes
`build/dist/NAME.tmp` when it fails. On the mini PC the distributable build
takes about 20 s (76 MB folder, 32 MB archive) and the private one about 40 s
(1.5 GB folder, 1.2 GB archive).

Left out of the pack on purpose: `tests/`, top-level `tools/`, `audio/tools/`,
the staged `export_presets.cfg` (it holds build-machine paths) and
`assets/models/manifest_user_models.json`. `scripts/test_packaging.sh` reads the
pack directory and fails when any of them, or a path of the build machine,
is in it.

A release build ignores `-s script.gd` and refuses a scene path on the command
line. To run a scripted scene inside a packaged build (this is how
`test_packaging.sh` rides in it), copy the package, put an `override.cfg` with
`run/main_scene="res://…"` and the loose `.gd` / `.tscn` files next to the
binary: `res://` falls back to plain files, so the unmodified pack, engine and
extension run it.

### Two flavours

* **Default (distributable).** Only files that are, or could be, committed go
  in: the staging copy is made from `git ls-files --cached --others
  --exclude-standard`. No user models, no downloaded map data, no fetched
  textures. The game runs on its procedural fallbacks (procedural bikes, cars,
  pedestrians and audio; the testbed instead of maps whose data is missing).
  About 80 MB as a folder.
* **`--with-user-assets` (private).** Additionally copies everything under
  `game/assets/` and `game/addons/` as it is on this machine (links are
  followed). Those files include third-party models whose licences have not
  been recorded and which show real makers' badges (`docs/USER_MODELS.md`), so
  the build is named `-private`, reports `private` in its version text and
  carries `PRIVATE_BUILD_DO_NOT_SHARE.txt`. Folders marked `.gdignore` (raw
  height and surface tiles, chunk sidecars) cannot go into the pack; they are
  copied loose to `NAME/assets/...`, where `res://` finds them because the
  launcher starts the game from its own folder. About 1.5 GB as a folder. It is for the owner's machine
  only: do not upload it or hand it on.

### Export templates

`package.sh` needs the Linux release template of the same Godot version as
the editor binary. It looks in `$EBIKE_TEMPLATES_DIR`,
`~/.local/share/godot/export_templates/<version>/` and
`assets_cache/export_templates/<version>/`. When it is missing the script
stops and prints the command:

```sh
scripts/fetch_export_templates.sh            # into ~/.local/share/godot/export_templates/4.8.stable/
scripts/fetch_export_templates.sh --local    # into assets_cache/ (git-ignored), nothing outside the project
```

That downloads the official 1.3 GB `.tpz` from the engine's GitHub release,
compares its SHA-512 with the release's `SHA512-SUMS.txt`, keeps the two
Linux x86_64 templates (150 MB) and deletes the archive. No sudo.

### Start scene and launcher

Official release templates refuse a scene path on the command line. The scene
the build starts with is therefore fixed at packaging time, in the *staged*
`project.godot`: the project's main scene, unless that is still the physics
testbed, in which case `res://maps/map_launcher.tscn`. `--scene=res://...`
overrides it.

```sh
./ebike-sim.sh                                  # default map
./ebike-sim.sh --map=oran_park --env=dusk       # arguments go to the game
./ebike-sim.sh --headless --quit-after 600 -- --map=testbed   # before "--": engine, after: game
```

### Menu entry and desktop shortcut

```sh
build/dist/NAME/install-desktop.sh              # ~/.local/share/applications/ebike-sim.desktop + icon
build/dist/NAME/install-desktop.sh --desktop    # also "E-Bike Sim.desktop" on the desktop
build/dist/NAME/install-desktop.sh --uninstall
```

The entry points at the folder it was run from. The icon is drawn by
`scripts/gen_icon.py` (pure Python, shapes only: no fonts, logos or marks).

`scripts/desktop-shortcut.sh final` is the "one final shortcut, test builds
removed" command. Without a commit argument it takes the newest `*-private`
package under `build/dist/` (the newest of any flavour, with a note, when there
is no private one; half-written `*.tmp` folders are never used), copies it to
`~/Games/ebike-sim/.final.incoming`, swaps it in as `~/Games/ebike-sim/final`
once the copy is complete, writes exactly one `~/Desktop/E-Bike Sim.desktop`
pointing at its launcher and removes the test entries
(`E-Bike Sim (Test N - …).desktop`, `~/Games/ebike-sim/test-*`). It warns when
the package is not from the current commit. `final --package=DIR` names the
package; with a commit argument, or when no package exists, it makes a frozen
checkout as before. A menu entry left by an earlier `install-desktop.sh` is
re-pointed at the final copy; none is created if there was none. Entries are
written with mode 0755 (Plasma starts them without asking), carry
`StartupWMClass=E-Bike Sim` and pass `desktop-file-validate`.

Both scripts are tested against a throw-away HOME, never the real one:

```sh
scripts/test_desktop_shortcut.sh                 # stub packages only (CI): 142 checks
scripts/test_desktop_shortcut.sh --real          # also copies the newest real package and starts it from the entry's Exec=
scripts/test_desktop_shortcut.sh --package DIR [--tmp DIR] [--keep]
scripts/test_packaging.sh                        # every package under build/dist: contents, VERSION, BuildInfo,
                                                 # headless start of menu and maps, a scripted ride; SKIP without a package
```

`test_packaging.sh` fails when a package is older than
`scripts/install-desktop.sh`: rebuild the package.

## 2. Version stamp

`package.sh` writes `res://build_info.json` into the pack:

```json
{"version": "0.3.0", "commit": "af475dc", "dirty": false, "date": "2026-12-23T05:57:20Z", "flavour": "release"}
```

`version` is `application/config/version` from `project.godot`; `commit` and
`dirty` come from git at packaging time; `flavour` is `release` or `private`.

For menus (`game/core/build_info.gd`, class `BuildInfo`, static, no autoload):

```gdscript
BuildInfo.version_string()   # "0.3.0 (af475dc)"; "0.3.0 (af475dc+)" from a modified tree;
                             # "0.3.0 (af475dc, dev)" when run from the project folder;
                             # "0.3.0 (af475dc, private)" for a --with-user-assets build
BuildInfo.about_text()       # several lines: name + version, build date, engine, credits pointer
BuildInfo.info()             # {version, commit, dirty, date, flavour, packaged, engine}
```

A run from the project folder has no stamp: the commit is read from
`../.git` (no git process), the flavour is `dev`.

## 3. Tests

```sh
scripts/test_all.sh                 # every suite, in parallel, summary table
scripts/test_all.sh --ci            # what CI runs
scripts/test_all.sh --list          # the plan, and test files nobody registered
scripts/test_all.sh --only=garage   # by name;  --tag=core / --skip-tag=net by tag
scripts/test_headless.sh            # the quick "core" set, serial, logs printed
```

Suites live in `scripts/tests.manifest`, one line each:
`name | tags | pass regex | command`. A suite passes when the command exits
0, prints no engine `ERROR:` / `SCRIPT ERROR:` line and prints its pass
marker. Every suite runs with its own `XDG_DATA_HOME`, so parallel runs
cannot collide on `user://` and the player's save is never touched. Logs:
`build/test_logs/<suite>.log`; the tail of every failing log is printed after
the table.

End-to-end and soak runs (all with their own save folder and, when rendered,
a private `kwin_wayland --virtual` compositor: no window on the desktop):

```sh
game/tests/e2e_play.sh tokyo kbm realistic             # a whole scripted play session through real input events,
game/tests/e2e_play.sh oran_park pad arcade --veteran  #   then a relaunch that checks the save; screenshots + report in build/e2e/
game/tests/e2e_lan.sh 3                                # dedicated server + 3 real clients on loopback
game/tests/soak_test.sh --ci                           # 2 min, asset-free (manifest: "soak short")
game/tests/soak_test.sh all [--gpu]                    # 20 min rides per map, 10 map switches, 10 menu <-> ride loops
scripts/record_demo.sh                                 # the 30 s demo video, build/demo/ebike_demo.mp4
```

What they found is in [KNOWN_ISSUES.md](KNOWN_ISSUES.md).

### The player's desktop, saves and controller

Every script that starts the game, the engine or a `kwin_wayland --virtual`
compositor sources `scripts/lib/safe_env.sh` first. It

- exports `EBIKE_NO_HAPTICS=1` (no rumble on a connected controller);
- points `XDG_DATA_HOME`, `XDG_CONFIG_HOME` and `XDG_CACHE_HOME` at an
  absolute private folder (`build/private_home/<script>.<pid>`, removed at
  exit; `EBIKE_KEEP_HOME=1` keeps it), so `user://` is never
  `~/.local/share/godot/app_userdata/E-Bike Sim/`. Scripts that keep their
  own folder use `ebike_use_home <dir>` or, per process, `ebike_run_in_home
  <dir> <command>`; both make the path absolute (the game resolves a relative
  one against its own folder);
- starts the compositor only through `ebike_start_kwin <tag> <WxH> [log]`,
  with a config folder of its own: KWin saves the virtual screen's layout to
  `kwinoutputconfig.json`, and with the real `~/.config` that rewrites the
  desktop's file.

`scripts/test_all.sh` gives each suite its own folder the same way.
`scripts/check_safe_env.py` (part of `scripts/lint.sh`, and the `script
safety` suite) fails when a shell script starts the compositor itself, runs
the engine or a build without the helper, assigns an `XDG_*_HOME` folder by
hand, sets an EXIT trap that skips `ebike_safe_cleanup`, or turns
`EBIKE_NO_HAPTICS` off. Its allowlist names the exceptions with the reason:
the player-facing launchers (`desktop-shortcut.sh`, `install-desktop.sh`,
`user-todo.sh`: they must use the real folders), `deploy/` (the dedicated
server), and two runners with their own handling.

### Recording the demo video

`scripts/record_demo.sh [output.mp4]` writes `build/demo/ebike_demo.mp4`:
1920x1080, 60 fps, exactly 1800 frames, H.264, no audio. It needs `ffmpeg`,
`ffprobe`, `kwin_wayland` and a GPU (no monitor); nothing appears on the
desktop. `--selftest` records three calibration frames and checks the frame
arithmetic; `--help` prints the header.

| Variable | Default | Meaning |
| --- | --- | --- |
| `GODOT` | `tools/godot` | engine binary |
| `GAME_DIR` | `<repo>/game` | project to record (a staged copy works) |
| `RES` | `1920x1080` | size of the virtual screen and of the video |
| `QUALITY` | `high` | graphics preset: `low`, `minipc`, `balanced`, `high` |
| `CRF` | `20` | H.264 quality of the final encode (lower = larger file) |
| `WORK` | `build/demo/work.<pid>` | scratch folder: stage movies, logs, the run's saves and private XDG folders |
| `KEEP_WORK` | `0` | `1` keeps `WORK` after the run |
| `STAGE_TIMEOUT` | `900` | seconds allowed per stage (menu, tokyo, oran, park, pursuit) |
| `ONLY` | all stages | e.g. `ONLY="tokyo pursuit"`: record just these stages into `WORK` and stop, without joining (for tuning shots; implies `KEEP_WORK=1`) |
| `NO_MAPS` | `0` | `1` records the stunt-park version that a clone without `game/assets` gets |

Maps that are not installed are replaced by stunt-park shots of the same
length automatically.

Tags that matter: `python` (needs numpy and friends: its own CI job), `assets` (needs git-ignored models or map data), `gpu`
(needs a display), `perf` (asserts on wall-clock time: run alone after the
rest), `alone` (real-time multi-process runs that misbehave on a loaded
machine: also run alone, but not skipped in CI), `netns` (unprivileged user namespaces), `native` (needs a CMake build
tree). `--ci` skips `assets`, `gpu`, `perf` and `netns` and lists each skipped
suite with the reason. Tests that can use local assets but do not need them
print `SKIP: <reason>` for the parts they leave out; the table shows that in
the NOTE column.

**Adding a test:** put it under `game/tests/`, print a clear `...: PASS`
marker, exit non-zero on failure, make it pass in a fresh clone (or tag it
`assets`), and add a manifest line. `scripts/test_all.sh --list` names test
files that no line mentions.

## 4. CI

`.github/workflows/ci.yml`, on every push and pull request. Each step is a
call into `scripts/ci.sh`, so the same commands run on any machine.

| Job | Command | What |
|---|---|---|
| Lint | `scripts/ci.sh lint` | shellcheck (`scripts/lint.sh`: no warnings in `scripts/`, no errors elsewhere), workflow rules (`scripts/check_workflows.py`; actionlint too when installed) |
| Python unit tests | `scripts/ci.sh python` | `python3 -m unittest discover -s scripts/assets/tests` (numpy, Pillow, shapely >= 2.1 and pyproj from `scripts/assets/requirements-ci.txt` in a venv; Ubuntu's own shapely is too old) |
| Native core | `scripts/ci.sh native` | CMake build of the core and feedback libraries without the extension, `ctest` |
| GDExtension + headless suites | `scripts/ci.sh godot`, `extension`, `tests` | official Godot binary (SHA-512 checked by `deploy/fetch-godot.sh`), debug extension against godot-cpp 10.0.1-stable (objects cached with ccache), project import, `scripts/test_all.sh --ci --skip-tag=lint --skip-tag=native --skip-tag=python` (those three have their own jobs; this job installs no Python packages) |

Properties: `permissions: contents: read`, no secrets, no deploy or upload
steps, actions pinned to commit SHAs, checkout without persisted credentials,
superseded runs cancelled.

Skipped in CI, by design: suites tagged `assets` / `gpu` / `perf` / `netns`
(printed by the run), every screenshot tool (`*_shots`), the packaged build
(needs the 1.3 GB templates; `packaged build` skips itself when `build/dist`
is empty) and anything on the dedicated-server deploy path. `desktop shortcut`
(stub packages) and `soak short` do run in CI.

Reproduce a CI run in a clean copy without git-ignored files:

```sh
scripts/ci.sh local /tmp/ebike-ci     # copies tracked + new files only, then lint, python, native, godot, extension, tests
```

GitHub Actions itself cannot be run locally; `ci.yml` was checked with
actionlint and the repository's own rules, and the commands were run in such
a clean copy.
