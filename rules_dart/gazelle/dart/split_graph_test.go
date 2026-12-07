package dart

import (
	"fmt"
	"math/rand"
	"reflect"
	"runtime"
	"testing"
	"time"
)

// layered returns n units in dirs of perDir; unit i imports earlier units only.
func layered(n, perDir int) []splitUnit {
	units := make([]splitUnit, n)
	for i := range units {
		units[i] = splitUnit{Dir: i / perDir, Files: 1}
		if i > 0 {
			units[i].Deps = append(units[i].Deps, i/2)
		}
		if i > 3 {
			units[i].Deps = append(units[i].Deps, (i*7+3)%i)
		}
	}
	return units
}

// checkPlan fails the test unless every module is within limit (or one
// component), and the module graph has no cycle.
func checkPlan(t *testing.T, units []splitUnit, plan splitPlan, limit int) {
	t.Helper()
	nm := len(plan.Inherits)
	size := make([]int, nm)
	adj := make([][]int, nm)
	for i, u := range units {
		size[plan.Module[i]] += u.Files
		for _, d := range u.Deps {
			if plan.Module[d] != plan.Module[i] {
				adj[plan.Module[i]] = append(adj[plan.Module[i]], plan.Module[d])
			}
		}
	}
	if _, n := tarjanSCC(adj); n != nm {
		t.Fatalf("module graph has a cycle: %d modules, %d components", nm, n)
	}
	g := newCompGraph(units)
	for m, s := range size {
		if s > limit {
			multi := 0
			for c := 0; c < g.n; c++ {
				if plan.Module[g.members[c][0]] == m {
					multi++
				}
			}
			if multi > 1 {
				t.Errorf("module %d has %d files over the limit %d and %d components", m, s, limit, multi)
			}
		}
	}
}

func TestTarjanSCC(t *testing.T) {
	// 0 -> 1 -> 2 -> 0 is a cycle; 3 points into it; 4 stands alone.
	comp, n := tarjanSCC([][]int{{1}, {2}, {0}, {0}, {}})
	if n != 3 || comp[0] != comp[1] || comp[1] != comp[2] || comp[3] == comp[0] || comp[4] == comp[0] {
		t.Fatalf("comp=%v n=%d", comp, n)
	}
	if comp[3] < comp[0] {
		t.Errorf("a component must complete after the ones it points to: %v", comp)
	}
}

func TestPlanLayeredSplitsIntoSeveralModules(t *testing.T) {
	units := layered(100, 10)
	plan, err := planModules(units, noPrior(len(units)), 20)
	if err != nil {
		t.Fatal(err)
	}
	checkPlan(t, units, plan, 20)
	if len(plan.Inherits) < 5 {
		t.Errorf("100 files at limit 20 gave %d modules", len(plan.Inherits))
	}
}

func noPrior(n int) []int {
	p := make([]int, n)
	for i := range p {
		p[i] = -1
	}
	return p
}

func TestPlanCycleStaysInOneModule(t *testing.T) {
	// 0 <-> 1 <-> 2 across three directories, and 3 imports 0.
	units := []splitUnit{
		{Dir: 0, Files: 1, Deps: []int{1}},
		{Dir: 1, Files: 1, Deps: []int{2}},
		{Dir: 2, Files: 1, Deps: []int{0}},
		{Dir: 3, Files: 1, Deps: []int{0}},
	}
	plan, err := planModules(units, noPrior(4), 1)
	if err != nil {
		t.Fatal(err)
	}
	if plan.Module[0] != plan.Module[1] || plan.Module[1] != plan.Module[2] || plan.Module[3] == plan.Module[0] {
		t.Fatalf("modules %v", plan.Module)
	}
}

func TestPlanKeepsADirectoryTogether(t *testing.T) {
	// Four directories of three independent files each, limit 6: a cut falls
	// between directories, not inside one.
	var units []splitUnit
	for i := 0; i < 12; i++ {
		units = append(units, splitUnit{Dir: i / 3, Files: 1})
	}
	plan, err := planModules(units, noPrior(12), 6)
	if err != nil {
		t.Fatal(err)
	}
	for d := 0; d < 4; d++ {
		if plan.Module[3*d] != plan.Module[3*d+2] {
			t.Errorf("directory %d split: %v", d, plan.Module)
		}
	}
}

func priorOfPlan(p splitPlan) []int {
	out := make([]int, len(p.Module))
	for i, m := range p.Module {
		out[i] = m
	}
	return out
}

func moved(before, after splitPlan) int {
	// A library moved when the module it is in does not descend from its old one.
	n := 0
	for i := range before.Module {
		if after.Inherits[after.Module[i]] != before.Module[i] {
			n++
		}
	}
	return n
}

func TestPlanStickyAddedUnitMovesNothing(t *testing.T) {
	units := layered(100, 10)
	first, _ := planModules(units, noPrior(100), 20)
	// A new library in the last directory, importing unit 99.
	units = append(units, splitUnit{Dir: 9, Files: 1, Deps: []int{99}})
	prior := append(priorOfPlan(first), -1)
	second, err := planModules(units, prior, 20)
	if err != nil {
		t.Fatal(err)
	}
	checkPlan(t, units, second, 20)
	if m := moved(first, splitPlan{Module: second.Module[:100], Inherits: second.Inherits}); m != 0 {
		t.Errorf("%d libraries moved", m)
	}
}

func TestPlanStickyNewCycleMergesModules(t *testing.T) {
	units := layered(60, 10)
	first, _ := planModules(units, noPrior(60), 20)
	// The first unit now imports the last: one cycle through every unit.
	units[0].Deps = append(units[0].Deps, 59)
	second, err := planModules(units, priorOfPlan(first), 20)
	if err != nil {
		t.Fatal(err)
	}
	checkPlan(t, units, second, 20)
	// Everything that reaches both ends is one component, and so one module.
	g := newCompGraph(units)
	big := g.comp[0]
	for i := range units {
		if g.comp[i] == big && second.Module[i] != second.Module[0] {
			t.Fatalf("unit %d is in the cycle but not in its module", i)
		}
	}
}

func TestPlanStickyOversizeModuleIsResplit(t *testing.T) {
	units := layered(40, 10)
	first, _ := planModules(units, noPrior(40), 40)
	if len(first.Inherits) != 1 {
		t.Fatalf("want one module, got %d", len(first.Inherits))
	}
	second, err := planModules(units, priorOfPlan(first), 10)
	if err != nil {
		t.Fatal(err)
	}
	checkPlan(t, units, second, 10)
	if len(second.Inherits) < 4 {
		t.Errorf("got %d modules", len(second.Inherits))
	}
	kept := 0
	for _, in := range second.Inherits {
		if in == 0 {
			kept++
		}
	}
	if kept != 1 {
		t.Errorf("the old module's identity must go to exactly one chunk, got %d", kept)
	}
}

func TestPlanIsDeterministic(t *testing.T) {
	units := layered(2000, 25)
	a, _ := planModules(units, noPrior(len(units)), 100)
	for i := 0; i < 3; i++ {
		b, _ := planModules(units, noPrior(len(units)), 100)
		if !reflect.DeepEqual(a, b) {
			t.Fatal("two runs differ")
		}
	}
}

// big returns a 20,000-unit graph with random back edges, so it has cycles of
// every size, in directories of 40.
func big() []splitUnit {
	rng := rand.New(rand.NewSource(7))
	units := layered(20000, 40)
	for k := 0; k < 3000; k++ {
		i := rng.Intn(len(units))
		j := rng.Intn(len(units))
		if j > i && j-i < 60 {
			units[i].Deps = append(units[i].Deps, j)
		}
	}
	return units
}

func TestPlan20kUnitsTimeAndMemory(t *testing.T) {
	units := big()
	var before, after runtime.MemStats
	runtime.GC()
	runtime.ReadMemStats(&before)
	start := time.Now()
	plan, err := planModules(units, noPrior(len(units)), 2000)
	if err != nil {
		t.Fatal(err)
	}
	fresh := time.Since(start)
	runtime.ReadMemStats(&after)
	checkPlan(t, units, plan, 2000)
	if fresh > 10*time.Second {
		t.Errorf("fresh plan of 20,000 libraries took %v", fresh)
	}
	if mb := (after.TotalAlloc - before.TotalAlloc) >> 20; mb > 512 {
		t.Errorf("fresh plan allocated %d MB", mb)
	}

	// Sticky: 50 new libraries, then the same graph again.
	n := len(units)
	prior := priorOfPlan(plan)
	for k := 0; k < 50; k++ {
		units = append(units, splitUnit{Dir: (n + k) / 40, Files: 1, Deps: []int{n - 1 - k}})
		prior = append(prior, -1)
	}
	start = time.Now()
	again, err := planModules(units, prior, 2000)
	if err != nil {
		t.Fatal(err)
	}
	if d := time.Since(start); d > 10*time.Second {
		t.Errorf("sticky plan took %v", d)
	}
	checkPlan(t, units, again, 2000)
	if m := moved(plan, splitPlan{Module: again.Module[:n], Inherits: again.Inherits}); m != 0 {
		t.Errorf("%d of 20,000 libraries moved when 50 were added", m)
	}
	t.Logf("20k: fresh %v, %d modules", fresh, len(plan.Inherits))
}

func TestDeepChainDoesNotOverflow(t *testing.T) {
	n := 200000
	adj := make([][]int, n)
	for i := 0; i < n-1; i++ {
		adj[i] = []int{i + 1}
	}
	adj[n-1] = []int{0}
	if _, c := tarjanSCC(adj); c != 1 {
		t.Fatalf("%d components in a ring", c)
	}
}

func TestPlanRejectsBadLimit(t *testing.T) {
	if _, err := planModules(layered(3, 1), noPrior(3), 0); err == nil {
		t.Fatal(fmt.Sprint("limit 0 must fail"))
	}
}

func TestPlanNewImportClosesAModuleCycleWithoutALibraryCycle(t *testing.T) {
	// Libraries 0 and 2 were one module, library 1 another that imports 0. Now 2
	// imports 1: modules 0 -> 1 -> 0 form a cycle, though no library does.
	units := []splitUnit{
		{Dir: 0, Files: 1},
		{Dir: 1, Files: 1, Deps: []int{0}},
		{Dir: 0, Files: 1, Deps: []int{1}},
	}
	plan, err := planModules(units, []int{0, 1, 0}, 10)
	if err != nil {
		t.Fatal(err)
	}
	checkPlan(t, units, plan, 10)
	if len(plan.Inherits) != 1 || plan.Inherits[0] != 0 {
		t.Errorf("the two modules must merge into the lower one: %+v", plan)
	}
}

func TestPlanNewLibraryAvoidsACycle(t *testing.T) {
	// Library 2 is new, in the directory of module 0, and imports library 1 of
	// module 1, which imports module 0: joining module 0 would close a cycle.
	// Libraries 3 to 7 only keep the share of new libraries small.
	units := []splitUnit{
		{Dir: 0, Files: 1},
		{Dir: 1, Files: 1, Deps: []int{0}},
		{Dir: 0, Files: 1, Deps: []int{1}},
	}
	prior := []int{0, 1, -1}
	for i := 3; i < 8; i++ {
		units = append(units, splitUnit{Dir: 2, Files: 1})
		prior = append(prior, 1)
	}
	plan, err := planModules(units, prior, 20)
	if err != nil {
		t.Fatal(err)
	}
	checkPlan(t, units, plan, 20)
	if plan.Module[2] == plan.Module[0] || len(plan.Inherits) != 2 {
		t.Errorf("the new library must not join module 0: %+v", plan)
	}
}

// marked returns n libraries and the prior modules of a fresh plan with every
// k-th library marked new.
func marked(n, limit, k int) ([]splitUnit, []int) {
	units := layered(n, 40)
	first, _ := planModules(units, noPrior(n), limit)
	prior := priorOfPlan(first)
	for i := 0; i < n; i += k {
		prior[i] = -1
	}
	return units, prior
}

func TestPlanManyNewLibrariesIsFast(t *testing.T) {
	for _, c := range []struct{ k, limit int }{{5, 100}, {2, 100}, {5, 20}, {20, 2000}} {
		units, prior := marked(60000, c.limit, c.k)
		start := time.Now()
		plan, err := planModules(units, prior, c.limit)
		if err != nil {
			t.Fatal(err)
		}
		if d := time.Since(start); d > 2*time.Second {
			t.Errorf("60,000 libraries, every %dth new, limit %d: %v", c.k, c.limit, d)
		}
		checkPlan(t, units, plan, c.limit)
	}
}
