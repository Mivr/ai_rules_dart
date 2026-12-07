package dart

// `# gazelle:dart_split_limit N`: write a Dart package as several
// `dart_library` modules of at most N files, not one library per directory.
//
// The directive turns the mode on for the package (the directory of a
// `pubspec.yaml`) and below it; `off` or `0` turns it off again. The package's
// own BUILD file then holds every rule of its lib/, bin/ and test/, as with code
// generation (build_runner.go), and a directory below it that has a BUILD file
// of its own is left out. What is written, and why it is correct, is in
// split_graph.go: modules are unions of whole library cycles, in dependency
// order, so the module graph has no cycle. Without the directive nothing
// here runs.
//
// The rules:
//
//	dart_package_metadata  <pkg>_package   the package's name and language version, stated once
//	dart_library           <pkg>_<dir>...  one per module, with `srcs`, `package` and its `deps`
//	dart_library           <pkg>           no sources; depends on every module, for other packages
//	dart_binary, dart_test                 as without the directive, plus deps on the modules they import
//
// The modules carry the tag `dart_split_module`, which is how a later run finds
// them: it keeps each library in the module it was in unless that breaks the
// limit or the acyclic module graph, and removes a module that has become empty.

import (
	"log"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"github.com/bazelbuild/bazel-gazelle/config"
	"github.com/bazelbuild/bazel-gazelle/label"
	"github.com/bazelbuild/bazel-gazelle/language"
	"github.com/bazelbuild/bazel-gazelle/resolve"
	"github.com/bazelbuild/bazel-gazelle/rule"
)

const (
	splitLimitDirective = "dart_split_limit"
	splitTag            = "dart_split_module"
)

// parseSplitLimit reads the directive's value: a number of files, or off.
func parseSplitLimit(value, rel string) int {
	v := strings.TrimSpace(value)
	if v == buildRunnerOff || v == "0" {
		return 0
	}
	n, err := strconv.Atoi(v)
	if err != nil || n < 0 {
		log.Fatalf("dart: %s: # gazelle:%s %q: want the most files of a module (a positive number), or off",
			rootLabel(rel), splitLimitDirective, value)
	}
	return n
}

func splitLimitOf(c *config.Config) int {
	if c.Exts == nil {
		return 0
	}
	n, _ := c.Exts[splitLimitDirective].(int)
	return n
}

// generateSplitPackage handles a directory of a Dart package in split mode. It
// returns false for a directory it leaves to the per-directory rules.
func generateSplitPackage(args language.GenerateArgs) (language.GenerateResult, bool) {
	limit := splitLimitOf(args.Config)
	if limit == 0 {
		return language.GenerateResult{}, false
	}
	root, ok := dartPackageRoot(args.Config.RepoRoot, args.Rel)
	if !ok {
		return language.GenerateResult{}, false
	}
	if args.Rel != root {
		if _, inside := codegenScope(root, args.Rel); !inside || args.File != nil || splitBetween(root, args.Rel) {
			return language.GenerateResult{}, false
		}
		return language.GenerateResult{}, true
	}
	pkgName := libraryName(args.Rel, args.Dir, args.Config)
	files, splitDirs := scanPackage(args)
	for _, d := range sortedKeys(splitDirs) {
		log.Printf("dart: %s: %s has a BUILD file, so the split rules of %s leave its files out. "+
			"Delete that BUILD file to include them.", rootLabel(args.Rel), d, rootLabel(args.Rel))
	}
	return splitRules(args, limit, pkgName, files), true
}

// warnSplitIgnored says why a package with a `dart_split_limit` is written
// whole: its code generation (build_runner.go) takes it first.
func warnSplitIgnored(args language.GenerateArgs) {
	if root, ok := dartPackageRoot(args.Config.RepoRoot, args.Rel); ok && root == args.Rel && splitLimitOf(args.Config) > 0 {
		log.Printf("dart: %s: # gazelle:%s is ignored, because the package has code generation "+
			"(dart_build_runner), which writes its rules as one library. Add `# gazelle:%s off` to split it.",
			rootLabel(args.Rel), splitLimitDirective, buildRunnerDirective)
	}
}

func sortedKeys(m map[string]bool) []string {
	var out []string
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// splitPackage is the libraries of a package's lib/ and the imports between them.
type splitPackage struct {
	pkg     string
	byPath  map[string]scannedFile // every file of lib/, bin/ and test/
	libs    []string               // library files, by directory then path
	members [][]string             // the files of each library: itself, then its parts
	owner   map[string]string      // part file -> its library file
	unitOf  map[string]int         // file of lib/ -> its library's index
	units   []splitUnit
}

// refPath resolves a URI named in a file to a package-relative path, "" when
// it names something outside the package.
func refPath(from, uri, pkgName string) string {
	switch {
	case strings.HasPrefix(uri, "package:"):
		rest := strings.TrimPrefix(uri, "package:")
		if parts := strings.SplitN(rest, "/", 2); len(parts) == 2 && parts[0] == pkgName {
			return path.Join("lib", parts[1])
		}
		return ""
	case strings.Contains(uri, ":"):
		return ""
	}
	return path.Join(path.Dir(from), uri)
}

func newSplitPackage(pkgName string, files []scannedFile) *splitPackage {
	p := &splitPackage{pkg: pkgName, byPath: map[string]scannedFile{}, owner: map[string]string{}, unitOf: map[string]int{}}
	isLib := func(f scannedFile) bool {
		return f.Dart && !f.Split && strings.HasPrefix(f.Path, "lib/")
	}
	lib := map[string]scannedFile{}
	for _, f := range files {
		p.byPath[f.Path] = f
		if isLib(f) {
			lib[f.Path] = f
		}
	}
	for _, f := range files {
		if _, ok := lib[f.Path]; !ok {
			continue
		}
		for _, uri := range f.Parts {
			if t := refPath(f.Path, uri, pkgName); t != f.Path {
				if _, ok := lib[t]; ok {
					p.owner[t] = f.Path
				}
			}
		}
	}
	for _, f := range files {
		if t := refPath(f.Path, f.PartOf, pkgName); f.PartOf != "" && p.owner[f.Path] == "" && t != f.Path {
			if _, ok := lib[t]; ok {
				p.owner[f.Path] = t
			}
		}
	}
	for lp := range lib {
		if p.rep(lp) == lp {
			p.libs = append(p.libs, lp)
		}
	}
	p.sortLibs()
	p.addEdges(lib)
	return p
}

// rep returns the library a file belongs to: itself, or the library whose part
// it is.
func (p *splitPackage) rep(f string) string {
	for i := 0; i < 8; i++ {
		o, ok := p.owner[f]
		if !ok {
			return f
		}
		f = o
	}
	return f
}

func (p *splitPackage) sortLibs() {
	sort.Slice(p.libs, func(i, j int) bool {
		di, dj := path.Dir(p.libs[i]), path.Dir(p.libs[j])
		if di != dj {
			return di < dj
		}
		return p.libs[i] < p.libs[j]
	})
	for i, l := range p.libs {
		p.unitOf[l] = i
	}
}

// addEdges fills members and units: the parts of each library, its directory
// and the libraries it imports or exports (a part's imports count as its
// library's).
func (p *splitPackage) addEdges(lib map[string]scannedFile) {
	p.members = make([][]string, len(p.libs))
	p.units = make([]splitUnit, len(p.libs))
	dirRank := map[string]int{}
	var dirs []string
	for _, l := range p.libs {
		dirs = append(dirs, path.Dir(l))
	}
	for _, d := range dirs {
		if _, ok := dirRank[d]; !ok {
			dirRank[d] = len(dirRank)
		}
	}
	for i, l := range p.libs {
		p.members[i] = []string{l}
		p.units[i].Dir = dirRank[path.Dir(l)]
	}
	var parts []string
	for f := range lib {
		if r := p.rep(f); r != f {
			parts = append(parts, f)
		}
	}
	sort.Strings(parts)
	for _, f := range parts {
		i := p.unitOf[p.rep(f)]
		p.members[i] = append(p.members[i], f)
		p.unitOf[f] = i
	}
	for i, ms := range p.members {
		p.units[i].Files = len(ms)
		for _, f := range ms {
			for _, imp := range lib[f].Imports {
				if t, ok := p.unitOf[refPath(f, imp.URI, p.pkg)]; ok && refPath(f, imp.URI, p.pkg) != "" && t != i {
					p.units[i].Deps = append(p.units[i].Deps, t)
				}
			}
		}
	}
}

// existingModules returns the modules an earlier run wrote: name and files, by
// name.
func existingModules(f *rule.File) (names []string, srcs map[string][]string) {
	srcs = map[string][]string{}
	if f == nil {
		return nil, srcs
	}
	for _, r := range f.Rules {
		if r.Kind() != "dart_library" {
			continue
		}
		for _, t := range r.AttrStrings("tags") {
			if t == splitTag {
				names = append(names, r.Name())
				srcs[r.Name()] = r.AttrStrings("srcs")
			}
		}
	}
	sort.Strings(names)
	return names, srcs
}

// priorOf returns, per library, the id (an index into names) of the module that
// held it.
func (p *splitPackage) priorOf(names []string, srcs map[string][]string) []int {
	prior := make([]int, len(p.libs))
	for i := range prior {
		prior[i] = -1
	}
	for id, n := range names {
		for _, s := range srcs[n] {
			if i, ok := p.unitOf[s]; ok && p.libs[i] == s {
				prior[i] = id
			}
		}
	}
	return prior
}

var slugRe = regexp.MustCompile(`[^A-Za-z0-9_]+`)

// moduleSlug names a module after the directory most of its files are in,
// without the leading `lib/` and `src/`; the deepest directory on a tie.
func (p *splitPackage) moduleSlug(files []string) string {
	count := map[string]int{}
	for _, f := range files {
		count[path.Dir(f)]++
	}
	best, n := "", -1
	for _, d := range sortedKeysInt(count) {
		if count[d] > n || (count[d] == n && len(d) > len(best)) {
			best, n = d, count[d]
		}
	}
	s := strings.TrimPrefix(strings.TrimPrefix(best, "lib"), "/")
	s = strings.TrimPrefix(strings.TrimPrefix(s, "src"), "/")
	if s == "" {
		// Files directly in lib/ (or lib/src/): the first one's name.
		first := ""
		for _, f := range files {
			if path.Dir(f) == best && (first == "" || f < first) {
				first = f
			}
		}
		s = strings.TrimSuffix(path.Base(first), ".dart")
	}
	return slugRe.ReplaceAllString(s, "_")
}

func sortedKeysInt(m map[string]int) []string {
	var out []string
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// pubspecLanguageVersion returns the `<major>.<minor>` of the pubspec's
// `environment: sdk:` lower bound, "" when there is none.
func pubspecLanguageVersion(dir string) string {
	data, err := os.ReadFile(filepath.Join(dir, "pubspec.yaml"))
	if err != nil {
		return ""
	}
	sdk := regexp.MustCompile(`^\s+sdk:\s*['"]?[\^>=\s]*(\d+\.\d+)`)
	inEnv := false
	for _, line := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(line, "environment:") {
			inEnv = true
		} else if line != "" && line[0] != ' ' && line[0] != '\t' {
			inEnv = false
		}
		if m := sdk.FindStringSubmatch(line); inEnv && m != nil {
			return m[1]
		}
	}
	return ""
}

// splitRules writes the rules of a package in split mode.
func splitRules(args language.GenerateArgs, limit int, pkgName string, files []scannedFile) language.GenerateResult {
	p := newSplitPackage(pkgName, files)
	names, srcs := existingModules(args.File)
	plan, err := planModules(p.units, p.priorOf(names, srcs), limit)
	if err != nil {
		log.Fatalf("dart: %s: cannot split package %s: %v", rootLabel(args.Rel), pkgName, err)
	}
	var res language.GenerateResult
	meta, metaRule := p.metadata(args)
	if metaRule != nil {
		res.Gen = append(res.Gen, metaRule)
		res.Imports = append(res.Imports, nil)
	}
	mains := p.mainRules(args.Config)
	modFiles := make([][]string, len(plan.Inherits))
	for i, ms := range p.members {
		modFiles[plan.Module[i]] = append(modFiles[plan.Module[i]], ms...)
	}
	modName := make([]string, len(modFiles))
	kept := map[string]bool{}
	for m, in := range plan.Inherits {
		if in >= 0 {
			modName[m] = names[in]
			kept[names[in]] = true
		}
	}
	// A name is taken by any other rule of the file, and by a module that
	// stays. A module that goes (res.Empty below) frees its name, so a package
	// cut afresh does not get `_2` names that stick.
	taken := map[string]bool{pkgName: true, strings.TrimPrefix(meta, ":"): true}
	for _, m := range mains {
		taken[m.rule.Name()] = true
	}
	if args.File != nil {
		tagged := map[string]bool{}
		for _, n := range names {
			tagged[n] = !kept[n]
		}
		for _, r := range args.File.Rules {
			if !tagged[r.Name()] {
				taken[r.Name()] = true
			}
		}
	}
	for m := range modName {
		sort.Strings(modFiles[m])
		if modName[m] == "" {
			modName[m] = uniqueName(pkgName+"_"+p.moduleSlug(modFiles[m]), taken)
		}
	}
	modLabel := func(f string) string { return ":" + modName[plan.Module[p.unitOf[f]]] }
	var all []string
	for m := range modFiles {
		sort.Strings(modFiles[m])
		r := rule.NewRule("dart_library", modName[m])
		r.SetAttr("srcs", modFiles[m])
		r.SetAttr("package", meta)
		r.SetAttr("tags", []string{splitTag})
		r.SetAttr("visibility", []string{"//visibility:public"})
		imports := newImportSet(pkgName)
		for _, f := range modFiles[m] {
			imports.add(p.byPath[f])
			imports.local = append(imports.local, p.localDeps(f, modLabel, ":"+modName[m])...)
		}
		imports.local = uniqueSorted(imports.local)
		res.Gen = append(res.Gen, r)
		res.Imports = append(res.Imports, imports)
		all = append(all, ":"+modName[m])
	}
	umbrella := rule.NewRule("dart_library", pkgName)
	umbrella.SetAttr("visibility", []string{"//visibility:public"})
	u := newImportSet(pkgName)
	u.local = all
	res.Gen = append(res.Gen, umbrella)
	res.Imports = append(res.Imports, u)
	for _, m := range mains {
		for _, f := range m.reached {
			m.imports.local = append(m.imports.local, p.localDeps(f, modLabel, "")...)
		}
		m.imports.local = uniqueSorted(m.imports.local)
		res.Gen = append(res.Gen, m.rule)
		res.Imports = append(res.Imports, m.imports)
	}
	used := map[string]bool{}
	for _, n := range modName {
		used[n] = true
	}
	for _, n := range names {
		if !used[n] {
			res.Empty = append(res.Empty, rule.NewRule("dart_library", n))
		}
	}
	return res
}

func uniqueName(base string, taken map[string]bool) string {
	name := base
	for i := 2; taken[name]; i++ {
		name = base + "_" + strconv.Itoa(i)
	}
	taken[name] = true
	return name
}

func uniqueSorted(in []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, s := range in {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	sort.Strings(out)
	return out
}

// localDeps returns the module labels of the lib/ files that file f of the
// package names by import, export or part, except `self`.
func (p *splitPackage) localDeps(f string, modLabel func(string) string, self string) []string {
	var out []string
	sf := p.byPath[f]
	for _, imp := range sf.Imports {
		t := refPath(f, imp.URI, p.pkg)
		if _, ok := p.unitOf[t]; ok && t != "" {
			if l := modLabel(t); l != self {
				out = append(out, l)
			}
		}
	}
	return out
}

// metadata returns the label rules refer to the package by, and the
// `dart_package_metadata` to write: none when the directory declares one of its
// own.
func (p *splitPackage) metadata(args language.GenerateArgs) (string, *rule.Rule) {
	own := ":" + p.pkg + "_package"
	decl, _ := packageDeclLabel(args)
	if decl != "" && decl != own {
		return decl, nil
	}
	r := rule.NewRule("dart_package_metadata", p.pkg+"_package")
	r.SetAttr("package_name", p.pkg)
	if v := pubspecLanguageVersion(args.Dir); v != "" {
		r.SetAttr("language_version", v)
	}
	return own, r
}

type splitMain struct {
	rule    *rule.Rule
	imports *importSet
	reached []string // the main and the files it reaches, for their lib/ imports
}

// mainRules returns the `dart_binary` of each file of bin/ and the `dart_test`
// of each `_test.dart` of test/, as in a package with code generation.
func (p *splitPackage) mainRules(c *config.Config) []splitMain {
	var paths []string
	for f, sf := range p.byPath {
		if !sf.Split && sf.Dart && isMain(f) {
			paths = append(paths, f)
		}
	}
	sort.Strings(paths)
	var out []splitMain
	for _, f := range paths {
		kind, name, scope := "dart_binary", strings.TrimSuffix(path.Base(f), ".dart"), "bin/"
		if strings.HasPrefix(f, "test/") {
			kind, name, scope = "dart_test", strings.TrimSuffix(strings.TrimPrefix(f, "test/"), ".dart"), "test/"
		}
		if name == p.pkg {
			name += "_" + strings.TrimSuffix(scope, "/")
		}
		srcs, imports := reach(p.byPath[f], scope, p.pkg, p.byPath, map[string]bool{})
		imports.self = p.pkg
		r := rule.NewRule(kind, name)
		r.SetAttr("main", f)
		r.SetAttr("tags", []string{splitTag})
		if len(srcs) > 0 {
			r.SetAttr("srcs", srcs)
		}
		out = append(out, splitMain{rule: r, imports: imports, reached: append([]string{f}, srcs...)})
	}
	return out
}

// moduleSpecs indexes the libraries of a split module: `<pkg>/<path under
// lib/>` is the import spec of each file, so a `package:` import in another
// package resolves to the module that owns the file. The package name is the
// one the module's `dart_package_metadata` states.
func moduleSpecs(r *rule.Rule, f *rule.File) []resolve.ImportSpec {
	if f == nil || !hasTag(r, splitTag) {
		return nil
	}
	label := r.AttrString("package")
	pkg := ""
	for _, m := range f.Rules {
		if m.Kind() == "dart_package_metadata" && ":"+m.Name() == label {
			pkg = m.AttrString("package_name")
		}
	}
	if pkg == "" {
		return nil
	}
	var specs []resolve.ImportSpec
	for _, s := range r.AttrStrings("srcs") {
		if strings.HasPrefix(s, "lib/") {
			specs = append(specs, resolve.ImportSpec{Lang: dartName, Imp: pkg + "/" + strings.TrimPrefix(s, "lib/")})
		}
	}
	return specs
}

func hasTag(r *rule.Rule, tag string) bool {
	for _, t := range r.AttrStrings("tags") {
		if t == tag {
			return true
		}
	}
	return false
}

// resolveModules returns the labels of the modules that own the libraries of
// pkg that paths name, and whether some path has no module (the package is
// not split, or the file is not in a module).
func resolveModules(c *config.Config, ix *resolve.RuleIndex, pkg string, paths map[string]bool, from label.Label) ([]string, bool) {
	var out []string
	missing := false
	for _, p := range sortedKeys(paths) {
		found := false
		spec := resolve.ImportSpec{Lang: dartName, Imp: pkg + "/" + p}
		for _, m := range ix.FindRulesByImportWithConfig(c, spec, dartName) {
			if m.IsSelfImport(from) {
				continue
			}
			out = append(out, m.Label.Rel(from.Repo, from.Pkg).String())
			found = true
			break
		}
		missing = missing || !found
	}
	return uniqueSorted(out), missing
}

// removeSplitRules deletes what an earlier split run wrote in a package's BUILD
// file, when the split is off now: the modules and the binaries and tests
// (tagged), the umbrella and the metadata. The per-directory rules Gazelle
// writes next would otherwise sit beside them, two owners of the same files.
// It does nothing for a file without a tagged module.
func removeSplitRules(args language.GenerateArgs) {
	if args.File == nil || splitLimitOf(args.Config) != 0 {
		return
	}
	var modules []*rule.Rule
	for _, r := range args.File.Rules {
		if r.Kind() == "dart_library" && hasTag(r, splitTag) {
			modules = append(modules, r)
		}
	}
	if len(modules) == 0 {
		return
	}
	pkgName := libraryName(args.Rel, args.Dir, args.Config)
	for _, r := range args.File.Rules {
		umbrella := r.Kind() == "dart_library" && r.Name() == pkgName && len(r.AttrStrings("srcs")) == 0
		meta := r.Kind() == "dart_package_metadata" && r.Name() == pkgName+"_package"
		if hasTag(r, splitTag) || umbrella || meta {
			r.Delete()
		}
	}
	log.Printf("dart: %s: dart_split_limit is off, so the %d split modules, their binaries and tests, "+
		"the %s target and %s_package are removed; the per-directory rules replace them.",
		rootLabel(args.Rel), len(modules), pkgName, pkgName)
}
