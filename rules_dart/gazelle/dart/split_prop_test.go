package dart

import (
	"fmt"
	"math/rand"
	"reflect"
	"sort"
	"testing"
)

type propFile struct {
	dir   int
	files int
	deps  map[string]bool
}

type propWorld struct {
	f    map[string]*propFile
	next int
	// module name of each file's library from the previous run
	mod   map[string]string
	names []string // sorted module names of the previous run
	nm    int
}

func (w *propWorld) units() ([]string, []splitUnit) {
	keys := make([]string, 0, len(w.f))
	for k := range w.f {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		a, b := w.f[keys[i]], w.f[keys[j]]
		if a.dir != b.dir {
			return a.dir < b.dir
		}
		return keys[i] < keys[j]
	})
	idx := map[string]int{}
	for i, k := range keys {
		idx[k] = i
	}
	rank := map[int]int{}
	var ds []int
	for _, k := range keys {
		ds = append(ds, w.f[k].dir)
	}
	for _, d := range ds {
		if _, ok := rank[d]; !ok {
			rank[d] = len(rank)
		}
	}
	us := make([]splitUnit, len(keys))
	for i, k := range keys {
		f := w.f[k]
		us[i] = splitUnit{Dir: rank[f.dir], Files: f.files}
		var dd []string
		for d := range f.deps {
			dd = append(dd, d)
		}
		sort.Strings(dd)
		for _, d := range dd {
			if j, ok := idx[d]; ok {
				us[i].Deps = append(us[i].Deps, j)
			}
		}
	}
	return keys, us
}

func propCheck(t *testing.T, tag string, us []splitUnit, plan splitPlan, limit int) {
	t.Helper()
	nm := len(plan.Inherits)
	size := make([]int, nm)
	adj := make([][]int, nm)
	for i, u := range us {
		size[plan.Module[i]] += u.Files
		for _, d := range u.Deps {
			if plan.Module[d] != plan.Module[i] {
				adj[plan.Module[i]] = append(adj[plan.Module[i]], plan.Module[d])
			}
		}
	}
	if _, n := tarjanSCC(adj); n != nm {
		t.Fatalf("%s: CYCLE in module graph", tag)
	}
	g := newCompGraph(us)
	cnt := make([]int, nm)
	for c := 0; c < g.n; c++ {
		cnt[plan.Module[g.members[c][0]]]++
	}
	seen := map[int]bool{}
	for m := 0; m < nm; m++ {
		if size[m] == 0 {
			t.Fatalf("%s: empty module", tag)
		}
		if size[m] > limit && cnt[m] > 1 {
			t.Errorf("%s: module %d size %d > %d with %d comps", tag, m, size[m], limit, cnt[m])
		}
		if in := plan.Inherits[m]; in >= 0 {
			if seen[in] {
				t.Fatalf("%s: duplicate inherit %d", tag, in)
			}
			seen[in] = true
		}
	}
}

func (w *propWorld) run(t *testing.T, tag string, limit int) {
	keys, us := w.units()
	prior := make([]int, len(keys))
	for i, k := range keys {
		prior[i] = -1
		if m, ok := w.mod[k]; ok {
			for id, n := range w.names {
				if n == m {
					prior[i] = id
				}
			}
		}
	}
	plan, err := planModules(us, prior, limit)
	if err != nil {
		t.Fatalf("%s: %v", tag, err)
	}
	propCheck(t, tag, us, plan, limit)
	plan2, _ := planModules(us, prior, limit)
	if !reflect.DeepEqual(plan, plan2) {
		t.Fatalf("%s: nondeterministic", tag)
	}
	// names
	nn := make([]string, len(plan.Inherits))
	var all []string
	for m, in := range plan.Inherits {
		if in >= 0 {
			nn[m] = w.names[in]
		} else {
			w.nm++
			nn[m] = fmt.Sprintf("m%05d", w.nm)
		}
		all = append(all, nn[m])
	}
	sort.Strings(all)
	w.names = all
	w.mod = map[string]string{}
	for i, k := range keys {
		w.mod[k] = nn[plan.Module[i]]
	}
}

func (w *propWorld) add(rng *rand.Rand, ndir int, pCycle float64) {
	w.next++
	k := fmt.Sprintf("f%05d", w.next)
	f := &propFile{dir: rng.Intn(ndir), files: 1 + rng.Intn(2), deps: map[string]bool{}}
	var ks []string
	for kk := range w.f {
		ks = append(ks, kk)
	}
	sort.Strings(ks)
	for j := 0; j < rng.Intn(4) && len(ks) > 0; j++ {
		f.deps[ks[rng.Intn(len(ks))]] = true
	}
	w.f[k] = f
	if rng.Float64() < pCycle && len(ks) > 0 {
		w.f[ks[rng.Intn(len(ks))]].deps[k] = true
	}
}

// TestRandomEdits applies random edits (new files, new imports that close cycles,
// deletions, moves, renames, limit changes) to a package and checks every plan:
// the module graph is acyclic, no module is over the limit unless it is one
// cycle, an old module name goes to one module only, and a run is deterministic.
func TestRandomEdits(t *testing.T) {
	for seed := int64(0); seed < 300; seed++ {
		rng := rand.New(rand.NewSource(seed))
		limit := 3 + rng.Intn(12)
		ndir := 1 + rng.Intn(8)
		pc := []float64{0, 0.02, 0.05, 0.3, 0.8}[rng.Intn(5)]
		w := &propWorld{f: map[string]*propFile{}, mod: map[string]string{}}
		for i := 0; i < 20+rng.Intn(200); i++ {
			w.add(rng, ndir, pc)
		}
		w.run(t, fmt.Sprintf("seed%d fresh", seed), limit)
		for step := 0; step < 25; step++ {
			var ks []string
			for k := range w.f {
				ks = append(ks, k)
			}
			sort.Strings(ks)
			op := rng.Intn(7)
			tag := fmt.Sprintf("seed%d step%d op%d limit%d", seed, step, op, limit)
			switch op {
			case 0, 1:
				for i := 0; i < 1+rng.Intn(5); i++ {
					w.add(rng, ndir, pc)
				}
			case 2: // add random import edges (may close cycles)
				for i := 0; i < 1+rng.Intn(4); i++ {
					a, b := ks[rng.Intn(len(ks))], ks[rng.Intn(len(ks))]
					w.f[a].deps[b] = true
				}
			case 3: // delete files
				for i := 0; i < 1+rng.Intn(5) && len(w.f) > 3; i++ {
					k := ks[rng.Intn(len(ks))]
					delete(w.f, k)
					delete(w.mod, k)
				}
			case 4: // move files between dirs
				for i := 0; i < 1+rng.Intn(6); i++ {
					w.f[ks[rng.Intn(len(ks))]].dir = rng.Intn(ndir)
				}
			case 5: // rename: new key, same edges, no prior
				k := ks[rng.Intn(len(ks))]
				w.next++
				nk := fmt.Sprintf("f%05d", w.next)
				w.f[nk] = w.f[k]
				delete(w.f, k)
				delete(w.mod, k)
				for _, f := range w.f {
					if f.deps[k] {
						delete(f.deps, k)
						f.deps[nk] = true
					}
				}
			case 6: // change limit
				limit = 2 + rng.Intn(15)
			}
			w.run(t, tag, limit)
		}
	}
}
