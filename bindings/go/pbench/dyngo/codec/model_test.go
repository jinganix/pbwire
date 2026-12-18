// Thin model plumbing: the generated file forwards to codec.EncodeModel/
// DecodeModel and carries no encoder state of its own.
package codec_test

import (
	"testing"

	"pbwire/pbench/dyngo/codec"
	"pbwire/tests/gen/matrix3"
)

func TestThinModelEncoding(t *testing.T) {
	src := fillScalarsStruct(2)
	wire, err := codec.EncodeModel(src, Scalars3Meta)
	if err != nil {
		t.Fatal(err)
	}
	got, err := src.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(wire) {
		t.Fatalf("Marshal % x != EncodeModel % x", got, wire)
	}
	var back matrix3.Scalars3
	if err := codec.DecodeModel(wire, &back, Scalars3Meta); err != nil {
		t.Fatal(err)
	}
	if back.Str != "hello" || len(back.Nums) != 2 || back.Inner.GetName() != "kid" {
		t.Fatalf("decode lost fields: %+v", back)
	}
	var nilMsg *matrix3.Scalars3
	if _, err := nilMsg.Marshal(); err != nil {
		t.Fatalf("nil Marshal: %v", err)
	}
	if err := nilMsg.Unmarshal(wire); err == nil {
		t.Fatal("Unmarshal into nil must fail")
	}
}

// Nil tables fail as errors (never panics), and a nil tree encodes as
// absent, matching the shipped runtime's entry points.
func TestNilTableAndTree(t *testing.T) {
	msg := &matrix3.Scalars3{}
	if _, err := codec.EncodeModel(msg, nil); err == nil {
		t.Fatal("EncodeModel with nil table succeeded, want error")
	}
	if err := codec.DecodeModel([]byte{0x08, 0x01}, msg, nil); err == nil {
		t.Fatal("DecodeModel with nil table succeeded, want error")
	}
	if err := codec.EncodeTable(&codec.Encoder{}, msg, nil, 0); err == nil {
		t.Fatal("EncodeTable with nil table succeeded, want error")
	}
	d := &codec.Decoder{Buf: []byte{0x08, 0x01}}
	if err := codec.DecodeTable(d, &codec.Arena{}, msg, nil, 0); err == nil {
		t.Fatal("DecodeTable with nil table succeeded, want error")
	}
	var tree *codec.DMsg
	if out, err := tree.Encode(); err != nil || len(out) != 0 {
		t.Fatalf("nil tree Encode = %x, %v; want empty, nil", out, err)
	}
}
