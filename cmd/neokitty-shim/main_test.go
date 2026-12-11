package main

import (
	"strings"
	"testing"
)

// kitty leaves the cursor to the right of the placement and down by rows-1
// (the top-left cell is where the image starts). Emitting the spaces of the
// last row leaves the cursor exactly there, so no extra cursor-down sequence
// may follow: clients that rewind by the image height (viu, per GIF frame)
// rely on it or they drift one line per frame.
func TestAdvanceCursorEndsOnTheLastRow(t *testing.T) {
	var b strings.Builder
	p := newParser(&b, 10, 20, true)
	p.advanceCursor(map[string]string{"c": "4", "r": "3"})
	got := b.String()

	spaces := strings.Repeat(" ", 4)
	want := "\x1b7" + "\x1b8" + spaces +
		"\x1b8\x1b[1B" + spaces +
		"\x1b8\x1b[2B" + spaces
	if got != want {
		t.Fatalf("unexpected advance sequence:\n got %q\nwant %q", got, want)
	}
	if strings.Contains(got, "\x1b[3B") {
		t.Fatalf("cursor moved one row too far: %q", got)
	}
}

func TestAdvanceCursorComputesCellsFromPixels(t *testing.T) {
	var b strings.Builder
	p := newParser(&b, 10, 20, true)
	p.advanceCursor(map[string]string{"s": "40", "v": "60"})
	got := b.String()
	if !strings.HasSuffix(got, strings.Repeat(" ", 4)) {
		t.Fatalf("expected 4 columns (40px / 10px cell), got %q", got)
	}
	if strings.Count(got, strings.Repeat(" ", 4)) != 3 {
		t.Fatalf("expected 3 rows (60px / 20px cell), got %q", got)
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
