"""Fail-closed AI provenance gate.

The customer's requirement (AI Gateway requirements doc, row 24): "the gate fails closed if a model is not on the approved
list or if the trailer is missing". The demo kit's report only reports: it skips commits with no trailers and always
posts a success status. This gate decides.

A commit range PASSES only when every non-merge commit in it:
  1. carries an AI-Gateway-Key trailer (unless its author is on the exempt list, for example a release bot),
  2. has gateway calls recorded for that key in its time window (when --require-evidence is on, the default), and
  3. was served only by models on the approved list.
It also FAILS if the gateway evidence could not be read at all. "Could not check" is never "passed".

The join behind rule 2 and 3 is the kit's: runtime key plus time window, so it is approximate (see the kit's
demo3-code-provenance/README.md). This gate does not make it exact; it makes the missing-evidence case a failure.

Usage in CI, after provenance_report.py has written provenance.json:
  python gate.py --commit-range origin/main..HEAD --provenance provenance.json \
      --approved approved-models.json --exempt exempt-authors.json --markdown gate.md
Exit codes: 0 passed, 1 violations found, 2 could not evaluate (also a failure for CI).
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import pathlib
import subprocess
import sys
from dataclasses import dataclass, field

KEY_TRAILER = "AI-Gateway-Key"


@dataclass
class Commit:
    sha: str
    author_email: str
    trailers: dict[str, list[str]] = field(default_factory=dict)

    @property
    def key(self) -> str:
        values = self.trailers.get(KEY_TRAILER, [])
        return values[0].strip() if values else ""


@dataclass
class Violation:
    commit: str
    rule: str
    detail: str


def model_allowed(model: str, approved: list[str]) -> bool:
    """A model passes if it matches an approved name or pattern (fnmatch, case-insensitive)."""
    name = model.strip().lower()
    return any(fnmatch.fnmatchcase(name, pattern.strip().lower()) for pattern in approved)


def evaluate(commits: list[Commit], rows: list[dict], approved: list[str], exempt_authors: list[str] | None = None,
             require_evidence: bool = True) -> list[Violation]:
    """Return the violations for a commit range. An empty list means the gate passes.

    rows are the result rows of the kit's session-provenance query: one row per (Commit, KeyName, Client) with
    Calls, Models (served model names) and Aliases (the names callers sent).
    """
    exempt = {a.strip().lower() for a in (exempt_authors or [])}
    by_commit: dict[str, list[dict]] = {}
    for row in rows:
        by_commit.setdefault(str(row.get("Commit", "")), []).append(row)

    violations: list[Violation] = []
    for commit in commits:
        if commit.author_email.strip().lower() in exempt:
            continue
        if not commit.key:
            violations.append(Violation(commit.sha, "missing-trailer",
                                        f"no {KEY_TRAILER} trailer. Every commit made in the controlled environment must carry one."))
            continue
        commit_rows = by_commit.get(commit.sha, [])
        calls = sum(int(r.get("Calls") or 0) for r in commit_rows)
        if require_evidence and calls == 0:
            violations.append(Violation(commit.sha, "no-gateway-evidence",
                                        f"no gateway calls found for key {commit.key} in this commit's window."))
            continue
        seen: set[str] = set()
        for r in commit_rows:
            for field_name in ("Models", "Aliases"):
                values = r.get(field_name) or []
                seen.update(str(v) for v in values if v)
        for model in sorted(seen):
            if not model_allowed(model, approved):
                violations.append(Violation(commit.sha, "unapproved-model", f"model '{model}' is not on the approved list."))
    return violations


def render(commits: list[Commit], violations: list[Violation]) -> str:
    status = "FAILED" if violations else "passed"
    lines = [f"### AI provenance gate: {status}", "",
             f"Commits checked: {len(commits)}. Join method: approximate (key + time window).", ""]
    if violations:
        lines += ["| Commit | Rule | Detail |", "|---|---|---|"]
        lines += [f"| `{v.commit[:10]}` | {v.rule} | {v.detail} |" for v in violations]
    else:
        lines.append("Every commit has a gateway key trailer, recorded gateway calls and only approved models.")
    return "\n".join(lines) + "\n"


def _git(*args: str) -> str:
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def commits_in_range(commit_range: str) -> list[Commit]:
    shas = _git("rev-list", "--no-merges", commit_range).split()
    commits = []
    for sha in reversed(shas):
        email = _git("log", "-1", "--format=%ae", sha).strip()
        raw = _git("log", "-1", f"--format=%(trailers:key={KEY_TRAILER},valueonly)", sha)
        trailers = {KEY_TRAILER: [line for line in raw.splitlines() if line.strip()]} if raw.strip() else {}
        commits.append(Commit(sha, email, trailers))
    return commits


def _load_list(path: str | None) -> list[str]:
    if not path:
        return []
    return list(json.loads(pathlib.Path(path).read_text(encoding="utf-8")))


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--commit-range", required=True)
    p.add_argument("--provenance", required=True, help="provenance.json written by provenance_report.py")
    p.add_argument("--approved", required=True, help="JSON list of approved model names or patterns")
    p.add_argument("--exempt", help="JSON list of author emails that are exempt, for example release bots")
    p.add_argument("--no-require-evidence", action="store_true")
    p.add_argument("--markdown")
    a = p.parse_args()

    try:
        approved = _load_list(a.approved)
        if not approved:
            print("Approved model list is empty: refusing to pass.", file=sys.stderr)
            return 2
        exempt = _load_list(a.exempt)
        commits = commits_in_range(a.commit_range)
        evidence_path = pathlib.Path(a.provenance)
        rows = json.loads(evidence_path.read_text(encoding="utf-8")).get("result", []) if evidence_path.exists() else None
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"Could not evaluate: {exc}", file=sys.stderr)
        return 2

    if not commits:
        print("No commits in range: nothing to gate.")
        return 0
    if rows is None and not a.no_require_evidence:
        # The report did not run or could not reach the logs. Fail closed, but still name any trailer problem.
        trailer_issues = evaluate(commits, [], approved, exempt, require_evidence=False)
        trailer_issues = [v for v in trailer_issues if v.rule == "missing-trailer"]
        if trailer_issues:
            print(render(commits, trailer_issues))
        print("No provenance.json: the gateway evidence could not be read.", file=sys.stderr)
        return 1 if trailer_issues else 2

    violations = evaluate(commits, rows or [], approved, exempt, require_evidence=not a.no_require_evidence)
    md = render(commits, violations)
    print(md)
    if a.markdown:
        pathlib.Path(a.markdown).write_text(md, encoding="utf-8")
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
