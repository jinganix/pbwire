package main

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"
)

// A header claiming a huge body with almost nothing behind it must fail
// short, not allocate the claimed size first.
func TestReadFrameHugeClaimShortBody(t *testing.T) {
	var hdr [4]byte
	binary.LittleEndian.PutUint32(hdr[:], 0xffffffff)
	r := bytes.NewReader(append(hdr[:], []byte("tiny")...))
	if _, err := readFrame(r); err == nil || !strings.Contains(err.Error(), "short request body") {
		t.Fatalf("readFrame err = %v, want short request body", err)
	}
}

func TestReadFrameRoundTrip(t *testing.T) {
	var buf bytes.Buffer
	payload := []byte("hello pbwire")
	var hdr [4]byte
	binary.LittleEndian.PutUint32(hdr[:], uint32(len(payload)))
	buf.Write(hdr[:])
	buf.Write(payload)
	got, err := readFrame(&buf)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, payload) {
		t.Fatalf("readFrame = %q, want %q", got, payload)
	}
	// Empty frame decodes as empty, and a clean EOF stays EOF.
	buf.Reset()
	binary.LittleEndian.PutUint32(hdr[:], 0)
	buf.Write(hdr[:])
	got, err = readFrame(&buf)
	if err != nil || len(got) != 0 {
		t.Fatalf("empty frame = %q, %v", got, err)
	}
	if _, err := readFrame(&buf); err == nil {
		t.Fatal("EOF readFrame err = nil, want EOF")
	}
}
