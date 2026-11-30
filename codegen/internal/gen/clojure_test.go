package gen

import (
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
		"[^Message m ^String v] (if (nil? v) (.clear m (int 1)) (.set m (int 1) v))",
		"(defn add-structtest-inner3-nums!",
		"(.set m (int 2) (long v))",
		"(defn add-structtest-outer3-titles!",
		"[^Message m ^String v] (if (nil? v)",
		"(pb/fill-message! (.newMessage m (int 5)) v)",
		"(pb/fill-message! (.newMessage m (int 6)) v)",
		"(fn? v) (v (.newMessage m (int 6)))",
		"(defn fill-structtest-inner3!",
		"(doseq [x nums] (add-structtest-inner3-nums! m x))",
		"(defn encode-structtest-inner3!",
		"[^Message m] (try (pb/encode-message m) (finally (pb/close! m)))",
		"(defn set-structtest-outer3-inner!",
		"(.newMessage m (int 2))",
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
