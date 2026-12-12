package dart

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// DartImport represents a parsed Dart import statement.
type DartImport struct {
	URI        string // The import URI (e.g., "package:foo/bar.dart", "dart:core")
	IsPackage  bool   // True if package: import
	IsDartSDK  bool   // True if dart: import
	IsRelative bool   // True if relative import (no scheme)
	Package    string // Package name for package: imports
	Path       string // Path within package (e.g., "bar.dart")
}

var importRe = regexp.MustCompile(`^\s*(?:import|export)\s+['"](.+?)['"]`)

// partRe matches a `part '<uri>';` directive. `part of` is not matched: its
// URI does not follow `part` directly.
var partRe = regexp.MustCompile(`^\s*part\s+['"](.+?)['"]`)

// partOfRe matches `part of '<uri>';`. The `part of name;` form names a
// library, not a file, and does not match.
var partOfRe = regexp.MustCompile(`^\s*part\s+of\s+['"](.+?)['"]`)

// condLineRe detects continuation lines: indented "if (" clauses.
var condLineRe = regexp.MustCompile(`^\s+if\s*\(`)

// condURIRe extracts URIs from "if (condition) 'uri'" clauses.
var condURIRe = regexp.MustCompile(`if\s*\([^)]+\)\s+['"](.+?)['"]`)

// classifyURI parses a URI string into a classified DartImport.
func classifyURI(uri string) DartImport {
	imp := DartImport{URI: uri}
	if strings.HasPrefix(uri, "dart:") {
		imp.IsDartSDK = true
	} else if strings.HasPrefix(uri, "package:") {
		imp.IsPackage = true
		rest := strings.TrimPrefix(uri, "package:")
		parts := strings.SplitN(rest, "/", 2)
		imp.Package = parts[0]
		if len(parts) > 1 {
			imp.Path = parts[1]
		}
	} else {
		imp.IsRelative = true
		imp.Path = uri
	}
	return imp
}

// ParseDartFile extracts import/export URIs from a Dart source file,
// including conditional import/export branch URIs.
func ParseDartFile(path string) ([]DartImport, error) {
	imports, _, err := parseDartSource(path)
	return imports, err
}

// parseDartSource returns a Dart file's import and export URIs (as
// ParseDartFile) and the URIs of its `part` directives.
func parseDartSource(path string) ([]DartImport, []string, error) {
	d, err := parseDartDirectives(path)
	return d.Imports, d.Parts, err
}

// dartDirectives is what one read of a Dart file yields.
type dartDirectives struct {
	Imports []DartImport // imports and exports, with every conditional alternate
	Parts   []string     // URIs of its `part` directives
	PartOf  string       // URI of its `part of '<uri>'` directive, "" when it has none
}

// parseDartDirectives reads a Dart file once for its imports, exports, parts
// and part-of.
func parseDartDirectives(path string) (dartDirectives, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return dartDirectives{}, err
	}
	lines := strings.Split(string(data), "\n")
	var imports []DartImport
	var parts []string
	partOf := ""

	for i := 0; i < len(lines); i++ {
		line := lines[i]
		if po := partOfRe.FindStringSubmatch(line); po != nil {
			partOf = po[1]
			continue
		}
		if pm := partRe.FindStringSubmatch(line); pm != nil {
			parts = append(parts, pm[1])
			continue
		}
		m := importRe.FindStringSubmatch(line)
		if m == nil {
			continue
		}
		// Primary URI
		imports = append(imports, classifyURI(m[1]))

		// Conditional URIs on the same line (single-line form)
		for _, cm := range condURIRe.FindAllStringSubmatch(line, -1) {
			imports = append(imports, classifyURI(cm[1]))
		}

		// Lookahead: consume indented "if (...)" continuation lines
		for i+1 < len(lines) && condLineRe.MatchString(lines[i+1]) {
			i++
			for _, cm := range condURIRe.FindAllStringSubmatch(lines[i], -1) {
				imports = append(imports, classifyURI(cm[1]))
			}
		}
	}
	return dartDirectives{Imports: imports, Parts: parts, PartOf: partOf}, nil
}

// ParsePubspecName reads pubspec.yaml in dir and returns the package name,
// or "" if not found.
func ParsePubspecName(dir string) string {
	data, err := os.ReadFile(filepath.Join(dir, "pubspec.yaml"))
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(line, "name:") {
			name := strings.TrimSpace(strings.TrimPrefix(line, "name:"))
			name = strings.Trim(name, "\"'")
			return name
		}
	}
	return ""
}

// FindPubspecName walks up from dir toward the repo root looking for
// pubspec.yaml. rel is the workspace-relative path of dir; it bounds the
// upward search so we never look above the repo root.
func FindPubspecName(dir string, rel string) string {
	current := dir
	remaining := rel
	for {
		if name := ParsePubspecName(current); name != "" {
			return name
		}
		if remaining == "" || remaining == "." {
			break
		}
		remaining = filepath.Dir(remaining)
		if remaining == "." {
			remaining = ""
		}
		current = filepath.Dir(current)
	}
	return ""
}

// DartFileInfo holds metadata about a Dart source file.
type DartFileInfo struct {
	Path    string       // Relative path from package root
	Imports []DartImport // Parsed imports
	Parts   []string     // URIs of its `part` directives
}

// ParseDartDir scans a directory for Dart files and parses their imports.
func ParseDartDir(dir string, files []string) ([]DartFileInfo, error) {
	var result []DartFileInfo
	for _, name := range files {
		if !strings.HasSuffix(name, ".dart") {
			continue
		}
		fullPath := filepath.Join(dir, name)
		imports, parts, err := parseDartSource(fullPath)
		if err != nil {
			continue // Skip files that can't be parsed
		}
		result = append(result, DartFileInfo{
			Path:    name,
			Imports: imports,
			Parts:   parts,
		})
	}
	return result, nil
}
