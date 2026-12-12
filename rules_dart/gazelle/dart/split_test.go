package dart

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/bazelbuild/bazel-gazelle/rule"
)

func sf(p string, imports []string, parts []string, partOf string) scannedFile {
	f := scannedFile{Path: p, Dart: true, Parts: parts, PartOf: partOf}
	for _, u := range imports {
		f.Imports = append(f.Imports, classifyURI(u))
	}
	return f
}

func TestRefPath(t *testing.T) {
	for _, c := range []struct{ from, uri, want string }{
		{"lib/src/a.dart", "b.dart", "lib/src/b.dart"},
		{"lib/src/a.dart", "../c.dart", "lib/c.dart"},
		{"lib/src/a.dart", "package:app/x/y.dart", "lib/x/y.dart"},
		{"lib/src/a.dart", "package:other/x.dart", ""},
		{"lib/src/a.dart", "dart:io", ""},
	} {
		if got := refPath(c.from, c.uri, "app"); got != c.want {
			t.Errorf("refPath(%q, %q) = %q, want %q", c.from, c.uri, got, c.want)
		}
	}
}

func TestSplitPackagePartsTravelWithTheirLibrary(t *testing.T) {
	p := newSplitPackage("app", []scannedFile{
		sf("lib/a.dart", []string{"b.dart"}, []string{"a.g.dart"}, ""),
		sf("lib/a.g.dart", nil, nil, "a.dart"),
		sf("lib/b.dart", []string{"dart:io"}, nil, ""),
		sf("lib/c.dart", []string{"a.g.dart"}, nil, ""), // names the part: an edge to its library
		// The owner does not list this one, but it says `part of`.
		sf("lib/d_part.dart", nil, nil, "d.dart"),
		sf("lib/d.dart", nil, nil, ""),
	})
	if want := []string{"lib/a.dart", "lib/b.dart", "lib/c.dart", "lib/d.dart"}; !reflect.DeepEqual(p.libs, want) {
		t.Fatalf("libraries %v, want %v", p.libs, want)
	}
	if want := []string{"lib/a.dart", "lib/a.g.dart"}; !reflect.DeepEqual(p.members[0], want) {
		t.Errorf("members of a: %v", p.members[0])
	}
	if p.units[0].Files != 2 {
		t.Errorf("a has %d files", p.units[0].Files)
	}
	if !reflect.DeepEqual(p.units[0].Deps, []int{1}) {
		t.Errorf("a deps %v", p.units[0].Deps)
	}
	if !reflect.DeepEqual(p.units[2].Deps, []int{0}) {
		t.Errorf("c deps %v", p.units[2].Deps)
	}
	if !reflect.DeepEqual(p.members[3], []string{"lib/d.dart", "lib/d_part.dart"}) {
		t.Errorf("members of d: %v", p.members[3])
	}
}

func TestSplitPackageConditionalAlternatesAreEdges(t *testing.T) {
	p := newSplitPackage("app", []scannedFile{
		sf("lib/client.dart", []string{"stub.dart", "io_impl.dart", "web_impl.dart"}, nil, ""),
		sf("lib/stub.dart", nil, nil, ""),
		sf("lib/io_impl.dart", nil, nil, ""),
		sf("lib/web_impl.dart", nil, nil, ""),
	})
	if len(p.units[0].Deps) != 3 {
		t.Fatalf("client deps %v", p.units[0].Deps)
	}
}

func TestParseDirectivesReadsPartOfAndAlternates(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "a.dart")
	src := "part of 'lib.dart';\nimport 'a.dart'\n    if (dart.library.io) 'b.dart'\n    if (dart.library.html) 'c.dart';\nexport 'd.dart';\npart 'e.dart';\n"
	if err := os.WriteFile(file, []byte(src), 0o644); err != nil {
		t.Fatal(err)
	}
	d, err := parseDartDirectives(file)
	if err != nil {
		t.Fatal(err)
	}
	if d.PartOf != "lib.dart" || len(d.Imports) != 4 || !reflect.DeepEqual(d.Parts, []string{"e.dart"}) {
		t.Errorf("%+v", d)
	}
}

func TestSplitLimitDirective(t *testing.T) {
	for in, want := range map[string]int{"2000": 2000, " 50 ": 50, "off": 0, "0": 0} {
		if got := parseSplitLimit(in, ""); got != want {
			t.Errorf("parseSplitLimit(%q) = %d, want %d", in, got, want)
		}
	}
}

func TestPubspecLanguageVersion(t *testing.T) {
	for in, want := range map[string]string{
		"name: a\nenvironment:\n  sdk: ^3.13.0\n":            "3.13",
		"name: a\nenvironment:\n  sdk: \">=3.4.0 <4.0.0\"\n": "3.4",
		"name: a\nenvironment:\n  flutter: any\n":            "",
		"name: a\nsdk: 1.2\n":                                "",
	} {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "pubspec.yaml"), []byte(in), 0o644); err != nil {
			t.Fatal(err)
		}
		if got := pubspecLanguageVersion(dir); got != want {
			t.Errorf("%q: got %q, want %q", in, got, want)
		}
	}
}

func TestModuleSlug(t *testing.T) {
	p := &splitPackage{}
	for want, files := range map[string][]string{
		"models_user": {"lib/src/models/user/a.dart", "lib/src/models/user/b.dart", "lib/src/x.dart"},
		"a":           {"lib/b.dart", "lib/a.dart"},
		"api":         {"lib/src/api/a.dart"},
	} {
		if got := p.moduleSlug(files); got != want {
			t.Errorf("slug %v = %q, want %q", files, got, want)
		}
	}
}

func TestModuleSpecsFollowTheModulesSources(t *testing.T) {
	f := rule.EmptyFile("BUILD.bazel", "")
	meta := rule.NewRule("dart_package_metadata", "core_package")
	meta.SetAttr("package_name", "core")
	meta.Insert(f)
	m := rule.NewRule("dart_library", "core_a")
	m.SetAttr("srcs", []string{"lib/a.dart", "lib/src/b.dart"})
	m.SetAttr("package", ":core_package")
	m.SetAttr("tags", []string{splitTag})
	m.Insert(f)
	var got []string
	for _, s := range moduleSpecs(m, f) {
		got = append(got, s.Imp)
	}
	if want := []string{"core/a.dart", "core/src/b.dart"}; !reflect.DeepEqual(got, want) {
		t.Errorf("specs %v, want %v", got, want)
	}
	m.SetAttr("tags", []string{"other"})
	if len(moduleSpecs(m, f)) != 0 {
		t.Error("a library that is not a split module has no module specs")
	}
}
