// neokitty-shim: a small pty proxy that teaches Neovim's terminal emulator
// just enough of the kitty graphics protocol to make image-capable programs
// behave.
//
// Why a shim? Neovim's builtin terminal (libvterm) has no graphics support:
//   - it cannot answer the capability queries programs use to detect support;
//   - for `a=T` kitty moves the cursor over the image area "as if it were
//     spaces". libvterm does not, so the program and the editor disagree about
//     where the cursor is, and the next output lands on top of the image.
//
// The shim sits between Neovim and the program and:
//   - answers kitty APC queries and pixel-size queries (CSI 14t/16t/18t);
//   - after a display sequence, emits the cursor advance the program expects,
//     so the editor grid stays in sync;
//   - leaves the image sequence itself untouched: the neokitty.nvim plugin
//     renders it with the host terminal's own kitty support.
package main

import (
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"github.com/creack/pty"
	"golang.org/x/term"
)

// hostSize reads the size of the terminal the shim is attached to (Neovim's
// pty). Pixels are derived from the detected cell size, since Neovim does not
// propagate them.
func hostSize() pty.Winsize {
	ws, err := pty.GetsizeFull(os.Stdin)
	if err != nil || ws == nil || ws.Rows == 0 || ws.Cols == 0 {
		return pty.Winsize{Rows: 24, Cols: 80}
	}
	return *ws
}

// ---------------------------------------------------------------- protocol

type parser struct {
	out io.Writer

	cellW, cellH int
	advance      bool

	// current escape sequence being collected
	state   int
	strType int
	buf     []byte

	// chunked transmission state
	pending bool
	pctrl   map[string]string
}

const (
	stNormal = iota
	stEsc
	stCSI
	stAPC
	stOSC
	stDCS
	stEscIn // inside a sequence, saw ESC (maybe ST)
)

func newParser(out io.Writer, cellW, cellH int, advance bool) *parser {
	return &parser{out: out, cellW: cellW, cellH: cellH, advance: advance}
}

func (p *parser) write(b []byte) {
	if len(b) > 0 {
		p.out.Write(b)
	}
}

// Write feeds the program's output through the parser.
func (p *parser) Write(data []byte) (int, error) {
	for _, c := range data {
		p.feed(c)
	}
	return len(data), nil
}

func (p *parser) feed(c byte) {
	switch p.state {
	case stNormal:
		if c == 0x1b {
			p.buf = append(p.buf[:0], c)
			p.state = stEsc
			return
		}
		p.write([]byte{c})

	case stEsc:
		switch c {
		case '[':
			p.buf = append(p.buf, c)
			p.state = stCSI
		case '_':
			p.buf = append(p.buf, c)
			p.strType = stAPC
			p.state = stAPC
		case ']':
			p.buf = append(p.buf, c)
			p.strType = stOSC
			p.state = stOSC
		case 'P':
			p.buf = append(p.buf, c)
			p.strType = stDCS
			p.state = stDCS
		default:
			p.buf = append(p.buf, c)
			p.write(p.buf)
			p.buf = p.buf[:0]
			p.state = stNormal
		}

	case stCSI:
		p.buf = append(p.buf, c)
		if c >= 0x40 && c <= 0x7e {
			p.handleCSI(p.buf)
			p.buf = p.buf[:0]
			p.state = stNormal
		}

	case stAPC, stOSC, stDCS:
		p.buf = append(p.buf, c)
		if c == 0x1b {
			p.state = stEscIn
		} else if c == 0x07 && p.strType == stOSC {
			p.finishString()
		}

	case stEscIn:
		p.buf = append(p.buf, c)
		if c == '\\' {
			p.finishString()
		} else {
			p.state = p.strType
		}
	}
}

func (p *parser) finishString() {
	seq := p.buf
	start := p.strType
	p.buf = p.buf[:0]
	p.state = stNormal

	switch start {
	case stAPC:
		p.handleAPC(seq)
	case stOSC, stDCS:
		p.write(seq)
	}
}

// handleCSI answers the geometry queries that Neovim cannot answer.
func (p *parser) handleCSI(seq []byte) {
	body := string(seq)
	switch body {
	case "\x1b[c", "\x1b[0c": // device attributes
		// Answer it here: Neovim's libvterm also answers, but its reply arrives
		// late and can be left unread by the client, where the shell then
		// echoes it as `^[[?61;22c`. One answer, immediately.
		p.reply("\x1b[?62;22c")
		return
	case "\x1b[14t": // text area size in pixels
		ws, err := p.hostSize()
		if err == nil {
			p.reply(fmt.Sprintf("\x1b[4;%d;%dt", ws.Y, ws.X))
			return
		}
	case "\x1b[16t": // cell size in pixels
		p.reply(fmt.Sprintf("\x1b[6;%d;%dt", p.cellH, p.cellW))
		return
	case "\x1b[18t": // text area size in characters
		ws, err := p.hostSize()
		if err == nil {
			p.reply(fmt.Sprintf("\x1b[8;%d;%dt", ws.Rows, ws.Cols))
			return
		}
	case "\x1b[2J", "\x1b[3J", "\x1b[?1049h", "\x1b[?1049l":
		// kitty requires clearing the visible images on `clear` (ED2), on
		// scrollback clear and on alternate-screen switches. Neovim's libvterm
		// swallows these, so the host terminal never sees them: notify the
		// plugin instead, which owns the placements.
		p.write(seq)
		p.write([]byte("\x1b_Gx=nkclear\x1b\\"))
		return
	}
	p.write(seq)
}

var (
	hostMu sync.Mutex
	hostWS pty.Winsize
)

func (p *parser) hostSize() (pty.Winsize, error) {
	hostMu.Lock()
	defer hostMu.Unlock()
	if hostWS.Rows == 0 {
		return hostWS, errors.New("no size")
	}
	return hostWS, nil
}

var verboseLog bool

func trunc(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "..."
}

var replyMu sync.Mutex
var replyWriter io.Writer

func (p *parser) reply(s string) {
	if verboseLog {
		fmt.Fprintf(os.Stderr, "neokitty-shim: reply %q\n", s)
	}
	replyMu.Lock()
	defer replyMu.Unlock()
	if replyWriter != nil {
		replyWriter.Write([]byte(s))
	}
}

// handleAPC deals with kitty graphics APC sequences.
func (p *parser) handleAPC(seq []byte) {
	body := string(seq)
	if verboseLog {
		fmt.Fprintf(os.Stderr, "neokitty-shim: APC %q\n", trunc(body, 120))
	}
	if !strings.HasPrefix(body, "\x1b_G") {
		p.write(seq)
		return
	}
	ctrl, payload, _ := parseKitty(body)

	action := ctrl["a"]
	more := ctrl["m"] == "1"

	// Chunked transmissions: only the first chunk carries the control data.
	if action == "" && more {
		p.write(seq)
		return
	}
	if action == "" && !more && p.pending {
		p.write(seq)
		p.pending = false
		if p.pctrl["a"] == "T" && p.pctrl["C"] != "1" {
			p.advanceCursor(p.pctrl)
		}
		p.pctrl = nil
		return
	}

	switch action {
	case "q":
		// capability query: answer it, never forward
		status := "OK"
		if ctrl["t"] == "f" || ctrl["t"] == "t" {
			// The terminal reads file payloads on its own machine. If the path
			// is not here, it cannot be reached from the terminal either (the
			// client runs on the other side of ssh, or the editor does), so
			// tell the client to fall back to inline data.
			if !fileReachable(payload) {
				status = "ENOENT: file not found on this host"
			}
		}
		p.reply(fmt.Sprintf("\x1b_Gi=%s;%s\x1b\\", ctrl["i"], status))
		return
	case "t", "T":
		p.write(seq)
		if more {
			p.pending = true
			p.pctrl = ctrl
			return
		}
		if action == "T" && ctrl["C"] != "1" && ctrl["U"] != "1" {
			// the display happens at the end of the chunked transmission
			p.advanceCursor(ctrl)
		}
		return
	case "p":
		p.write(seq)
		return
	default:
		p.write(seq)
	}
}

func parseKitty(seq string) (map[string]string, string, bool) {
	body := strings.TrimSuffix(strings.TrimPrefix(seq, "\x1b_G"), "\x1b\\")
	ctrl, payload, found := strings.Cut(body, ";")
	m := map[string]string{}
	for _, kv := range strings.Split(ctrl, ",") {
		if kv == "" {
			continue
		}
		k, v, ok := strings.Cut(kv, "=")
		if ok {
			m[k] = v
		} else {
			m[kv] = "1"
		}
	}
	if !found {
		payload = ""
	}
	return m, payload, found
}

// fileReachable reports whether the client's file payload exists on this host.
// The host terminal reads `t=f`/`t=t` payloads itself, so a file that only
// exists on the client's machine (a client reached through ssh) is unusable:
// the client must fall back to inline data.
func fileReachable(payload string) bool {
	if payload == "" {
		return false
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(payload))
	if err != nil || len(raw) == 0 {
		return false
	}
	_, err = os.Stat(string(raw))
	return err == nil
}

// shortPayload is used for logging only.
func shortPayload(s string) string {
	if len(s) <= 24 {
		return s
	}
	return s[:24] + "…"
}

// advanceCursor emits the spaces kitty would have written over the image, so
// that the editor's grid matches what the program thinks is on screen.
func (p *parser) advanceCursor(ctrl map[string]string) {
	if !p.advance {
		return
	}
	cols := atoi(ctrl["c"])
	rows := atoi(ctrl["r"])
	if cols == 0 || rows == 0 {
		w := atoi(ctrl["s"])
		h := atoi(ctrl["v"])
		if w == 0 || h == 0 {
			return
		}
		if cols == 0 {
			cols = (w + p.cellW - 1) / p.cellW
		}
		if rows == 0 {
			rows = (h + p.cellH - 1) / p.cellH
		}
	}
	if cols <= 0 || rows <= 0 || cols > 4096 || rows > 4096 {
		return
	}
	// Move down by rows-1 with IND (ESC D): it scrolls at the bottom of the
	// screen, exactly like the terminal does when it makes room for the image.
	// CUD (CSI n B) clamps instead and would create no line at all, leaving the
	// editor's grid (and the placeholders anchored on it) short.
	var b strings.Builder
	for i := 1; i < rows; i++ {
		b.WriteString("\x1bD")
	}
	// ... and leave the cursor to the right of the placement, like kitty. CUF
	// clamps at the right margin (it does not scroll), which is close enough;
	// clients that print after an image usually emit a newline first.
	fmt.Fprintf(&b, "\x1b[%dC", cols)
	p.write([]byte(b.String()))
}

func atoi(s string) int {
	n, _ := strconv.Atoi(s)
	return n
}

// ------------------------------------------------------------------- main

func main() {
	var cell string
	var advance bool
	var verbose bool
	flag.StringVar(&cell, "cell", "10x20", "cell width x height in pixels")
	flag.BoolVar(&advance, "advance", true, "emit cursor advance for a=T sequences")
	flag.BoolVar(&verbose, "verbose", false, "log protocol traffic to stderr")
	flag.Usage = func() {
		fmt.Fprintf(os.Stderr, "usage: %s [options] -- command [args...]\n", os.Args[0])
		flag.PrintDefaults()
	}
	flag.Parse()
	verboseLog = verbose
	argv := flag.Args()
	if len(argv) == 0 {
		flag.Usage()
		os.Exit(2)
	}

	cellW, cellH := 10, 20
	if w, h, ok := strings.Cut(cell, "x"); ok {
		cellW, cellH = atoi(w), atoi(h)
	}

	fd := int(os.Stdin.Fd())
	if old, err := term.MakeRaw(fd); err != nil {
		fmt.Fprintf(os.Stderr, "neokitty-shim: warning: cannot set raw mode: %v\n", err)
	} else {
		defer term.Restore(fd, old)
	}

	// initial size: rows/cols from the editor, pixels from the cell size
	ws := hostSize()
	applyPixels(&ws, cellW, cellH)
	hostMu.Lock()
	hostWS = ws
	hostMu.Unlock()

	cmd := exec.Command(argv[0], argv[1:]...)
	master, err := pty.StartWithSize(cmd, &ws)
	if err != nil {
		fmt.Fprintf(os.Stderr, "neokitty-shim: cannot exec %s: %v\n", argv[0], err)
		os.Exit(1)
	}

	replyMu.Lock()
	replyWriter = master
	replyMu.Unlock()

	// child -> parser -> editor
	pr := newParser(os.Stdout, cellW, cellH, advance)
	done := make(chan struct{})
	go func() {
		buf := make([]byte, 65536)
		for {
			n, err := master.Read(buf)
			if n > 0 {
				pr.Write(buf[:n])
			}
			if err != nil {
				break
			}
		}
		close(done)
	}()

	// editor -> child
	go func() {
		buf := make([]byte, 65536)
		for {
			n, err := os.Stdin.Read(buf)
			if n > 0 {
				master.Write(buf[:n])
			}
			if err != nil {
				break
			}
		}
	}()

	// resize
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGWINCH)
	go func() {
		for range sigs {
			nws := hostSize()
			applyPixels(&nws, cellW, cellH)
			hostMu.Lock()
			hostWS = nws
			hostMu.Unlock()
			_ = pty.Setsize(master, &nws)
		}
	}()

	<-done
	_ = cmd.Wait()
	if state := cmd.ProcessState; state != nil && state.ExitCode() >= 0 {
		os.Exit(state.ExitCode())
	}
	os.Exit(0)
}

func applyPixels(ws *pty.Winsize, cellW, cellH int) {
	ws.X = uint16(int(ws.Cols) * cellW)
	ws.Y = uint16(int(ws.Rows) * cellH)
}
