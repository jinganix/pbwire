package cgen_test

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"pbwire-c-plugin/internal/cgen"
	"pbwire-c-plugin/internal/core"
	"pbwire-c-plugin/internal/testutil"

	"google.golang.org/protobuf/reflect/protodesc"
	"google.golang.org/protobuf/reflect/protoreflect"
	"google.golang.org/protobuf/types/descriptorpb"
)

// Each golden file is a pinned generated header the C example/tests build
// against. Generator output must match it byte for byte; the addressbook
// header also proves the proto3-optional and implicit-enum fixes, via the
// matrix protos that need both.
// TestRecurHeadersCompile proves the shapes the pinned headers miss: a
// recursive message, a forward reference, and a member typed from another
// file. All three need a declaration that only exists after the fix (a
// forward typedef, and a table emitted before the table that names it).
func TestRecurHeadersCompile(t *testing.T) {
	cc, err := exec.LookPath("cc")
	if err != nil {
		t.Skip("cc not installed")
	}
	root := testutil.RepoRoot()
	req, err := testutil.LoadRequest(filepath.Join(root, "bindings", "c", "plugin",
		"testdata", "c", "recur", "test.dump"))
	if err != nil {
		t.Fatal(err)
	}
	ctx, err := core.NewRequestContext(req)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	for _, fd := range ctx.Descriptors {
		name, out, err := cgen.Generate(fd)
		if err != nil {
			t.Fatalf("%s: %v", fd.Path(), err)
		}
		if err := os.WriteFile(filepath.Join(dir, name), []byte(out), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	cmd := exec.Command(cc, "-fsyntax-only", "-std=c99", "-Wall", "-Wextra", "-Werror",
		"-pedantic", "-I", dir, "-I", filepath.Join(root, "bindings", "c", "runtime"),
		"-I", filepath.Join(root, "include"), filepath.Join(dir, "recur.h"))
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("generated header does not compile: %v\n%s", err, out)
	}
}

func int32Field(name string, num int32, label descriptorpb.FieldDescriptorProto_Label) *descriptorpb.FieldDescriptorProto {
	return &descriptorpb.FieldDescriptorProto{
		Name:   protoString(name),
		Number: protoInt32(num),
		Label:  &label,
		Type:   descriptorpb.FieldDescriptorProto_TYPE_INT32.Enum(),
	}
}

func protoString(s string) *string { return &s }
func protoInt32(i int32) *int32    { return &i }

func newFile(t *testing.T, fdp *descriptorpb.FileDescriptorProto) protoreflect.FileDescriptor {
	t.Helper()
	fd, err := protodesc.NewFile(fdp, nil)
	if err != nil {
		t.Fatalf("build descriptor: %v", err)
	}
	return fd
}

/* Mutually recursive messages: neither table order works without a
 * declaration of the other, so the header must declare both tables
 * (with their final sizes) before either definition. */
func TestMutualRecursionHeaderCompiles(t *testing.T) {
	cc, err := exec.LookPath("cc")
	if err != nil {
		t.Skip("cc not installed")
	}
	msgField := func(name, typeName string, num int32) *descriptorpb.FieldDescriptorProto {
		opt := descriptorpb.FieldDescriptorProto_LABEL_OPTIONAL
		return &descriptorpb.FieldDescriptorProto{
			Name: protoString(name), Number: protoInt32(num), Label: &opt,
			Type:     descriptorpb.FieldDescriptorProto_TYPE_MESSAGE.Enum(),
			TypeName: protoString(typeName),
		}
	}
	fd := newFile(t, &descriptorpb.FileDescriptorProto{
		Name: protoString("mut.proto"), Package: protoString("mut"),
		Syntax: protoString("proto3"),
		MessageType: []*descriptorpb.DescriptorProto{
			{Name: protoString("Alpha"), Field: []*descriptorpb.FieldDescriptorProto{msgField("b", ".mut.Beta", 1)}},
			{Name: protoString("Beta"), Field: []*descriptorpb.FieldDescriptorProto{msgField("a", ".mut.Alpha", 1), int32Field("x", 2, descriptorpb.FieldDescriptorProto_LABEL_OPTIONAL)}},
		},
	})
	name, out, err := cgen.Generate(fd)
	if err != nil {
		t.Fatalf("generate: %v", err)
	}
	dir := t.TempDir()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, []byte(out), 0o644); err != nil {
		t.Fatal(err)
	}
	root := testutil.RepoRoot()
	cmd := exec.Command(cc, "-fsyntax-only", "-std=c99", "-Wall", "-Wextra", "-Werror",
		"-pedantic", "-I", dir, "-I", filepath.Join(root, "bindings", "c", "runtime"),
		"-I", filepath.Join(root, "include"), path)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("mutually recursive header does not compile: %v\n%s", err, out)
	}
	/* The same header must compile as C++17 too (bindings/cpp includes the
	 * generated headers from .cc files): the tentative definitions used
	 * for C are ill-formed there, so the tables use extern-inline forward
	 * declarations plus inline definitions. */
	if cxx, err := exec.LookPath("c++"); err == nil {
		use := filepath.Join(dir, "use.cc")
		if err := os.WriteFile(use, []byte("#include \""+name+"\"\nint main() { return 0; }\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command(cxx, "-fsyntax-only", "-std=c++17", "-Wall", "-Wextra", "-Werror",
			"-I", dir, "-I", filepath.Join(root, "bindings", "c", "runtime"),
			"-I", filepath.Join(root, "include"), use)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("mutually recursive header does not compile as C++: %v\n%s", err, out)
		}
	}
}

/* A message named M_kind_u next to M's oneof `kind` is legal C: the union
 * type is m_kind_u and the message type is m_kind_u_t. Generate must not
 * reject it by comparing the suffix-stripped base names. */
func TestUnionNameBesideMessage(t *testing.T) {
	oneofField := int32Field("n", 1, descriptorpb.FieldDescriptorProto_LABEL_OPTIONAL)
	oneofField.OneofIndex = protoInt32(0)
	fd := newFile(t, &descriptorpb.FileDescriptorProto{
		Name: protoString("fu.proto"), Package: protoString("fu"),
		Syntax: protoString("proto3"),
		MessageType: []*descriptorpb.DescriptorProto{
			{Name: protoString("M"), Field: []*descriptorpb.FieldDescriptorProto{oneofField},
				OneofDecl: []*descriptorpb.OneofDescriptorProto{{Name: protoString("kind")}}},
			{Name: protoString("M_kind_u"), Field: []*descriptorpb.FieldDescriptorProto{
				int32Field("v", 1, descriptorpb.FieldDescriptorProto_LABEL_OPTIONAL)}},
		},
	})
	if _, _, err := cgen.Generate(fd); err != nil {
		t.Fatalf("valid M_kind_u beside M oneof kind rejected: %v", err)
	}
}

/* A field named has_x (or n_y) collides with the has_/n_ peer the
 * generator emits for x (or y): Generate must reject it instead of
 * emitting a header with a duplicate struct member. */
func TestMemberCollisionRejected(t *testing.T) {
	fd := newFile(t, &descriptorpb.FileDescriptorProto{
		Name: protoString("coll.proto"), Package: protoString("coll"),
		Syntax: protoString("proto2"),
		MessageType: []*descriptorpb.DescriptorProto{
			{Name: protoString("M"), Field: []*descriptorpb.FieldDescriptorProto{
				int32Field("x", 1, descriptorpb.FieldDescriptorProto_LABEL_OPTIONAL),
				int32Field("has_x", 2, descriptorpb.FieldDescriptorProto_LABEL_OPTIONAL),
			}},
		},
	})
	if _, _, err := cgen.Generate(fd); err == nil {
		t.Fatal("expected Generate to reject the has_x member collision")
	}
}

func TestGoldens(t *testing.T) {
	cases := []struct {
		dump string // testdata dir holding the replayed test.dump
		name string // expected output file name
		want string // pinned header, relative to the repo root
	}{
		{"addressbook", "addressbook.h", filepath.Join("bindings", "c", "examples", "gen", "addressbook.h")},
		{"matrix3", "matrix3.h", filepath.Join("bindings", "c", "tests", "gen", "matrix3.h")},
		{"matrix2", "matrix2.h", filepath.Join("bindings", "c", "tests", "gen", "matrix2.h")},
		{"maptest", "maptest.h", filepath.Join("bindings", "c", "tests", "gen", "maptest.h")},
		{"grouptest", "grouptest.h", filepath.Join("bindings", "c", "tests", "gen", "grouptest.h")},
		{"oneoftest", "oneoftest.h", filepath.Join("bindings", "c", "tests", "gen", "oneoftest.h")},
		{"extensiontest", "extensiontest.h", filepath.Join("bindings", "c", "tests", "gen", "extensiontest.h")},
		/* Self-reference, forward reference, and a type from another file:
		 * none of the pinned headers above exercise those shapes. */
		{"recur", "recur.h", filepath.Join("bindings", "c", "plugin", "testdata", "c", "recur", "recur.h")},
		{"recur", "dep.h", filepath.Join("bindings", "c", "plugin", "testdata", "c", "recur", "dep.h")},
	}
	for _, tc := range cases {
		t.Run(tc.dump, func(t *testing.T) {
			req, err := testutil.LoadRequest(filepath.Join(testutil.RepoRoot(),
				"bindings", "c", "plugin", "testdata", "c", tc.dump, "test.dump"))
			if err != nil {
				t.Fatal(err)
			}
			ctx, err := core.NewRequestContext(req)
			if err != nil {
				t.Fatal(err)
			}
			/* The fixture may generate more than one header (a cross-file
			 * type); compare the one this case names. */
			var got string
			for _, fd := range ctx.Descriptors {
				n, body, err := cgen.Generate(fd)
				if err != nil {
					t.Fatalf("%s: %v", fd.Path(), err)
				}
				if n == tc.name {
					got = body
				}
			}
			if got == "" {
				t.Fatalf("%s: no generated file named %q", tc.dump, tc.name)
			}
			if err != nil {
				t.Fatal(err)
			}
			want, err := testutil.ReadFile(tc.want)
			if err != nil {
				t.Fatal(err)
			}
			if !testutil.GoldenEqual(got, want) {
				t.Fatalf("generated output differs from %s; run `make -C bindings/c/plugin regen-recur` and inspect the diff", tc.want)
			}
		})
	}
}
