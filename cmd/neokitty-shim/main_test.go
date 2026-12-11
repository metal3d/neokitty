package main

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// kitty leaves the cursor to the right of the placement and down by rows-1
// (the top-left cell is where the image starts). IND makes the rows exist (it
// scrolls at the bottom, unlike CUD) and CUF sets the column. No extra
// cursor-down may follow: clients that rewind by the image height (viu, per
// GIF frame) rely on it or they drift one line per frame.
func TestAdvanceCursorEndsOnTheLastRow(t *testing.T) {
	var b strings.Builder
	p := newParser(&b, 10, 20, true)
	p.advanceCursor(map[string]string{"c": "4", "r": "3"})
	got := b.String()

	// IND (ESC D) scrolls at the bottom of the screen, CUD would clamp and
	// create no line at all: one IND per row, minus the row we are on.
	if want := "\x1bD\x1bD\x1b[4C"; got != want {
		t.Fatalf("unexpected advance sequence:\n got %q\nwant %q", got, want)
	}
}

func TestAdvanceCursorComputesRowsFromPixels(t *testing.T) {
	var b strings.Builder
	p := newParser(&b, 10, 20, true)
	p.advanceCursor(map[string]string{"s": "40", "v": "60"})
	if got, want := b.String(), "\x1bD\x1bD\x1b[4C"; got != want {
		t.Fatalf("expected 3 rows (60px / 20px cell) and 4 cols, got %q", got)
	}
}

func TestAdvanceCursorDisabled(t *testing.T) {
	var b strings.Builder
	p := newParser(&b, 10, 20, false)
	p.advanceCursor(map[string]string{"c": "4", "r": "3"})
	if b.Len() != 0 {
		t.Fatalf("advance disabled but wrote %q", b.String())
	}
}

func TestQueryRefusesUnreachableFiles(t *testing.T) {
	var out, replies strings.Builder
	replyWriter = &replies
	p := newParser(&out, 10, 20, true)

	path := filepath.Join(t.TempDir(), "frame.raw")
	if err := os.WriteFile(path, []byte("xx"), 0o600); err != nil {
		t.Fatal(err)
	}

	query := func(mode, file string) string {
		replies.Reset()
		seq := "\x1b_Gi=31,s=1,v=1,a=q,t=" + mode + ";" +
			base64.StdEncoding.EncodeToString([]byte(file)) + "\x1b\\"
		if _, err := p.Write([]byte(seq)); err != nil {
			t.Fatal(err)
		}
		return replies.String()
	}

	for _, mode := range []string{"f", "t"} {
		if got := query(mode, path); !strings.Contains(got, ";OK") {
			t.Fatalf("t=%s: an existing file must be answered OK, got %q", mode, got)
		}
		if got := query(mode, filepath.Join(t.TempDir(), "missing")); !strings.Contains(got, "ENOENT") {
			t.Fatalf("t=%s: a missing file must be refused, got %q", mode, got)
		}
	}
}

func TestClearScreenNotifiesTheEditor(t *testing.T) {
	var out, replies strings.Builder
	replyWriter = &replies
	p := newParser(&out, 10, 20, true)
	for _, seq := range []string{"\x1b[2J", "\x1b[3J", "\x1b[?1049h"} {
		out.Reset()
		if _, err := p.Write([]byte(seq)); err != nil {
			t.Fatal(err)
		}
		got := out.String()
		if !strings.HasPrefix(got, seq) || !strings.Contains(got, "\x1b_Gx=nkclear\x1b\\") {
			t.Fatalf("%q: expected the sequence then the clear marker, got %q", seq, got)
		}
	}
}

func TestDeviceAttributesAnsweredOnce(t *testing.T) {
	var out, replies strings.Builder
	replyWriter = &replies
	p := newParser(&out, 10, 20, true)
	if _, err := p.Write([]byte("\x1b[c")); err != nil {
		t.Fatal(err)
	}
	if out.Len() != 0 {
		t.Fatalf("DA1 must not be forwarded, got %q", out.String())
	}
	if got := replies.String(); got != "\x1b[?62;22c" {
		t.Fatalf("unexpected DA1 reply %q", got)
	}
}
