# neokitty

Kitty graphics protocol support for Neovim terminal buffers.

Neovim's builtin terminal emulator (libvterm) has no graphics support: programs
like `viu`, `chafa`, `timg`, `kitten icat`, `yazi` or the OpenCode TUI fall back
to UTF-8/half-blocks when they run inside `:terminal`, even when the host
terminal (Ghostty, kitty, WezTerm…) supports images.

> Neovim is working on this natively: the image API (`vim.ui.img`) landed for
> 0.13 ([neovim#30889](https://github.com/neovim/neovim/issues/30889)) and
> graphics in `:terminal` is tracked in
> [neovim#32189](https://github.com/neovim/neovim/issues/32189). Until those
> land, `neokitty` fills the gap — see [Upstream](#upstream-what-neovim-would-need).

`neokitty` makes them work, **without patching Neovim**:

- `neokitty.nvim` — a small Lua plugin that watches the kitty graphics escape
  sequences programs emit inside a terminal buffer (`TermRequest`) and replays
  them against the *host* terminal with `nvim_ui_send`: unicode placeholders
  anchored to the grid for inline `a=T` displays, direct placements for
  TUI-driven `a=p`.
- `neokitty-shim` — a ~500 line Go pty proxy that fixes the two things a Lua
  plugin cannot: answering capability/geometry queries (`a=q`, `CSI 14t/16t/18t`,
  `TIOCGWINSZ` pixel size) and advancing the terminal cursor over an image
  (`a=T`) the way kitty does, so the shell prompt lands *below* the image
  instead of on top of it.

```mermaid
flowchart LR
  subgraph nvim["Neovim"]
    term["terminal buffer<br/>(libvterm)"]
    plugin["neokitty.nvim"]
  end

  shim["neokitty-shim"]
  app["viu · chafa · kitten icat<br/>opencode · yazi"]
  host["Ghostty / kitty"]

  term -->|"pty"| shim
  shim -->|"pty"| app
  shim -.->|"replies + cursor advance"| app
  term -.->|"TermRequest (APC)"| plugin
  plugin -.->|"kitty APC via nvim_ui_send"| host
  term -->|"text grid"| host
```

## Demo

OpenCode's TUI running in a Neovim split, with its image preview rendered by
the host terminal (the status line shows the pty shim as the command):

![OpenCode TUI with an inline image preview inside a Neovim terminal](assets/opencode-tui.png)

That screenshot comes from [**opencode.nvim**](https://github.com/metal3d/opencode.nvim),
which runs the real OpenCode TUI in a side panel and detects `neokitty`: when
the plugin is installed it launches the panel through the shim on its own, with
nothing to configure.

## Quick start

The `neokitty-shim` binary is **downloaded automatically** on first start, from
the GitHub release, into `stdpath("data")/neokitty/bin/`. No Go toolchain is
needed. If you prefer to build it yourself (or your platform has no release
asset), `make install` places it in `~/.local/bin` instead.

```lua
-- lazy.nvim
```

```lua
{
  "metal3d/neokitty",
  -- dir = "~/Projects/neokitty",
  lazy = false,
  opts = {},
}
```

Then:

```vim
:Neokitty term            " a shell that speaks kitty graphics
:Neokitty term viu photo.jpg
:Neokitty install         " re-download / refresh neokitty-shim
```

or with a keymap:

```lua
vim.keymap.set("n", "<leader>tt", function()
  require("neokitty").terminal(nil, { split = "botright split" })
end, { desc = "Terminal (kitty graphics)" })
```

Inside that terminal, `viu`, `chafa --format kitty`, `timg -pk`, `yazi`
previews, … render as real images.

## Configuration

```lua
require("neokitty").setup({
  zindex = 1,        -- images are drawn above text (required: bgs would hide them)
  refresh_ms = 250,  -- placement refresh interval
  term_title = true, -- follow the program's OSC 0/2 title in the tab
  answer_queries = true, -- answered by the shim when it is in use
  transfer = "auto", -- "file" (t=f), "inline" (t=d) or "auto" (inline over ssh)
  placeholders = nil, -- true/false, nil = detect ghostty/kitty (and ssh)
  use_shim = true,   -- wrap terminals spawned by :Neokitty term
  shim = nil,        -- path override, default: $PATH, ~/.local/bin, data dir
  auto_download = true, -- fetch the release binary when the shim is missing
  bin_dir = nil,     -- where the shim goes (default: see below)
  override_all_terminals = false, -- wrap every terminal running 'shell' (see below)
  debug = false,     -- NEOKITTY_LOG=1 (or "-" for stderr) to trace
})
```

[opencode.nvim](https://github.com/metal3d/opencode.nvim) already does this for
its panel, automatically and only when `neokitty` is available.

Other plugins that spawn their own terminal can opt in the same way:

```lua
local nk = require("neokitty")
local argv = { "opencode" }
local shim = nk.shim_path()
if shim then
  argv = vim.list_extend({ shim, "--cell", ("%dx%d"):format(
    require("neokitty.render").cell_size().width,
    require("neokitty.render").cell_size().height), "--" }, argv)
end
vim.fn.jobstart(argv, { term = true, env = nk.term_env() })
```

## Every terminal (`override_all_terminals`)

Set `override_all_terminals = true` and *every* terminal that runs your shell
goes through the shim: `:terminal` without a command, LazyVim's `<C-/>`,
snacks' terminals, toggleterm, … No keymap to change.

```lua
require("neokitty").setup({ override_all_terminals = true })
```

Neovim has no hook to wrap the argv of `:terminal` (the job is already running
when `TermOpen` fires), so the plugin uses the only global lever: `'shell'`. It
writes a tiny wrapper next to the shim and points `'shell'` at it:

```sh
#!/bin/sh
SHIM="…/bin/neokitty-shim"
REAL="…/zsh"
CELL="10x21"
# The shim may be gone (plugin removed): fall back to the real shell.
if [ "$#" -eq 0 ] && [ -t 0 ] && [ -x "$SHIM" ]; then
  exec "$SHIM" --cell "$CELL" -- "$REAL"   # interactive shell → shim
fi
exec "$REAL" "$@"                          # `shell -c cmd` → unchanged
```

Toggling at runtime, without restarting:

```vim
:Neokitty shell on      " write the wrapper and point 'shell' at it
:Neokitty shell off     " restore the previous 'shell'
:Neokitty shell         " show the current state
```

Caveats:

- `'shell'` is global: `:!`, `:r !` and `system()` go through the wrapper too.
  They are forwarded verbatim to the real shell (`-c …`), so behaviour is
  unchanged — one extra `sh` process per command.
- An explicit command is not wrapped (`:terminal viu img.png`), and neither is a
  shell started with arguments (`{ vim.o.shell, "-l" }`): the wrapper passes
  those to the real shell.
- If another plugin changes `'shell'` afterwards, run `:Neokitty shell on` again.
- The cell size is baked into the wrapper; it is refreshed on `VimResized`.

## What works

| Feature | Status |
| --- | --- |
| `a=t` / `a=T` (PNG, RGB, RGBA) | ✅ |
| `t=d` (inline data), `t=f`/`t=t` (file / temp file) | ✅ |
| `t=s` (shared memory, video) | ✅ (copied inline when the terminal is remote) |
| chunked transmissions (`m=1`) | ✅ |
| `a=p` (place at cursor), `a=d` (delete) | ✅ |
| capability queries (`a=q`) | ✅ |
| `CSI 14t`/`16t`/`18t` + `TIOCGWINSZ` pixel size | ✅ (shim) |
| cursor advance after `a=T` | ✅ (shim) |
| scrolling / cropping | ✅ native (unicode placeholders, ghostty/kitty) |
| scrolling / cropping (wezterm) | image hidden until fully visible |
| video frames (`a=T` per frame, `C=1`, mpv) | ✅ |
| animated GIF frames (`a=T` per frame, no id, `viu`) | ✅ |
| unicode placeholders (`U=1`) | ❌ |
| animations (`a=f`, `a=a`) | forwarded (the host terminal plays them) |
| sixel / iTerm2 protocols | ❌ |

## Over SSH

The terminal reads `t=f` (file) and `t=s` (shared memory) payloads itself, on
its own machine. Over SSH those paths do not exist on the terminal's side, so
images are sent **inline** (`t=d`) instead: this is the `transfer = "auto"`
default, which switches to inline as soon as an SSH session is detected
(`SSH_CONNECTION`, `SSH_TTY`, `SSH_CLIENT`). Force it with
`transfer = "inline"`, or back to files with `transfer = "file"`.

Over SSH, `TERM_PROGRAM` is usually not forwarded either, so the plugin cannot
tell whether the terminal on the other side supports unicode placeholders. It
assumes it does: placeholders scroll and crop with the text, while direct
placements vanish as soon as the image is not entirely inside the window. If
your terminal displays images but does not support placeholders (wezterm,
iTerm2), set `placeholders = false` (images will only show while they fit on
screen). Inside tmux, `TERM_PROGRAM` is `tmux` and the option falls back to
direct placements: tmux does not forward the placeholder colours.

The shim also stops advertising file transmission when the path cannot be read
on its host, so clients (viu, chafa, …) fall back to inline data on their own
when they run behind an SSH connection.

## How images are anchored

On terminals that support **unicode placeholders** (ghostty, kitty), the image
is transmitted once and its cells are rendered as ordinary grid cells holding
`U+10EEEE` placeholders (`virt_text` extmarks). The image then behaves like
text: it scrolls, it is cropped by the terminal when only partly visible, and it
is clipped by the Neovim window. The image id and placement id are encoded in
the cell foreground/underline colours, which is what ghostty implements (it
ignores `i=`/`p=` for placeholder placements).

On other terminals (wezterm) the plugin falls back to cursor-positioned
placements that must be re-emitted after scrolls; those cannot be cropped by
the window, so partially visible images are hidden.

## Known limitations

- **`d=p` is ignored by Ghostty.** Deleting is done with `d=i`.
- **No unicode placeholders.** Clients that place images by writing
  `U+10EEEE` cells into the grid (`U=1`) are not supported yet; the placeholder
  characters would be rendered as text by libvterm.
- The shim adds one process per terminal; it only wraps the pty of terminals
  started through `:Neokitty term`.

## Upstream: what Neovim would need

The two missing pieces are small and already tracked upstream
([neovim#32189](https://github.com/neovim/neovim/issues/32189)):

1. **PTY pixel size** — propagate the TUI's `ws_xpixel`/`ws_ypixel` (and answer
   `CSI 14t/16t/18t`) so `ioctl(TIOCGWINSZ)` and geometry queries work inside
   `:terminal`. Sub-issues: neovim#42918, neovim#42919.
2. **Kitty graphics in `:terminal`** — in `src/nvim/terminal.c`:
   - `on_apc()`: forward `ESC _ G … ESC \` to `TermRequest` (already the case)
     and, for `a=T`, feed the cursor advance into vterm
     (`c` columns × `r` rows, `C=1` disables it);
   - `on_apc()`/`on_dsc()`: do not drop fragments with `frag.len == 0`
     (`if (frag.str == NULL || frag.len == 0) return 0;` breaks chunked
     transfers);
   - render with the now-merged `vim.ui.img` API (neovim#37914) so images are
     anchored to buffer cells and survive scrolling natively.

With those, `neokitty.nvim` becomes a thin consumer of `vim.ui.img` and the
shim is no longer needed.

## Video (`mpv`)

`mpv`'s kitty output works as-is:

```sh
mpv --profile=sw-fast --vo=kitty --vo-kitty-use-shm=yes --really-quiet video.mp4
```

mpv sends every frame as a single `a=T` (transmit + display) reading from a
POSIX shared memory object (`t=s`), at the cursor, with `C=1`. The plugin
forwards that sequence untouched at the matching cell: the terminal assigns the
image id, draws the new frame over the previous one, and nothing is deleted or
re-placed in between — no flicker, and the terminal does not accumulate frames.

- Shared memory only works with a **local** terminal. Over SSH, drop
  `--vo-kitty-use-shm=yes`: mpv then sends the frames inline (much more data to
  move, but supported).
- The cost is one pty round trip per frame through Lua; a video in a side window
  is fine, do not expect 60 fps full screen at 4K.
- Animated **GIFs** (`viu`) resend a complete image per frame, without an image
  id. A burst of such frames is treated as one animation, pinned to the cell of
  its first frame (viu rewinds the cursor between frames; following it made the
  frames drift into stripes), and placed directly rather than as placeholder
  cells, so it stops covering the terminal text once it is over. Every frame
  gets a new terminal image id (re-transmitting under the same id does not
  repaint everywhere), the previous one is deleted in the same write, and the
  whole burst is removed after 3 seconds without a new frame — with a repaint,
  so the shell text underneath shows again. Kitkat's native animation frames
  (`a=f` + `a=a`) are forwarded as-is for clients that use them (`timg`, `kitten
  icat`).
- Frames are kept in a small sliding window (6 generations, fewer for big
  images) and freed as new ones arrive, so the terminal never holds the whole
  video. When the player stops — it unlinks its shared memory object — the
  remaining frames are deleted and the terminal is repainted; mpv's own `a=d`
  is only sent once, at startup, so it cannot be relied upon.

## Uninstall

Everything the plugin installs — `neokitty-shim` and the `'shell'` wrapper —
lives in a single directory: `<plugin>/bin` when the plugin is managed by a
plugin manager, `stdpath("data")/neokitty/bin` otherwise (see below). So:

- **managed install** (`:Lazy`, `pack`): remove the plugin and run `:Lazy` →
  Clean. The shim and the wrapper are inside the plugin directory, so both go
  away with it;
- **checkout or read-only plugin directory**: run `:Neokitty uninstall`, which
  restores the previous `'shell'` and deletes the binary, the wrapper and the
  cached images.

Only `stdpath("cache")/neokitty` (decoded images) can outlive a managed install;
`:Neokitty uninstall` removes it too.

A disabled plugin never touches `'shell'` either: the override is applied at
startup by `setup()` only, and `'shell'` itself is not persisted.

### Where the files go

- **`neokitty-shim`** — in `<plugin>/bin` when the plugin is managed by a plugin
  manager (`stdpath("data")/lazy/…`, `stdpath("data")/site/pack/…`). A
  `dir = …` checkout or a read-only plugin directory falls back to
  `stdpath("data")/neokitty/bin`.
- **the `'shell'` wrapper** — next to the shim (`bin/shell`), so it goes away
  with the plugin too. If it disappears while a session still has `'shell'`
  pointing at it, a `CursorHold` guard puts the real shell back (and the wrapper
  itself falls back when only the shim is missing).
- **cached images** — `stdpath("cache")/neokitty`.

Upgrading from an older layout moves the shim in place and drops the stale
wrapper on the next start, with a notification when something actually moved.

## Release

Pushing a tag builds the shim for `linux/amd64`, `linux/arm64`, `darwin/amd64`
and `darwin/arm64` and attaches the binaries to the GitHub release
(`.github/workflows/release.yml`). The workflow can also be started from the
Actions tab with a tag name.

The changelog follows [Keep a Changelog](https://keepachangelog.com): it is
generated by [git-cliff](https://git-cliff.org/) from the conventional commits
(`feat:`, `fix:`, `docs:`… grouped by kind, see `cliff.toml`) into
[`CHANGELOG.md`](CHANGELOG.md), and the release body is the section for that
tag. No pull request needed, the commits are enough.

Releasing, in order:

```sh
make changelog          # refresh CHANGELOG.md (needs git-cliff)
git commit -am "docs: update changelog"
# merge, then
git tag -a v0.3.0 -m "v0.3.0: …" && git push origin v0.3.0
```

The workflow then builds the four binaries and publishes the release with the
matching changelog section as its body.

The plugin downloads the asset matching the current platform, preferring the
exact tag of the checkout when there is one.

## Development

```sh
make build     # build bin/neokitty-shim
make install   # install it in ~/.local/bin
make fmt       # stylua + gofmt
make test      # go vet + headless protocol tests (requires nvim)
```

## License

MIT © Patrice Ferlet. See [LICENSE](LICENSE).
