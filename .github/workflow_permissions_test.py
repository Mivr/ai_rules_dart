"""Guard: a job that calls a reusable workflow (`uses: ./.github/workflows/X.yaml`) must grant at least what X's jobs
request, at the same or a higher level (none < read < write). GitHub refuses to start a run whose called workflow asks
for more than its caller grants (`startup_failure`, no job log): rules_flutter v0.48.0 was dispatched into it when the
release gate job gained `checks: read` and the tag and auto-release callers did not.

Effective permissions of a job: its own `permissions:` block, else the workflow's, else nothing (an unset block
inherits the repository default, which is not something a caller can rely on). `read-all` and `write-all` cover every
scope. A callee's need is the maximum over its jobs, and a job that itself calls another workflow counts with the
permissions it grants, so nested calls are followed (each workflow is checked as a caller too).

Run: python3 .github/workflow_permissions_test.py   (needs PyYAML; the pre-commit hook installs it)
"""
import sys
import unittest
from pathlib import Path

import yaml

LEVEL = {"none": 0, "read": 1, "write": 2}
SCOPES = ("actions", "attestations", "checks", "contents", "deployments", "discussions", "id-token", "issues", "models",
          "packages", "pages", "pull-requests", "repository-projects", "security-events", "statuses")
LOCAL = "./.github/workflows/"


def expand(block) -> dict:
    """A `permissions:` value as {scope: level}; None (unset) is {}."""
    if block is None:
        return {}
    if block == "read-all":
        return {s: 1 for s in SCOPES}
    if block == "write-all":
        return {s: 2 for s in SCOPES}
    if not isinstance(block, dict):
        raise ValueError(f"unsupported permissions value {block!r}")
    out = {}
    for scope, level in block.items():
        if level not in LEVEL:
            raise ValueError(f"permission {scope}: {level!r} is not none, read or write")
        out[scope] = LEVEL[level]
    return out


def effective(workflow: dict, job: dict) -> dict:
    return expand(job["permissions"]) if "permissions" in job else expand(workflow.get("permissions"))


def callee_name(job: dict):
    uses = job.get("uses", "")
    return uses[len(LOCAL):] if isinstance(uses, str) and uses.startswith(LOCAL) else None


def need_of(workflows: dict, name: str) -> dict:
    """The highest level per scope any job of workflow `name` asks for."""
    wf = workflows[name]
    need = {}
    for job in (wf.get("jobs") or {}).values():
        for scope, level in effective(wf, job).items():
            need[scope] = max(need.get(scope, 0), level)
    return need


def problems(workflows: dict) -> list:
    """One message per (caller job, scope) whose grant is below what the called workflow's jobs ask for."""
    out = []
    inverse = {v: k for k, v in LEVEL.items()}
    for caller, wf in sorted(workflows.items()):
        for job_id, job in (wf.get("jobs") or {}).items():
            callee = callee_name(job)
            if callee is None:
                continue
            if callee not in workflows:
                out.append(f"{caller} job '{job_id}' calls {callee}, which does not exist")
                continue
            granted = effective(wf, job)
            for scope, level in sorted(need_of(workflows, callee).items()):
                if level > granted.get(scope, 0):
                    out.append(f"{caller} job '{job_id}' (uses {callee}) grants {scope}: {inverse[granted.get(scope, 0)]}"
                               f" but {callee} needs {scope}: {inverse[level]}")
    return out


def load(directory: Path) -> dict:
    return {p.name: yaml.safe_load(p.read_text(encoding="utf-8")) for p in sorted(directory.glob("*.yaml"))}


class RealTreeTest(unittest.TestCase):
    def test_every_caller_grants_what_its_callee_needs(self):
        workflows = load(Path(__file__).resolve().parent / "workflows")
        self.assertTrue(any(callee_name(j) for w in workflows.values() for j in (w.get("jobs") or {}).values()))
        found = problems(workflows)
        self.assertEqual(found, [], "startup_failure: a called workflow asks for more than its caller grants:\n" + "\n".join(found))


def wf(perms=None, **jobs) -> dict:
    out = {"jobs": jobs}
    if perms is not None:
        out["permissions"] = perms
    return out


class SyntheticTest(unittest.TestCase):
    def test_a_missing_grant_names_caller_callee_and_permission(self):
        workflows = {"callee.yaml": wf(gate={"permissions": {"actions": "write", "checks": "read"}, "steps": []}),
                     "caller.yaml": wf(release={"uses": "./.github/workflows/callee.yaml", "permissions": {"actions": "write"}})}
        found = problems(workflows)
        self.assertEqual(len(found), 1)
        for word in ("caller.yaml", "release", "callee.yaml", "checks"):
            self.assertIn(word, found[0])

    def test_read_does_not_cover_write(self):
        workflows = {"callee.yaml": wf(j={"permissions": {"contents": "write"}, "steps": []}),
                     "caller.yaml": wf(release={"uses": "./.github/workflows/callee.yaml", "permissions": {"contents": "read"}})}
        self.assertIn("grants contents: read but callee.yaml needs contents: write", problems(workflows)[0])

    def test_write_covers_read_and_extra_grants_are_fine(self):
        workflows = {"callee.yaml": wf(j={"permissions": {"contents": "read"}, "steps": []}),
                     "caller.yaml": wf(release={"uses": "./.github/workflows/callee.yaml",
                                               "permissions": {"contents": "write", "id-token": "write"}})}
        self.assertEqual(problems(workflows), [])

    def test_workflow_level_grants_are_inherited_on_both_sides(self):
        workflows = {"callee.yaml": wf({"checks": "read"}, j={"steps": []}),
                     "caller.yaml": wf({"checks": "read"}, release={"uses": "./.github/workflows/callee.yaml"}),
                     "short.yaml": wf({"contents": "read"}, release={"uses": "./.github/workflows/callee.yaml"})}
        found = problems(workflows)
        self.assertEqual(len(found), 1)
        self.assertIn("short.yaml", found[0])

    def test_a_job_level_block_replaces_the_workflow_level_one(self):
        workflows = {"callee.yaml": wf({"checks": "read"}, j={"permissions": {}, "steps": []}),
                     "caller.yaml": wf({"checks": "read"}, release={"uses": "./.github/workflows/callee.yaml", "permissions": {}})}
        self.assertEqual(problems(workflows), [])

    def test_nested_calls_are_followed(self):
        workflows = {"leaf.yaml": wf(j={"permissions": {"checks": "read"}, "steps": []}),
                     "mid.yaml": wf(call={"uses": "./.github/workflows/leaf.yaml", "permissions": {"checks": "read"}}),
                     "top.yaml": wf(release={"uses": "./.github/workflows/mid.yaml", "permissions": {"actions": "write"}})}
        found = problems(workflows)
        self.assertEqual(len(found), 1)
        self.assertIn("top.yaml job 'release' (uses mid.yaml) grants checks: none", found[0])

    def test_read_all_and_write_all_cover_scopes(self):
        workflows = {"callee.yaml": wf(j={"permissions": {"checks": "read", "contents": "write"}, "steps": []}),
                     "ok.yaml": wf("write-all", release={"uses": "./.github/workflows/callee.yaml"}),
                     "bad.yaml": wf("read-all", release={"uses": "./.github/workflows/callee.yaml"})}
        found = problems(workflows)
        self.assertEqual(len(found), 1)
        self.assertIn("bad.yaml", found[0])

    def test_a_missing_callee_is_reported_and_other_uses_are_ignored(self):
        workflows = {"caller.yaml": wf(a={"uses": "./.github/workflows/gone.yaml"}, b={"uses": "org/repo/.github/workflows/x.yaml@v1"},
                                       c={"steps": [{"uses": "actions/checkout@v4"}]})}
        found = problems(workflows)
        self.assertEqual(len(found), 1)
        self.assertIn("gone.yaml", found[0])


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1], verbosity=1)
