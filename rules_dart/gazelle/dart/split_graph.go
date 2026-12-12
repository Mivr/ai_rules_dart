package dart

// The graph half of `# gazelle:dart_split_limit`: given the libraries of one
// Dart package and the imports between them, cut them into modules.
//
// A library is a file with its `part` files. A module is a union of whole
// strongly connected components of the library graph, so the module graph has
// no cycle (Bazel would refuse one). Modules are filled in dependency order up
// to a file limit; a component larger than the limit is one module. With the
// modules of an earlier run (`prior`), a library stays where it was unless that
// breaks the limit or the acyclic module graph.
//
// Nothing here reads files or Gazelle types, so it runs on plain ints and is
// tested on a synthetic 20,000-library graph.

import (
	"container/heap"
	"fmt"
	"sort"
)

// splitUnit is one Dart library with its parts, the smallest thing a module
// holds.
type splitUnit struct {
	Dir   int   // rank of its directory among the package's directories, in sorted order
	Files int   // the library file plus its parts
	Deps  []int // units it imports or exports; any order, repeats and itself allowed
}

// splitPlan is a cut of the units into modules.
type splitPlan struct {
	Module   []int // module of each unit
	Inherits []int // per module: the prior module whose identity it keeps, or -1
}

// tarjanSCC returns the strongly connected component of each node and the
// number of components. It is iterative, so a 20,000-node chain does not grow
// the call stack. Components are numbered in the order they complete, which
// puts a component after every component it points to.
func tarjanSCC(adj [][]int) ([]int, int) {
	type frame struct{ v, next int }
	n := len(adj)
	index := make([]int, n)
	low := make([]int, n)
	comp := make([]int, n)
	for i := range index {
		index[i], comp[i] = -1, -1
	}
	var stack []int
	var work []frame
	counter, ncomp := 0, 0
	visit := func(v int) {
		index[v], low[v] = counter, counter
		counter++
		stack = append(stack, v)
		work = append(work, frame{v, 0})
	}
	for s := 0; s < n; s++ {
		if index[s] >= 0 {
			continue
		}
		visit(s)
		for len(work) > 0 {
			f := &work[len(work)-1]
			v := f.v
			if f.next < len(adj[v]) {
				w := adj[v][f.next]
				f.next++
				if index[w] < 0 {
					visit(w)
				} else if comp[w] < 0 && index[w] < low[v] {
					low[v] = index[w]
				}
				continue
			}
			work = work[:len(work)-1]
			if len(work) > 0 {
				if p := work[len(work)-1].v; low[v] < low[p] {
					low[p] = low[v]
				}
			}
			if low[v] != index[v] {
				continue
			}
			for {
				w := stack[len(stack)-1]
				stack = stack[:len(stack)-1]
				comp[w] = ncomp
				if w == v {
					break
				}
			}
			ncomp++
		}
	}
	return comp, ncomp
}

// compGraph is the condensation of the library graph: one node per component.
type compGraph struct {
	n       int
	comp    []int   // component of each unit
	members [][]int // units of each component, ascending
	size    []int   // files of each component
	first   []int   // smallest unit of each component
	dir     []int   // directory of the first unit
	deps    [][]int // distinct other components each one points to
	rev     [][]int // distinct components pointing to each one
}

func newCompGraph(units []splitUnit) *compGraph {
	adj := make([][]int, len(units))
	for i, u := range units {
		adj[i] = u.Deps
	}
	comp, nc := tarjanSCC(adj)
	g := &compGraph{
		n: nc, comp: comp,
		members: make([][]int, nc), size: make([]int, nc), first: make([]int, nc), dir: make([]int, nc),
		deps: make([][]int, nc), rev: make([][]int, nc),
	}
	for i, u := range units {
		c := comp[i]
		if len(g.members[c]) == 0 {
			g.first[c], g.dir[c] = i, u.Dir
		}
		g.members[c] = append(g.members[c], i)
		g.size[c] += u.Files
	}
	for c := 0; c < nc; c++ {
		seen := map[int]bool{}
		for _, i := range g.members[c] {
			for _, d := range units[i].Deps {
				if dc := comp[d]; dc != c && !seen[dc] {
					seen[dc] = true
					g.deps[c] = append(g.deps[c], dc)
				}
			}
		}
		sort.Ints(g.deps[c])
		for _, dc := range g.deps[c] {
			g.rev[dc] = append(g.rev[dc], c)
		}
	}
	return g
}

// compHeap is a min-heap of components by their first unit.
type compHeap struct {
	items []int
	first []int
}

func (h *compHeap) Len() int           { return len(h.items) }
func (h *compHeap) Less(i, j int) bool { return h.first[h.items[i]] < h.first[h.items[j]] }
func (h *compHeap) Swap(i, j int)      { h.items[i], h.items[j] = h.items[j], h.items[i] }
func (h *compHeap) Push(x any)         { h.items = append(h.items, x.(int)) }
func (h *compHeap) Pop() any {
	x := h.items[len(h.items)-1]
	h.items = h.items[:len(h.items)-1]
	return x
}

// order returns the components, each after the components it points to. Among
// the components that are ready it takes the next one of the directory it just
// placed, then the one with the smallest first unit, so a directory stays
// together as far as the imports allow and the order does not depend on map or
// hash order.
func (g *compGraph) order() []int {
	waiting := make([]int, g.n)
	all := &compHeap{first: g.first}
	byDir := map[int]*compHeap{}
	done := make([]bool, g.n)
	ready := func(c int) {
		heap.Push(all, c)
		h := byDir[g.dir[c]]
		if h == nil {
			h = &compHeap{first: g.first}
			byDir[g.dir[c]] = h
		}
		heap.Push(h, c)
	}
	for c := 0; c < g.n; c++ {
		waiting[c] = len(g.deps[c])
		if waiting[c] == 0 {
			ready(c)
		}
	}
	pop := func(h *compHeap) int {
		for h != nil && h.Len() > 0 {
			if c := heap.Pop(h).(int); !done[c] {
				return c
			}
		}
		return -1
	}
	out := make([]int, 0, g.n)
	last := -1
	for len(out) < g.n {
		c := pop(byDir[last])
		if c < 0 {
			c = pop(all)
		}
		done[c] = true
		out = append(out, c)
		last = g.dir[c]
		for _, p := range g.rev[c] {
			if waiting[p]--; waiting[p] == 0 {
				ready(p)
			}
		}
	}
	return out
}

// fill cuts comps, taken in order, into consecutive modules of at most limit
// files (a component over the limit is a module of its own). At a change of
// directory it starts a new module when the module is at least half full and
// the whole directory would not fit in the rest of it, so a directory stays in
// one module when the cut allows. It returns each component's module and the
// module count.
func (g *compGraph) fill(comps []int, dirFiles []int, limit int) (map[int]int, int) {
	mod := make(map[int]int, len(comps))
	cur, count, last := 0, 0, -1
	for _, c := range comps {
		d := g.dir[c]
		cut := cur > 0 && cur+g.size[c] > limit
		if !cut && cur > 0 && d != last && cur >= limit/2 && dirFiles[d] <= limit && cur+dirFiles[d] > limit {
			cut = true
		}
		if cut {
			count++
			cur = 0
		}
		mod[c] = count
		cur += g.size[c]
		last = d
	}
	if len(comps) > 0 {
		count++
	}
	return mod, count
}

// planModules cuts units into modules of at most limit files. prior holds, per
// unit, the id of the module it was in on an earlier run, or -1; ids are small
// non-negative integers.
func planModules(units []splitUnit, prior []int, limit int) (splitPlan, error) {
	if limit < 1 {
		return splitPlan{}, fmt.Errorf("split limit %d is not positive", limit)
	}
	g := newCompGraph(units)
	order := g.order()
	df := directoryFiles(units)
	nPrior, fresh := 0, 0
	for _, p := range prior {
		if p+1 > nPrior {
			nPrior = p + 1
		}
		if p < 0 {
			fresh++
		}
	}
	// With a quarter of the libraries new, most of the old cut is gone anyway:
	// cut afresh (the old modules' names are then not kept).
	if nPrior == 0 || fresh*4 > len(units) {
		mod, n := g.fill(order, df, limit)
		in := make([]int, n)
		for i := range in {
			in[i] = -1
		}
		return g.finish(units, order, mod, in), nil
	}
	s := newSticky(g, units, prior, nPrior, limit)
	s.placeNew(order)
	if err := s.repair(); err != nil {
		return splitPlan{}, err
	}
	s.resplit(order, df)
	if err := s.repair(); err != nil {
		return splitPlan{}, err
	}
	return s.plan(units, order), nil
}

// finish numbers the modules in the order their first component appears and
// returns the plan. mod maps component to module; inherits is indexed by the
// module ids of mod.
func (g *compGraph) finish(units []splitUnit, order []int, mod map[int]int, inherits []int) splitPlan {
	dense := map[int]int{}
	var in []int
	for _, c := range order {
		m := mod[c]
		if _, ok := dense[m]; !ok {
			dense[m] = len(dense)
			in = append(in, inherits[m])
		}
	}
	p := splitPlan{Module: make([]int, len(units)), Inherits: in}
	for c := 0; c < g.n; c++ {
		for _, i := range g.members[c] {
			p.Module[i] = dense[mod[c]]
		}
	}
	return p
}

// sticky is a cut that starts from an earlier run's modules.
type sticky struct {
	g      *compGraph
	limit  int
	nPrior int
	parent []int       // union-find over module ids; the smaller id is the root
	modOf  []int       // module id of each component, -1 until placed
	files  map[int]int // files per module root
	dirMod map[int]map[int]int
	// rank orders the modules so that a module's dependencies rank lower (modules
	// in one cycle share a rank); it lets placeNew skip the cycle search when an
	// edge points down the order. rankDirty says an edge or module went in that
	// the order does not cover.
	rank      map[int]int
	rankDirty bool
}

func newSticky(g *compGraph, units []splitUnit, prior []int, nPrior, limit int) *sticky {
	s := &sticky{g: g, limit: limit, nPrior: nPrior, parent: make([]int, nPrior), modOf: make([]int, g.n),
		files: map[int]int{}, dirMod: map[int]map[int]int{}}
	for i := range s.parent {
		s.parent[i] = i
	}
	for c := 0; c < g.n; c++ {
		s.modOf[c] = -1
		for _, u := range g.members[c] {
			if p := prior[u]; p >= 0 {
				if s.modOf[c] < 0 {
					s.modOf[c] = p
				} else {
					s.union(s.modOf[c], p)
				}
			}
		}
	}
	s.recount()
	return s
}

func (s *sticky) find(m int) int {
	for s.parent[m] != m {
		s.parent[m] = s.parent[s.parent[m]]
		m = s.parent[m]
	}
	return m
}

func (s *sticky) union(a, b int) {
	a, b = s.find(a), s.find(b)
	if a == b {
		return
	}
	if b < a {
		a, b = b, a
	}
	s.parent[b] = a
}

func (s *sticky) mod(c int) int { return s.find(s.modOf[c]) }

// recount rebuilds the file and directory counts of the placed components.
func (s *sticky) recount() {
	s.files = map[int]int{}
	s.dirMod = map[int]map[int]int{}
	for c := 0; c < s.g.n; c++ {
		if s.modOf[c] >= 0 {
			s.note(c)
		}
	}
}

func (s *sticky) note(c int) {
	m := s.mod(c)
	s.files[m] += s.g.size[c]
	if s.dirMod[s.g.dir[c]] == nil {
		s.dirMod[s.g.dir[c]] = map[int]int{}
	}
	s.dirMod[s.g.dir[c]][m] += s.g.size[c]
}

// quotient returns the module graph of the placed components.
func (s *sticky) quotient() map[int]map[int]bool {
	q := map[int]map[int]bool{}
	for c := 0; c < s.g.n; c++ {
		if s.modOf[c] < 0 {
			continue
		}
		for _, d := range s.g.deps[c] {
			if s.modOf[d] >= 0 {
				addEdge(q, s.mod(c), s.mod(d))
			}
		}
	}
	return q
}

func addEdge(q map[int]map[int]bool, a, b int) bool {
	if a == b || q[a][b] {
		return false
	}
	if q[a] == nil {
		q[a] = map[int]bool{}
	}
	q[a][b] = true
	return true
}

// onCycle reports whether module m can reach itself in q.
func onCycle(q map[int]map[int]bool, m int) bool {
	seen := map[int]bool{}
	stack := []int{m}
	for len(stack) > 0 {
		v := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		for w := range q[v] {
			if w == m {
				return true
			}
			if !seen[w] {
				seen[w] = true
				stack = append(stack, w)
			}
		}
	}
	return false
}

// placeNew puts every component that no earlier module holds into a module:
// one of its directory's, then one of its dependencies', then one of its
// importers', taking the first that has room and adds no cycle; else a module
// of its own (repair merges it if that closes a cycle).
func (s *sticky) placeNew(order []int) {
	q := s.quotient()
	s.rankModules(q)
	for _, c := range order {
		if s.modOf[c] >= 0 {
			continue
		}
		if s.rankDirty {
			s.rankModules(q)
		}
		var deps, imps []int
		for _, d := range s.g.deps[c] {
			deps = append(deps, s.mod(d))
		}
		for _, p := range s.g.rev[c] {
			if s.modOf[p] >= 0 {
				imps = append(imps, s.mod(p))
			}
		}
		chosen := -1
		for _, m := range s.candidates(c, deps, imps) {
			if s.files[m]+s.g.size[c] > s.limit {
				continue
			}
			if s.rankOK(m, deps, imps) {
				for _, d := range deps {
					addEdge(q, m, d)
				}
				for _, p := range imps {
					addEdge(q, p, m)
				}
				chosen = m
				break
			}
			var added [][2]int
			for _, d := range deps {
				if addEdge(q, m, d) {
					added = append(added, [2]int{m, d})
				}
			}
			for _, p := range imps {
				if addEdge(q, p, m) {
					added = append(added, [2]int{p, m})
				}
			}
			if !onCycle(q, m) {
				chosen = m
				s.rankDirty = true
				break
			}
			for _, e := range added {
				delete(q[e[0]], e[1])
			}
		}
		if chosen < 0 {
			chosen = len(s.parent)
			s.parent = append(s.parent, chosen)
			for _, d := range deps {
				addEdge(q, chosen, d)
			}
			for _, p := range imps {
				addEdge(q, p, chosen)
			}
			s.rankDirty = true
		}
		s.modOf[c] = chosen
		s.note(c)
	}
}

// rankModules numbers the modules of q so that dependencies come first.
func (s *sticky) rankModules(q map[int]map[int]bool) {
	idx := map[int]int{}
	var mods []int
	add := func(m int) {
		if _, ok := idx[m]; !ok {
			idx[m] = len(mods)
			mods = append(mods, m)
		}
	}
	for _, m := range sortedInts(s.files) {
		add(m)
	}
	for _, a := range sortedIntsAdj(q) {
		add(a)
		for _, b := range sortedIntsSet(q[a]) {
			add(b)
		}
	}
	adj := make([][]int, len(mods))
	for a, bs := range q {
		for b := range bs {
			adj[idx[a]] = append(adj[idx[a]], idx[b])
		}
	}
	comp, _ := tarjanSCC(adj)
	s.rank = make(map[int]int, len(mods))
	for i, m := range mods {
		s.rank[m] = comp[i]
	}
	s.rankDirty = false
}

func sortedInts(m map[int]int) []int {
	out := make([]int, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Ints(out)
	return out
}

func sortedIntsAdj(m map[int]map[int]bool) []int {
	out := make([]int, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Ints(out)
	return out
}

func sortedIntsSet(m map[int]bool) []int {
	out := make([]int, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Ints(out)
	return out
}

// rankOK reports whether putting a component with dependencies in deps' modules
// and importers in imps' modules into m keeps every edge pointing down the
// rank order, so no cycle can form. A module of the same rank as another (a
// cycle, or unranked) says no.
func (s *sticky) rankOK(m int, deps, imps []int) bool {
	rm, ok := s.rank[m]
	if !ok {
		return false
	}
	for _, d := range deps {
		if d != m {
			if rd, ok := s.rank[d]; !ok || rd >= rm {
				return false
			}
		}
	}
	for _, p := range imps {
		if p != m {
			if rp, ok := s.rank[p]; !ok || rp <= rm {
				return false
			}
		}
	}
	return true
}

// candidates lists the modules to try for a new component, best first.
func (s *sticky) candidates(c int, deps, imps []int) []int {
	var out []int
	seen := map[int]bool{}
	add := func(m int) {
		if !seen[m] {
			seen[m] = true
			out = append(out, m)
		}
	}
	same := s.dirMod[s.g.dir[c]]
	var mods []int
	for m := range same {
		mods = append(mods, m)
	}
	sort.Slice(mods, func(i, j int) bool {
		if same[mods[i]] != same[mods[j]] {
			return same[mods[i]] > same[mods[j]]
		}
		return mods[i] < mods[j]
	})
	for _, m := range mods {
		add(m)
	}
	sort.Ints(deps)
	sort.Ints(imps)
	for _, m := range deps {
		add(m)
	}
	for _, m := range imps {
		add(m)
	}
	return out
}

// repair merges modules until the module graph has no cycle.
func (s *sticky) repair() error {
	for pass := 0; pass < 8; pass++ {
		q := s.quotient()
		var mods []int
		idx := map[int]int{}
		for m := range s.files {
			mods = append(mods, m)
		}
		sort.Ints(mods)
		for i, m := range mods {
			idx[m] = i
		}
		adj := make([][]int, len(mods))
		for a, bs := range q {
			for b := range bs {
				adj[idx[a]] = append(adj[idx[a]], idx[b])
			}
		}
		comp, nc := tarjanSCC(adj)
		if nc == len(mods) {
			return nil
		}
		first := map[int]int{}
		for i, m := range mods {
			if f, ok := first[comp[i]]; ok {
				s.union(f, m)
			} else {
				first[comp[i]] = m
			}
		}
		s.recount()
	}
	return fmt.Errorf("the module graph still has a cycle after 8 merge passes")
}

// resplit cuts a module that holds more than the limit, because merges or new
// files grew it, into chunks in dependency order. The first chunk keeps the
// module's identity.
func (s *sticky) resplit(order []int, dirFiles []int) {
	byMod := map[int][]int{}
	for _, c := range order {
		byMod[s.mod(c)] = append(byMod[s.mod(c)], c)
	}
	var roots []int
	for m, comps := range byMod {
		if s.files[m] > s.limit && len(comps) > 1 {
			roots = append(roots, m)
		}
	}
	sort.Ints(roots)
	for _, m := range roots {
		chunk, n := s.g.fill(byMod[m], dirFiles, s.limit)
		ids := make([]int, n)
		ids[0] = m
		for i := 1; i < n; i++ {
			ids[i] = len(s.parent)
			s.parent = append(s.parent, ids[i])
		}
		for _, c := range byMod[m] {
			s.modOf[c] = ids[chunk[c]]
		}
	}
	s.recount()
}

func (s *sticky) plan(units []splitUnit, order []int) splitPlan {
	mod := map[int]int{}
	inherits := make([]int, len(s.parent))
	for i := range inherits {
		inherits[i] = -1
		if i < s.nPrior {
			inherits[i] = i
		}
	}
	for c := 0; c < s.g.n; c++ {
		mod[c] = s.mod(c)
	}
	return s.g.finish(units, order, mod, inherits)
}

// directoryFiles returns the files of each directory, indexed by directory rank.
func directoryFiles(units []splitUnit) []int {
	var df []int
	for _, u := range units {
		for len(df) <= u.Dir {
			df = append(df, 0)
		}
		df[u.Dir] += u.Files
	}
	return df
}
