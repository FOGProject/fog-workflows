#!/usr/bin/env python3
"""Make the lists in the notes of a stable release match the release (#94).

A pull request into working-* and an issue that only such a pull request fixed
are not in a stable release. The Git range alone does not tell: a merge of the
Beta line into dev-branch can be in it, although it was reverted. So the base
branch of each pull request decides.

Usage: release_notes_lists.py <previous tag> <notes file>
Run it in a full checkout of fogproject, at the commit of the release. It needs
gh and GH_TOKEN. It removes lines from the notes file and appends the issues.
"""

import json
import re
import subprocess
import sys
from datetime import datetime, timezone

REPO = "FOGProject/fogproject"
# "Closes #1", and "Closes #1, #2 and #3". "Refs #1" does not count: it can
# name an issue that is only partly done.
ISSUE = r"[*]*(?:FOGProject/fogproject)?#\d+[*]*"
CLOSES = re.compile(
    rf"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?[ \t]+({ISSUE}(?:(?:[ \t,;&]|and\b)+{ISSUE})*)",
    re.I,
)
NUMBER = re.compile(r"(?<![\w/-])(?:FOGProject/fogproject)?#(\d+)")


def closed_by(text):
    """The numbers that a text closes. An issue URL counts as #number."""
    text = re.sub(rf"https://github\.com/{REPO}/issues/(\d+)", r"#\1", text)
    return {number for closes in CLOSES.findall(text) for number in NUMBER.findall(closes)}


def git(*args):
    return subprocess.run(("git",) + args, check=True, capture_output=True, text=True).stdout


def fetch(kind, fields, numbers):
    """The items with these numbers. A number of another kind is left out."""
    found = {}
    numbers = sorted(numbers)
    for i in range(0, len(numbers), 50):
        items = " ".join(
            f"n{n}: issueOrPullRequest(number: {n}) {{ ... on {kind} {{ number {fields} }} }}"
            for n in numbers[i:i + 50]
        )
        owner, name = REPO.split("/")
        query = f'{{ repository(owner: "{owner}", name: "{name}") {{ {items} }} }}'
        # gh fails when one number does not exist, and still prints the others.
        run = subprocess.run(["gh", "api", "graphql", "-f", "query=" + query], capture_output=True, text=True)
        try:
            data = json.loads(run.stdout)["data"]["repository"]
        except (ValueError, KeyError, TypeError):
            sys.exit(f"GitHub did not answer: {run.stderr.strip()}")
        found.update({item["number"]: item for item in data.values() if item})
    return found


def main(previous, notes_file):
    merges = {}
    for line in git("log", f"{previous}..HEAD", "--merges", "--format=%H %s").splitlines():
        match = re.match(r"(\w+) Merge pull request #(\d+) ", line)
        if match:
            merges[int(match[2])] = match[1]
    pulls = fetch("PullRequest", "title body baseRefName", merges)
    beta = {n for n, pull in pulls.items() if pull["baseRefName"].startswith("working-")}

    named = set()
    for number, pull in pulls.items():
        if number in beta:
            continue
        commit = merges[number]
        commits = ("log", f"{commit}^1..{commit}^2", "--no-merges")
        named.update(NUMBER.findall(pull["title"] + "\n" + git(*commits, "--format=%s")))
        named |= closed_by((pull["body"] or "") + "\n" + git(*commits, "--format=%B"))

    tagged = int(git("log", "-1", "--format=%ct", previous))
    since = datetime.fromtimestamp(tagged, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    issues = fetch("Issue", "title url closedAt", {int(n) for n in named})
    closed = [i for _, i in sorted(issues.items(), reverse=True) if (i["closedAt"] or "") >= since]

    with open(notes_file, encoding="utf-8") as file:
        lines = file.read().split("\n")
    kept = [
        line for line in lines
        if not ((match := re.match(r"\* .*/pull/(\d+)$", line)) and int(match[1]) in beta)
    ]
    if closed:
        kept += ["", "---", "", "## Closed Issues Since Last Release"]
        kept += [f"* {i['title']} ([#{i['number']}]({i['url']}))" for i in closed]
        kept += [""]
    with open(notes_file, "w", encoding="utf-8") as file:
        file.write("\n".join(kept))
    print(f"{len(beta)} pull requests of the Beta line left out, {len(closed)} closed issues listed")


if __name__ == "__main__":
    main(*sys.argv[1:])
