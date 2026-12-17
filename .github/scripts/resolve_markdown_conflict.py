#!/usr/bin/env python3
"""Merge a Markdown file with git diff3 conflict markers.

Two sides often change different paragraphs in one Markdown section. Git still
marks that as a conflict when one side edits a paragraph and the other side
adds a paragraph next to it. This helper applies both sides' paragraph changes
when their ranges in the base text do not overlap. If they do overlap, it
leaves the file unchanged and exits 1.
"""

import difflib
from pathlib import Path
import re
import sys

Change = tuple[str, int, int, list[str]]


def split_paragraphs(text: str) -> list[str]:
    """Split Markdown text into stripped paragraphs."""
    return [
        part.strip() for part in re.split(r"\n[ \t]*\n+", text.strip()) if part.strip()
    ]


def changes(base: list[str], side: list[str]) -> list[Change]:
    """Return the paragraph changes from the base text to one side."""
    matcher = difflib.SequenceMatcher(a=base, b=side, autojunk=False)
    result: list[Change] = []
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == "equal":
            continue
        kind = "insert" if tag == "insert" else "replace"
        result.append((kind, i1, i2, side[j1:j2]))
    return result


def overlaps(left: Change, right: Change) -> bool:
    """Return true when the base paragraph ranges of two changes overlap."""
    left_kind, left_start, left_end, _ = left
    right_kind, right_start, right_end, _ = right
    if left_kind == "insert" and right_kind == "insert":
        return False
    if left_kind == "insert":
        return right_start < left_start < right_end
    if right_kind == "insert":
        return left_start < right_start < left_end
    return max(left_start, right_start) < min(left_end, right_end)


def index_changes(changes_list: list[Change]):
    """Group changes by base paragraph index for applying them."""
    inserts: dict[int, list[list[str]]] = {}
    replaces: dict[int, tuple[int, list[str]]] = {}
    for kind, start, end, paragraphs in changes_list:
        if kind == "insert":
            inserts.setdefault(start, []).append(paragraphs)
        else:
            replaces[start] = (end, paragraphs)
    return inserts, replaces


def apply_changes(base: list[str], inserts, replaces) -> list[str]:
    """Apply indexed inserts and replacements to the base paragraphs."""
    merged = []
    index = 0
    while index <= len(base):
        for paragraphs in inserts.get(index, []):
            merged.extend(paragraphs)
        if index == len(base):
            break
        if index in replaces:
            end, paragraphs = replaces[index]
            merged.extend(paragraphs)
            index = end
        else:
            merged.append(base[index])
            index += 1
    return merged


def merge_block(base_text: str, ours_text: str, theirs_text: str) -> list[str] | None:
    """Merge one conflict block, or return None if the changes overlap."""
    base = split_paragraphs(base_text)
    ours_changes = changes(base, split_paragraphs(ours_text))
    theirs_changes = changes(base, split_paragraphs(theirs_text))

    for left in ours_changes:
        for right in theirs_changes:
            if left != right and overlaps(left, right):
                return None

    combined = list(ours_changes)
    combined.extend(change for change in theirs_changes if change not in combined)
    inserts, replaces = index_changes(combined)
    return apply_changes(base, inserts, replaces)


def read_conflict(lines: list[str], start: int):
    """Read one diff3 conflict block starting at the given line index."""
    ours = []
    base = []
    theirs = []
    section = "ours"
    index = start + 1
    while index < len(lines):
        current = lines[index]
        index += 1
        if current.startswith("||||||| "):
            section = "base"
        elif current.startswith("======="):
            section = "theirs"
        elif current.startswith(">>>>>>> "):
            return ours, base, theirs, index
        elif section == "ours":
            ours.append(current)
        elif section == "base":
            base.append(current)
        else:
            theirs.append(current)
    return None


def resolve(path: Path) -> bool:
    """Resolve every conflict block in a Markdown file."""
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    output = []
    index = 0
    while index < len(lines):
        line = lines[index]
        if not line.startswith("<<<<<<< "):
            output.append(line)
            index += 1
            continue

        conflict = read_conflict(lines, index)
        if conflict is None:
            return False
        ours, base, theirs, index = conflict
        merged = merge_block("".join(base), "".join(ours), "".join(theirs))
        if merged is None:
            return False
        if merged:
            output.append("\n\n".join(merged) + "\n")
    path.write_text("".join(output), encoding="utf-8")
    return True


def main() -> int:
    """Run the resolver for one file."""
    if len(sys.argv) != 2:
        sys.stderr.write(f"usage: {sys.argv[0]} <file>\n")
        return 2
    if not resolve(Path(sys.argv[1])):
        sys.stderr.write("conflicting Markdown changes overlap\n")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
