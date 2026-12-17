#!/usr/bin/env python3
"""Merge a Markdown file with git diff3 conflict markers.

Two sides often change different paragraphs in one Markdown section. Git still
marks that as a conflict when one side edits a paragraph and the other side
adds a paragraph next to it. This helper applies both sides' paragraph changes
when their ranges in the base text do not overlap. If they do overlap, it
leaves the file unchanged and exits 1.
"""

import difflib
import re
import sys
from pathlib import Path


def split_paragraphs(text: str) -> list[str]:
    return [part.strip() for part in re.split(r"\n[ \t]*\n+", text.strip()) if part.strip()]


def changes(base: list[str], side: list[str]):
    matcher = difflib.SequenceMatcher(a=base, b=side, autojunk=False)
    result = []
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == "equal":
            continue
        kind = "insert" if tag == "insert" else "replace"
        result.append((kind, i1, i2, side[j1:j2]))
    return result


def overlaps(left, right) -> bool:
    l_kind, l_start, l_end, _ = left
    r_kind, r_start, r_end, _ = right
    if l_kind == "insert" and r_kind == "insert":
        return False
    if l_kind == "insert":
        return r_start < l_start < r_end
    if r_kind == "insert":
        return l_start < r_start < l_end
    return max(l_start, r_start) < min(l_end, r_end)


def merge_block(base_text: str, ours_text: str, theirs_text: str) -> list[str] | None:
    base = split_paragraphs(base_text)
    ours = split_paragraphs(ours_text)
    theirs = split_paragraphs(theirs_text)
    ours_changes = changes(base, ours)
    theirs_changes = changes(base, theirs)

    for left in ours_changes:
        for right in theirs_changes:
            if overlaps(left, right):
                if left[1:] == right[1:]:
                    continue
                return None

    inserts: dict[int, list[list[str]]] = {}
    replaces: dict[int, tuple[int, list[str]]] = {}
    for kind, start, end, paragraphs in ours_changes + theirs_changes:
        if kind == "insert":
            inserts.setdefault(start, []).append(paragraphs)
        else:
            replaces[start] = (end, paragraphs)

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


def resolve(path: Path) -> bool:
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    output = []
    index = 0
    while index < len(lines):
        line = lines[index]
        if not line.startswith("<<<<<<< "):
            output.append(line)
            index += 1
            continue

        ours = []
        base = []
        theirs = []
        section = "ours"
        index += 1
        while index < len(lines):
            current = lines[index]
            index += 1
            if current.startswith("||||||| "):
                section = "base"
            elif current.startswith("======="):
                section = "theirs"
            elif current.startswith(">>>>>>> "):
                break
            elif section == "ours":
                ours.append(current)
            elif section == "base":
                base.append(current)
            else:
                theirs.append(current)
        else:
            return False

        merged = merge_block("".join(base), "".join(ours), "".join(theirs))
        if merged is None:
            return False
        if merged:
            output.append("\n\n".join(merged) + "\n")
    path.write_text("".join(output), encoding="utf-8")
    return True


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <file>", file=sys.stderr)
        return 2
    if not resolve(Path(sys.argv[1])):
        print("conflicting Markdown changes overlap", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
