"""Build GitHub release notes from the first-parent history of the tested commit."""

import html
import json
import os
import re
import subprocess
import sys

SECTIONS = ("Added", "Changed", "Fixed", "Research", "Breaking Changes", "Upgrade")
PREFIX = re.compile(
    r"(feat(?:ure)?|fix(?:ed|es)?|bugfix|hotfix|added|changed|research|breaking(?:[ -]change)?|"
    r"chore|style|format|docs?|tests?|ci|build|perf|refactor|[\w-]+(?=[(!]))"
    r"(?:\([^)]+\))?(!?):\s*",
    re.I,
)
PREPARATION = re.compile(
    r"(?:(?:prepare|publish|bump|update|set|release)(?: the)?(?: human factor)?"
    r"(?: release| version)?(?: to)? )?v?\d+\.\d+\.\d+",
    re.I,
)


def entry(line):
    prefix = PREFIX.match(line)
    text = line[prefix.end() :] if prefix else line
    text = re.sub(r"(?: \(#\d+\)| \[(?:skip ci|ci skip)\]|[.!?])+$", "", text, flags=re.I).strip()
    if not text or not text.isprintable():
        return None
    kind = (prefix[1] if prefix else text.split()[0]).lower()
    if prefix and (prefix[2] or kind.startswith("breaking")):
        section = "Breaking Changes"
    elif kind in {"format", "reformat", "style", "lint"} or PREPARATION.fullmatch(text):
        return None
    elif kind in {"add", "added", "feat", "feature", "introduce"}:
        section = "Added"
    elif kind in {"fix", "fixed", "fixes", "correct", "repair", "bugfix", "hotfix"}:
        section = "Fixed"
    elif kind in {"research", "study", "evaluate", "evaluation"}:
        section = "Research"
    else:
        section = "Changed"
    return section, text


def notes(log, review=None):
    entries = {}
    pending = []
    # Only the latest matching review and commits after it belong in the release
    for message in reversed(log.split("\0")):
        lines = message.strip().splitlines()
        if not lines or lines[0].startswith(("fixup! ", "squash! ", "amend! ")):
            continue
        if not review or lines[1:3] != ["", review]:
            pending.append(lines)
            continue
        section = None
        for line in lines[3:]:
            if not line:
                continue
            if line.startswith("## ") and line[3:] in SECTIONS:
                section = line[3:]
                continue
            text = line[2:].strip().rstrip(".")
            if not section or not line.startswith("- ") or not text:
                raise ValueError(f"Invalid bullet or heading in {review}")
            entries[text.casefold()] = section, text
        if not entries:
            raise ValueError(f"Missing bullets in {review}")
        break
    for title, *body in reversed(pending):
        if title.startswith("Merge pull request "):
            title = next((line.strip() for line in body if line.strip()), "")
            if re.match(r"(?i)(co-authored-by|signed-off-by):", title):
                title = ""
        elif title.startswith(("Merge branch ", "Merge remote-tracking branch ", "Merge tag ")):
            title = ""
        details = [line for line in body if re.match(r"(?i)(research|breaking[ -]change):", line)]
        for line in [title, *details]:
            item = entry(line)
            if item:
                section, text = item
                key = text.casefold()
                if key not in entries or section == "Breaking Changes":
                    entries[key] = item
    groups = {section: [] for section in SECTIONS}
    for section, text in entries.values():
        escaped = html.escape(text, quote=False).replace("@", "&#64;")
        groups[section].append("- " + re.sub(r"([\\\[\]])", r"\\\1", escaped))
    return "\n\n".join(
        "## " + name + "\n" + "\n".join(items) for name, items in groups.items() if items
    )


def git(*args):
    return subprocess.check_output(["git", *args], encoding="utf-8").strip()


def version(tag):
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag):
        raise ValueError(f"Unexpected stable release tag {tag}")
    return tuple(map(int, tag[1:].split(".")))


def release_notes(tag, head, pages):
    if git("rev-parse", "--is-shallow-repository") != "false" or git("rev-parse", "HEAD") != head:
        raise ValueError("Check out the tested commit with full history before generating notes")
    stable = [r for page in pages for r in page if not r["draft"] and not r["prerelease"]]
    previous = max(stable, key=lambda r: version(r["tag_name"]), default=None)
    span = head
    review = None
    if previous:
        last = previous["tag_name"]
        if version(last) >= version(tag):
            raise ValueError(f"Release {tag} must be newer than {last}")
        base = git("rev-parse", "--verify", f"refs/tags/{last}^{{commit}}")
        lineage = git("rev-list", "--first-parent", head).splitlines()
        if base != previous["target_commitish"] or base not in lineage:
            raise ValueError(f"Check the published revision and first-parent history for {last}")
        span = f"{base}..{head}"
        review = f"Release notes {last}..{tag}"
    body = notes(git("log", "--first-parent", "--reverse", "-z", "--format=%B", span), review)
    if body:
        return body
    repo = os.environ["GITHUB_REPOSITORY"]
    if previous:
        return f"[Full comparison](https://github.com/{repo}/compare/{last}...{tag})"
    return f"[Commit history](https://github.com/{repo}/commits/{tag})"


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    print(release_notes(sys.argv[1], os.environ["GITHUB_SHA"], json.load(sys.stdin.buffer)))
