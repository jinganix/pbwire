package dynamic

import (
	"errors"
	"testing"

	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/descriptorpb"

	codec "pbwire/runtime"
	"pbwire/tests/gen/matrix3"
)

// Double Close on the type and the schema must not free the C schema
// while a message built from it is still alive: each Close releases its
// own reference exactly once, the message's retain keeps the schema up.
func TestDoubleCloseKeepsSchemaAlive(t *testing.T) {
	s, err := Load(testDesc)
	if err != nil {
		t.Fatal(err)
	}
	typ, err := s.Message("structtest.Scalars3")
	if err != nil {
		t.Fatal(err)
	}
	m := typ.New()
	if err := m.SetInt("i32", 7); err != nil {
		t.Fatal(err)
	}
	typ.Close()
	typ.Close()
	s.Close()
	s.Close()
	out, err := m.Encode()
	if err != nil {
		t.Fatalf("encode after double Close: %v", err)
	}
	if len(out) == 0 {
		t.Fatal("encode after double Close produced no bytes")
	}
	m.Close()
	m.Close()
}

// A nil message must error from the setters like the getters do (via
// check), not panic dereferencing m.typ before store ever runs.
func TestNilMessageSetters(t *testing.T) {
	var m *Message
	if err := m.SetInt("i32", 1); err == nil {
		t.Fatal("nil SetInt succeeded, want error")
	}
	if err := m.SetBytes("str", []byte("x")); err == nil {
		t.Fatal("nil SetBytes succeeded, want error")
	}
}

// A nil element in a repeated message slice imports as an empty
// message instead of panicking in a getter or foreign Encode closure.
func TestImportNilRepeatedElement(t *testing.T) {
	_, typ := testRegistry(t)
	src := &matrix3.Scalars3{Inners: []*matrix3.Inner3{nil}}
	tree, err := typ.ImportModel(src, matrix3.Scalars3Meta)
	if err != nil {
		t.Fatal(err)
	}
	defer tree.Close()
	kids, err := tree.GetMessageSlice("inners")
	if err != nil {
		t.Fatal(err)
	}
	if len(kids) != 1 || kids[0] == nil {
		t.Fatalf("inners = %v, want one non-nil empty element", kids)
	}
}

type dynNode struct {
	Next *dynNode
	V    int32
}

func dynNodeMeta() *codec.Table {
	var meta *codec.Table
	meta = codec.NewTable("audit.Node", []*codec.Field{
		{
			Name: "next", Num: 1, Wire: codec.WireLen, Kind: codec.KindMessage,
			Sub:    func() *codec.Table { return meta },
			GetMsg: func(msg any) any { return msg.(*dynNode).Next },
			GetOrCreateMsg: func(msg any) any {
				n := msg.(*dynNode)
				if n.Next == nil {
					n.Next = &dynNode{}
				}
				return n.Next
			},
			NewMsg: func() any { return &dynNode{} },
		},
		{
			Name: "v", Num: 2, Wire: codec.WireVarint, Kind: codec.KindInt32,
			GetI32: func(msg any) int32 { return msg.(*dynNode).V },
			SetI32: func(msg any, v int32) { msg.(*dynNode).V = v },
		},
	})
	return meta
}

func dynNodeType(t *testing.T) *MessageType {
	t.Helper()
	strp := func(s string) *string { return &s }
	i32p := func(v int32) *int32 { return &v }
	opt := descriptorpb.FieldDescriptorProto_LABEL_OPTIONAL
	msgT := descriptorpb.FieldDescriptorProto_TYPE_MESSAGE
	intT := descriptorpb.FieldDescriptorProto_TYPE_INT32
	raw, err := proto.Marshal(&descriptorpb.FileDescriptorSet{File: []*descriptorpb.FileDescriptorProto{{
		Name:    strp("node.proto"),
		Package: strp("audit"),
		Syntax:  strp("proto3"),
		MessageType: []*descriptorpb.DescriptorProto{{
			Name: strp("Node"),
			Field: []*descriptorpb.FieldDescriptorProto{
				{Name: strp("next"), Number: i32p(1), Label: &opt, Type: &msgT, TypeName: strp(".audit.Node")},
				{Name: strp("v"), Number: i32p(2), Label: &opt, Type: &intT},
			},
		}},
	}}})
	if err != nil {
		t.Fatal(err)
	}
	s, err := Load(raw)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	typ, err := s.Message("audit.Node")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(typ.Close)
	return typ
}

// Cyclic model graphs (and trees nested past the cap) used to recurse in
// the C-core converter without bound; both directions now stop at
// MaxDepth like the pure-Go converter.
func TestConvertDepthCap(t *testing.T) {
	typ := dynNodeType(t)
	meta := dynNodeMeta()

	cyc := &dynNode{}
	cyc.Next = cyc
	if _, err := typ.ImportModel(cyc, meta); !errors.Is(err, codec.ErrDepth) {
		t.Fatalf("cyclic ImportModel err = %v, want ErrDepth", err)
	}

	root := typ.New()
	defer root.Close()
	cur := root
	for i := 0; i < 300; i++ {
		child, err := cur.NewMessage("next")
		if err != nil {
			t.Fatal(err)
		}
		cur = child
	}
	if err := ExportModel(root, &dynNode{}, meta); !errors.Is(err, codec.ErrDepth) {
		t.Fatalf("deep ExportModel err = %v, want ErrDepth", err)
	}
}
