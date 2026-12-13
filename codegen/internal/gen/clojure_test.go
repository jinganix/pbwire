package gen

import (
	"fmt"
	"strings"
	"testing"

	"pbwire-codegen/internal/model"

	"google.golang.org/protobuf/reflect/protoreflect"
)

func clojureTestFile() *model.File {
	return &model.File{
		Path:    "matrix3.proto",
		Package: "structtest",
		Prefix:  "Structtest",
		Messages: []model.Message{
			{
				Name: "Inner3",
				Full: "structtest.Inner3",
				Fields: []model.Field{
					{Name: "name", Lower: "name", Pascal: "Name", Number: 1, Kind: protoreflect.StringKind},
					{Name: "nums", Lower: "nums", Pascal: "Nums", Number: 2, Kind: protoreflect.Int32Kind, Repeated: true},
				},
			},
			{
				Name: "Outer3",
				Full: "structtest.Outer3",
				Fields: []model.Field{
					{Name: "title", Lower: "title", Pascal: "Title", Number: 1, Kind: protoreflect.StringKind},
					{Name: "inner", Lower: "inner", Pascal: "Inner", Number: 2, Kind: protoreflect.MessageKind, Message: "Structtest_Inner3", Full: "structtest.Inner3"},
					{Name: "junk", Lower: "junk", Pascal: "Junk", Number: 3, Kind: protoreflect.StringKind, Skip: "map entry from another file: use the dynamic API"},
					{Name: "titles", Lower: "titles", Pascal: "Titles", Number: 4, Kind: protoreflect.StringKind, Repeated: true},
					{Name: "dep", Lower: "dep", Pascal: "Dep", Number: 5, Kind: protoreflect.MessageKind, Message: "Xdep_DepMsg", Full: "xdep.DepMsg"},
					{Name: "deps", Lower: "deps", Pascal: "Deps", Number: 6, Kind: protoreflect.MessageKind, Message: "Xdep_DepMsg", Full: "xdep.DepMsg", Repeated: true},
					{Name: "siblings", Lower: "siblings", Pascal: "Siblings", Number: 7, Kind: protoreflect.MessageKind, Message: "Structtest_Inner3", Full: "structtest.Inner3", Repeated: true},
				},
			},
			{
				// A message-typed child that is not scalar-only: its own
				// positional arity still exists, so the -of! forms follow.
				Name: "Grand3",
				Full: "structtest.Grand3",
				Fields: []model.Field{
					{Name: "outers", Lower: "outers", Pascal: "Outers", Number: 1, Kind: protoreflect.MessageKind, Message: "Structtest_Outer3", Full: "structtest.Outer3", Repeated: true},
				},
			},
		},
	}
}

func clojureFileMap(t *testing.T, files []File) map[string]string {
	t.Helper()
	out := map[string]string{}
	for _, f := range files {
		out[f.Name] = f.Content
	}
	return out
}

// Default: models plus the schema namespace with eager loading.
func TestClojureFilesDefault(t *testing.T) {
	files, err := clojureFiles(clojureTestFile(), Options{Lang: "clojure", Model: true, Register: true, Registry: true})
	if err != nil {
		t.Fatal(err)
	}
	got := clojureFileMap(t, files)
	if len(got) != 2 {
		t.Fatalf("want models+meta files, got %v", keys(got))
	}
	models, ok := got["matrix3.clj"]
	if !ok {
		t.Fatalf("missing models file, got %v", keys(got))
	}
	if strings.Contains(models, "desc-bytes") || strings.Contains(models, "load-schema-bytes") {
		t.Error("models file must not embed the descriptor")
	}
	if !strings.Contains(models, "(def structtest-inner3-type (pb/message-type meta/schema") {
		t.Error("models resolve types through the meta namespace")
	}
	meta, ok := got["matrix3_meta.clj"]
	if !ok {
		t.Fatalf("missing meta file, got %v", keys(got))
	}
	for _, want := range []string{"(def schema (pb/load-schema-bytes desc-bytes))", "message-names", "defn preload"} {
		if !strings.Contains(meta, want) {
			t.Errorf("meta file misses %q", want)
		}
	}
}

// model=false leaves the schema namespace for dynamic-only users.
func TestClojureFilesNoModel(t *testing.T) {
	files, err := clojureFiles(clojureTestFile(), Options{Lang: "clojure", Model: false, Register: true, Registry: false})
	if err != nil {
		t.Fatal(err)
	}
	got := clojureFileMap(t, files)
	if len(got) != 1 {
		t.Fatalf("want meta file only, got %v", keys(got))
	}
	if _, ok := got["matrix3_meta.clj"]; !ok {
		t.Fatalf("missing meta file, got %v", keys(got))
	}
}

// register=false delays type resolution until init-schema runs.
func TestClojureFilesManualRegister(t *testing.T) {
	files, err := clojureFiles(clojureTestFile(), Options{Lang: "clojure", Model: true, Register: false, Registry: true})
	if err != nil {
		t.Fatal(err)
	}
	got := clojureFileMap(t, files)
	models := got["matrix3.clj"]
	if !strings.Contains(models, "(def structtest-inner3-type (delay") {
		t.Error("register=false must delay type resolution")
	}
	if !strings.Contains(models, "@structtest-inner3-type") {
		t.Error("register=false dereferences the delay at use")
	}
	meta := got["matrix3_meta.clj"]
	if !strings.Contains(meta, "call init-schema first") {
		t.Error("register=false must fail loudly")
	}
}

// registry=false drops the name list and preload; the loader stays.
func TestClojureFilesNoRegistry(t *testing.T) {
	files, err := clojureFiles(clojureTestFile(), Options{Lang: "clojure", Model: true, Register: true, Registry: false})
	if err != nil {
		t.Fatal(err)
	}
	meta := clojureFileMap(t, files)["matrix3_meta.clj"]
	if strings.Contains(meta, "message-names") || strings.Contains(meta, "defn preload") {
		t.Error("registry=false must drop the list")
	}
	if !strings.Contains(meta, "load-schema-bytes") {
		t.Error("loader stays without the registry")
	}
}

// Builder-mirror shape: direct per-field mutation over the live Message,
// the same calling convention as protobuf-java Builders from Clojure.
func TestClojureBuilderShape(t *testing.T) {
	files, err := clojureFiles(clojureTestFile(), Options{Lang: "clojure", Model: true, Register: true, Registry: true})
	if err != nil {
		t.Fatal(err)
	}
	src := clojureFileMap(t, files)["matrix3.clj"]
	for _, want := range []string{
		"(:import (java.util Base64) Message))",
		"(defn new-structtest-inner3",
		"(defn set-structtest-inner3-name!",
		"[^Message m* ^String v] (if (nil? v) (.clear m* (int 1)) (.set m* (int 1) v))",
		"(defn add-structtest-inner3-nums!",
		"(.set m* (int 2) (long v))",
		"(defn add-structtest-outer3-titles!",
		"[^Message m* ^String v] (if (nil? v)",
		"(pb/fill-message! (.newMessage m* (int 5)) v)",
		"(pb/fill-message! (.newMessage m* (int 6)) v)",
		"(fn? v) (v (.newMessage m* (int 6)))",
		"([^Message m* name nums]",
		"(defn set-structtest-outer3-inner-of!",
		"[^Message m* name nums]",
		"(defn add-all-structtest-inner3-nums!",
		"[^Message m* xs] (doseq [x xs] (add-structtest-inner3-nums! m* x)) m*)",
		"(defn add-structtest-outer3-siblings-of!",
		"[^Message m* name nums]",
		"(defn fill-structtest-inner3!",
		"(doseq [x nums] (add-structtest-inner3-nums! m* x))",
		"(defn encode-structtest-inner3!",
		"[^Message m*] (try (pb/encode-message m*) (finally (pb/close! m*)))",
		"(defn set-structtest-outer3-inner!",
		"(.newMessage m* (int 2))",
		// existing map API untouched:
		"(defn encode-structtest-inner3 [m] (pb/encode structtest-inner3-type m))",
	} {
		if !strings.Contains(src, want) {
			t.Errorf("builder shape misses %q", want)
		}
	}
	if strings.Contains(src, "set-structtest-outer3-junk!") {
		t.Error("skipped fields must not get set-! fns")
	}
}

func TestClojureBuilderNoBareFill(t *testing.T) {
	files, err := clojureFiles(clojureTestFile(), Options{Lang: "clojure", Model: true, Register: true, Registry: true})
	if err != nil {
		t.Fatal(err)
	}
	src := clojureFileMap(t, files)["matrix3.clj"]
	if strings.Contains(src, "(fill-! (.newMessage") {
		t.Error("cross-file message fields must not emit a bare fill-! call")
	}
}

func TestClojureBuilderNoPositionalForCrossFile(t *testing.T) {
	files, err := clojureFiles(clojureTestFile(), Options{Lang: "clojure", Model: true, Register: true, Registry: true})
	if err != nil {
		t.Fatal(err)
	}
	src := clojureFileMap(t, files)["matrix3.clj"]
	for _, want := range []string{
		"set-structtest-outer3-dep-of!",
		"add-structtest-outer3-deps-of!",
		"fill-structtest-outer3-dep",
	} {
		if strings.Contains(src, want) {
			t.Errorf("cross-file message fields must not get positional fns, found %q", want)
		}
	}
}

func TestClojurePositionalArityGate(t *testing.T) {
	mk := func(n int) *model.Message {
		m := &model.Message{Name: "Big", Full: "structtest.Big"}
		for i := 0; i < n; i++ {
			m.Fields = append(m.Fields, model.Field{
				Name:   fmt.Sprintf("f%d", i+1),
				Number: int32(i + 1), Kind: protoreflect.Int32Kind,
			})
		}
		return m
	}
	for _, c := range []struct {
		n  int
		ok bool
	}{{0, false}, {1, false}, {2, true}, {19, true}, {20, false}, {21, false}} {
		if _, ok := clojurePositionalParams(mk(c.n)); ok != c.ok {
			t.Errorf("%d fields: positional arity = %v, want %v", c.n, ok, c.ok)
		}
	}
	params, ok := clojurePositionalParams(mk(19))
	want := "f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 f13 f14 f15 f16 f17 f18 f19"
	if !ok || params != want {
		t.Errorf("19 fields: params = %q, want %q", params, want)
	}
	// Skipped fields get no fns, so they neither count nor appear.
	skipped := mk(1)
	skipped.Fields = append(skipped.Fields, model.Field{Name: "gone", Number: 2, Kind: protoreflect.StringKind, Skip: "map entry: dynamic API"})
	if _, ok := clojurePositionalParams(skipped); ok {
		t.Error("skipped fields must not count toward the positional arity")
	}
	// Outside the gate the fallback is the map-only fill: one arity, the
	// plain docstring, no second param vector.
	one, big := mk(1), mk(20)
	one.Name, one.Full = "One", "p.One"
	big.Name, big.Full = "Big", "p.Big"
	files, err := clojureFiles(&model.File{Path: "big.proto", Package: "p", Prefix: "P", Messages: []model.Message{*one, *big}},
		Options{Lang: "clojure", Model: true, Register: true})
	if err != nil {
		t.Fatal(err)
	}
	src := clojureFileMap(t, files)["big.clj"]
	for _, want := range []string{
		"\"Fills a mutable p.One from a map, schema order; nil clears.\"",
		"\"Fills a mutable p.Big from a map, schema order; nil clears.\"",
	} {
		if !strings.Contains(src, want) {
			t.Errorf("map-only fill misses %q", want)
		}
	}
	if strings.Contains(src, "([^Message m* {:keys") {
		t.Error("a message outside the 2..19 gate must not declare a second arity")
	}
}

// The -of! forms exist exactly when the child's own fill-! takes positional
// args, message-typed fields included, and every -of! param list is the
// child's fill param list: no hole between the two shapes.
func TestClojurePositionalGateMatchesChildOf(t *testing.T) {
	files, err := clojureFiles(clojureTestFile(), Options{Lang: "clojure", Model: true, Register: true, Registry: true})
	if err != nil {
		t.Fatal(err)
	}
	src := clojureFileMap(t, files)["matrix3.clj"]
	for _, want := range []string{
		"([^Message m* {:keys [name nums]}] (fill-structtest-inner3! m* name nums))",
		"(defn set-structtest-outer3-inner-of!\n  [^Message m* name nums] (fill-structtest-inner3! (.newMessage m* (int 2)) name nums) m*)",
		"(defn add-structtest-outer3-siblings-of!\n  [^Message m* name nums] (fill-structtest-inner3! (.newMessage m* (int 7)) name nums) m*)",
		// Outer3 itself holds message fields (and cross-file ones), so its
		// own fill-! keeps a positional arity; the -of! that calls it must
		// exist too, with the same params and the skipped field dropped.
		"(defn add-structtest-grand3-outers-of!\n  [^Message m* title inner titles dep deps siblings] (fill-structtest-outer3! (.newMessage m* (int 1)) title inner titles dep deps siblings) m*)",
	} {
		if !strings.Contains(src, want) {
			t.Errorf("positional shape misses %q", want)
		}
	}
}

// A field named m would shadow the message param inside the fill arities and
// silently turn the form into a no-op, so the builder names that param m*:
// no proto identifier can be m*.
func TestClojureFieldNamedM(t *testing.T) {
	f := &model.File{
		Path: "hasm.proto", Package: "p", Prefix: "P",
		Messages: []model.Message{
			{
				Name: "HasM", Full: "p.HasM",
				Fields: []model.Field{
					{Name: "m", Lower: "m", Pascal: "M", Number: 1, Kind: protoreflect.Int32Kind},
					{Name: "b", Lower: "b", Pascal: "B", Number: 2, Kind: protoreflect.StringKind},
				},
			},
			{
				Name: "Holder", Full: "p.Holder",
				Fields: []model.Field{
					{Name: "child", Lower: "child", Pascal: "Child", Number: 1, Kind: protoreflect.MessageKind, Message: "P_HasM", Full: "p.HasM"},
				},
			},
		},
	}
	files, err := clojureFiles(f, Options{Lang: "clojure", Model: true, Register: true})
	if err != nil {
		t.Fatal(err)
	}
	src := clojureFileMap(t, files)["hasm.clj"]
	for _, want := range []string{
		"(defn set-p-hasm-m!\n  [^Message m* v] (if (nil? v) (.clear m* (int 1)) (.set m* (int 1) (long v))) m*)",
		"([^Message m* {:keys [m b]}] (fill-p-hasm! m* m b))",
		"([^Message m* m b]\n   (set-p-hasm-m! m* m)",
		"(defn set-p-holder-child-of!\n  [^Message m* m b] (fill-p-hasm! (.newMessage m* (int 1)) m b) m*)",
	} {
		if !strings.Contains(src, want) {
			t.Errorf("field named m breaks the builder shape, misses %q", want)
		}
	}
}
