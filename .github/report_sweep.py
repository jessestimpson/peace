#!/usr/bin/env python3
"""Reports the failures of a simulation sweep as GitHub issues.

The script reads the results that dst/sweep.sh wrote, one directory for each
shard, and calls `gh`. Failures with the same workload and the same check
belong to one issue. The script adds a comment to the open issue with the
same title, or creates an issue if there is none. An issue that a person
closed is not opened again: a new failure creates a new issue.

A shard without results, or with a sweep that did not complete, is reported
in an issue of its own.
"""

import argparse
import json
import pathlib
import re
import subprocess
import sys

LABEL = "nightly"
LABELS = {
    LABEL: ("5319e7", "Reported by the nightly sweep"),
    "nightly: safety": ("b60205", "The nightly sweep found a violated invariant"),
    "nightly: convergence": ("fbca04", "Servers did not converge within the step limit"),
    "nightly: broken": ("c5def5", "The nightly sweep or the simulation did not work"),
}
KIND_LABEL = {
    "safety": "nightly: safety",
    "convergence": "nightly: convergence",
    "harness": "nightly: broken",
}
KIND_TEXT = {
    "safety": "The check `{check}` found a violated invariant in the workload `{workload}`.",
    "convergence": "The check `{check}` failed in the workload `{workload}`. The run ended before "
    "the servers reached the same state, or before a client received an answer. The cause can "
    "be a fault in peace, or a step limit that is too low for the run.",
    "harness": "A run of the workload `{workload}` ended without a usable result: `{check}`. "
    "The cause can be the simulation and not peace.",
}
# The numbers of seeds in one report and of new issues in one night.
MAX_SEEDS = 20
MAX_NEW_ISSUES = 10


def read_results(results, shards):
    """Returns the failures, the numbers of runs and of discarded runs, and the incomplete shards."""
    failures, runs, discarded, incomplete = [], 0, 0, []
    for shard in range(shards):
        directory = results / f"sweep-{shard}"
        try:
            summary = json.loads((directory / "summary.json").read_text())
            lines = (directory / "failures.jsonl").read_text().splitlines()
        except (OSError, ValueError):
            incomplete.append(shard)
            continue
        runs += summary["runs"]
        discarded += summary["discarded"]
        failures += [json.loads(line) for line in lines]
        if summary["broken"]:
            incomplete.append(shard)
    return failures, runs, discarded, incomplete


def fenced(text):
    """Returns the text in a code block that the text cannot end."""
    fence = "`" * max([3] + [len(run) + 1 for run in re.findall("`+", text)])
    return f"{fence}\n{text}\n{fence}"


def source(args):
    return (
        f"- Commit of peace: {args.commit}\n"
        f"- Commit of eta: {args.eta}\n"
        f"- Workflow run, with the logs: {args.run_url}\n"
    )


def failure_body(group, args):
    group = sorted(group, key=lambda failure: failure["seed"])
    first = next((f for f in group if f["reproduced"]), group[0])
    workload, check = first["workload"], first["check"]
    seeds = ", ".join(str(failure["seed"]) for failure in group[:MAX_SEEDS])
    if len(group) > MAX_SEEDS:
        seeds += f" and {len(group) - MAX_SEEDS} more"
    repeated = sum(failure["reproduced"] for failure in group)
    return (
        KIND_TEXT[first["kind"]].format(check=check, workload=workload)
        + f"\n\n- Seeds: {seeds}\n"
        + f"- Failures that a second run of the seed repeated: {repeated} of {len(group)}\n"
        + source(args)
        + "\nTo repeat the run, check out the commit of peace and run:\n\n"
        + f"```\ndst/sweep.sh -w {workload} -s {first['seed']}\n```\n\n"
        + "A checkout of eta in `_checkouts/eta` replaces the commit of eta above.\n\n"
        + f"The start of the result for seed {first['seed']}:\n\n"
        + fenced(first["detail"])
        + "\n"
    )


def reports(failures, incomplete, args):
    """Returns the title, the label and the body of each report."""
    groups = {}
    for failure in failures:
        groups.setdefault((failure["kind"], failure["workload"], failure["check"]), []).append(failure)
    # The violated invariants come first, so that the limit for new issues
    # does not apply to them before it applies to the other failures.
    order = list(KIND_LABEL)
    result = [
        (f"Nightly sweep: {check} in {workload}", KIND_LABEL[kind], failure_body(groups[kind, workload, check], args))
        for kind, workload, check in sorted(groups, key=lambda key: (order.index(key[0]), key))
    ]
    if incomplete:
        shards = ", ".join(str(shard) for shard in incomplete)
        result.append(
            (
                "Nightly sweep: the sweep did not complete",
                "nightly: broken",
                f"These shards have no complete results: {shards}.\n\n" + source(args),
            )
        )
    return result


def gh(*arguments, body=None):
    return subprocess.run(
        ["gh", *arguments], input=body, check=True, text=True, stdout=subprocess.PIPE
    ).stdout.strip()


def publish(found, args):
    for name, (color, description) in LABELS.items():
        gh("label", "create", name, "--repo", args.repo, "--color", color, "--description", description, "--force")
    listed = gh(
        "issue", "list", "--repo", args.repo, "--label", LABEL, "--state", "open",
        "--limit", "1000", "--json", "number,title",
    )
    numbers = {issue["title"]: str(issue["number"]) for issue in json.loads(listed)}
    created, omitted = 0, []
    for title, label, body in found:
        if title in numbers:
            print(gh("issue", "comment", numbers[title], "--repo", args.repo, "--body-file", "-", body=body))
        elif created < MAX_NEW_ISSUES:
            created += 1
            print(
                gh(
                    "issue", "create", "--repo", args.repo, "--title", title,
                    "--label", LABEL, "--label", label, "--body-file", "-", body=body,
                )
            )
        else:
            omitted.append(title)
    if omitted:
        body = f"More than {MAX_NEW_ISSUES} new failures. These have no issue:\n\n"
        body += "".join(f"- {title}\n" for title in omitted) + "\n" + source(args)
        title = "Nightly sweep: more failures"
        if title in numbers:
            print(gh("issue", "comment", numbers[title], "--repo", args.repo, "--body-file", "-", body=body))
        else:
            print(gh("issue", "create", "--repo", args.repo, "--title", title, "--label", LABEL, "--body-file", "-", body=body))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--results", type=pathlib.Path, required=True, help="has a directory sweep-N for each shard")
    parser.add_argument("--shards", type=int, required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--run-url", required=True)
    parser.add_argument("--dry-run", action="store_true", help="prints the reports and does not call gh")
    args = parser.parse_args()
    config = (pathlib.Path(__file__).parent.parent / "rebar.config").read_text()
    found = re.search(r'eta\.git",\s*\{ref, "([0-9a-f]+)"', config)
    args.eta = found.group(1) if found else "see rebar.config"

    failures, runs, discarded, incomplete = read_results(args.results, args.shards)
    print(f"{runs} runs, {len(failures)} failures, {discarded} discarded, incomplete shards: {incomplete or 'none'}")
    found = reports(failures, incomplete, args)
    if args.dry_run:
        for title, label, body in found:
            print(f"=== {title} [{label}]\n{body}")
    elif found:
        publish(found, args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
