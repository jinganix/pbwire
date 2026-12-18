package codec

import "testing"

// The converter's depth guard fires before either direction touches the
// model, the tree or the tables, so a cyclic graph stops at MaxDepth
// instead of recursing until the goroutine stack dies. The wiring that
// increments depth per level mirrors the shipped runtime converter.
func TestConvertDepthGuard(t *testing.T) {
	if err := importInto(nil, nil, nil, nil, MaxDepth+1); err != ErrDepth {
		t.Fatalf("importInto past MaxDepth err = %v, want ErrDepth", err)
	}
	if err := exportInto(nil, nil, nil, nil, MaxDepth+1); err != ErrDepth {
		t.Fatalf("exportInto past MaxDepth err = %v, want ErrDepth", err)
	}
}
