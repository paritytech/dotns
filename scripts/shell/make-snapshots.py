#!/usr/bin/env python3
"""Generates the pre-upgrade `*Old.sol` snapshot set from a git tag.

Usage:
    scripts/shell/make-snapshots.py <tag>

`<tag>` names the source that the target network runs today. The script reads `contracts/` at
that tag through git and writes `contracts/<dir>/<Name>Old.sol` into the working tree. Every
`*Old.sol` file present at the tag is ignored: those are the snapshots of an earlier campaign.

Dependencies under `lib/` are part of the source. A dependency file at the tag is the file at
the submodule commit the tag pins, with `patches/<submodule>.patch` from the tag applied when
the tag has one. Its working-tree counterpart is the file on disk. A dependency file that
needs a snapshot is written to `contracts/external/<submodule>/<Name>Old.sol`, since `lib/`
holds submodules, and its imports of shared files are spelled through `remappings.txt`.

How the set is derived. SUBJECTS lists the upgradeable contracts, and each one always gets a
snapshot. The set then grows to a fixed point under two rules, both evaluated on the import
graph of the tag:

  1. A file imported, directly or transitively, by a snapshotted file is snapshotted when its
     content at the tag differs from the working tree, or when the working tree no longer has
     it. A patched dependency file whose patch the working tree no longer applies is one such
     file. A snapshot that imported the current file would stop reproducing the deployed
     bytecode.
  2. A file reachable from a subject that imports, directly or transitively, a snapshotted
     file is snapshotted too. Left shared, it would hand the current type to a signature that
     expects the renamed one.

Every other tag file stays shared: it is identical in the working tree and reaches nothing
snapshotted, so the snapshots import the current file under its current name.

What a snapshot is. It is the tag file with every contract, interface and library declared
in a snapshotted file renamed to `<Name>Old`, and every import path that points at a
snapshotted file rewritten to the `Old` file. File-level structs, enums, user-defined value
types, constants and functions declared in a snapshotted file get the same suffix, so a file
can import the snapshot and the current declaration side by side. File-level errors and
events keep their names, because the name is part of the selector or topic that the compiler
embeds in the bytecode.

Only code identifiers are renamed. String literals stay as they are, which keeps revert
strings, `keccak256("...")` inputs and ERC-7201 ids intact. Comments stay as they are too,
with one exception: the name after `@inheritdoc` is renamed, because the compiler resolves
it. `@custom:storage-location` annotations are therefore byte-identical to the tag.

The output is deterministic. Each snapshot goes through `forge fmt` before it is compared
with the file on disk, and a file is written only when its content changes, so a second run
changes nothing. `forge` must be on PATH and able to read this repository's `foundry.toml`, and the submodules
must be checked out.

`scripts/shell/verify-snapshots.sh` is the check that the generated set reproduces the
deployed bytecode.
"""

import os
import posixpath
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CONTRACTS = "contracts"
LIB = "lib"
EXTERNAL = "contracts/external"
SUFFIX = "Old"

# The upgradeable contracts: thirteen UUPS proxies and the two beacon-backed stores.
SUBJECTS = [
    "DotnsContentResolver",
    "DotnsNameEscrow",
    "DotnsNameWhitelist",
    "DotnsPopController",
    "DotnsPopResolver",
    "DotnsProtocolRegistry",
    "DotnsRegistrar",
    "DotnsRegistrarController",
    "DotnsRegistry",
    "DotnsResolver",
    "DotnsReverseResolver",
    "PopRules",
    "StoreFactory",
    "LabelStore",
    "UserStore",
]

# One token per match. Comments and string literals come first so that nothing inside them is
# ever seen as an identifier.
TOKEN = re.compile(
    r"""
      (?P<line_comment>//[^\n]*)
    | (?P<block_comment>/\*.*?\*/)
    | (?P<string>(?:hex|unicode)?"(?:\\.|[^"\\])*" | (?:hex|unicode)?'(?:\\.|[^'\\])*')
    | (?P<ident>[A-Za-z_$][A-Za-z0-9_$]*)
    | (?P<number>[0-9][A-Za-z0-9_.]*)
    | (?P<space>\s+)
    | (?P<punct>.)
    """,
    re.VERBOSE | re.DOTALL,
)
INHERITDOC = re.compile(r"(@inheritdoc\s+)([A-Za-z_$][A-Za-z0-9_$]*)")

CONTRACT_KEYWORDS = {"contract", "interface", "library"}
# File-level declarations whose name follows the keyword and is safe to rename.
FREE_KEYWORDS = {"struct", "enum", "type", "function", "constant"}


def git(*args):
    return subprocess.run(
        ["git", *args], cwd=ROOT, check=True, capture_output=True
    ).stdout.decode()


def tokens(source):
    """Yields (kind, text) pairs that concatenate back to `source`."""
    for match in TOKEN.finditer(source):
        yield match.lastgroup, match.group()


def code_tokens(source):
    """The tokens that are code: no whitespace, no comments."""
    return [
        (kind, text)
        for kind, text in tokens(source)
        if kind not in ("space", "line_comment", "block_comment")
    ]


class Tag:
    """The source tree at a tag: `contracts/` and the dependencies it pins and patches."""

    def __init__(self, tag):
        self.tag = tag
        self.cache = {}
        self.remappings = []
        for line in git("show", f"{tag}:remappings.txt").split("\n"):
            if "=" in line:
                prefix, target = line.strip().split("=", 1)
                self.remappings.append((prefix, target))
        # Longest first, so the most specific remapping wins in both directions.
        self.remappings.sort(key=lambda pair: (-len(pair[0]), pair))
        self.commits = {}
        for line in git("ls-tree", tag, LIB + "/").split("\n"):
            if line.startswith("160000"):
                meta, path = line.split("\t", 1)
                self.commits[posixpath.basename(path)] = meta.split()[2]
        tracked = git("ls-tree", "-r", "--name-only", tag, "--", "patches").split("\n")
        self.patched = {}
        for name, commit in sorted(self.commits.items()):
            patch = f"patches/{name}.patch"
            if patch in tracked:
                self.patched.update(self._apply(name, commit, git("show", f"{tag}:{patch}")))

    def _apply(self, name, commit, patch):
        """The files of submodule `name` that `patch` touches, patched, keyed by repo path."""
        touched = re.findall(r"^\+\+\+ b/(\S+)", patch, re.MULTILINE)
        result = {}
        with tempfile.TemporaryDirectory() as folder:
            for inner in touched:
                full = os.path.join(folder, inner)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "w", encoding="utf-8") as handle:
                    handle.write(self._submodule(name, commit, inner))
            subprocess.run(
                ["git", "apply", "-"], cwd=folder, check=True, capture_output=True, input=patch.encode()
            )
            for inner in touched:
                with open(os.path.join(folder, inner), encoding="utf-8") as handle:
                    result[f"{LIB}/{name}/{inner}"] = handle.read()
        return result

    @staticmethod
    def _submodule(name, commit, inner):
        return subprocess.run(
            ["git", "show", f"{commit}:{inner}"],
            cwd=os.path.join(ROOT, LIB, name),
            check=True,
            capture_output=True,
        ).stdout.decode()

    def source(self, path):
        """Content of `path` at the tag."""
        if path not in self.cache:
            if path in self.patched:
                self.cache[path] = self.patched[path]
            elif path.startswith(LIB + "/"):
                name, inner = path[len(LIB) + 1 :].split("/", 1)
                self.cache[path] = self._submodule(name, self.commits[name], inner)
            else:
                self.cache[path] = git("show", f"{self.tag}:{path}")
        return self.cache[path]

    def resolve(self, importer, target):
        """Repo path of the import `target` written in `importer`."""
        if target.startswith("."):
            return posixpath.normpath(posixpath.join(posixpath.dirname(importer), target))
        for prefix, mapped in self.remappings:
            if target.startswith(prefix):
                return posixpath.normpath(mapped + target[len(prefix) :])
        return posixpath.normpath(target)

    def remapped(self, path):
        """`path` spelled through the remapping with the longest matching target."""
        best = max(
            (pair for pair in self.remappings if path.startswith(pair[1])),
            key=lambda pair: len(pair[1]),
            default=None,
        )
        return path if best is None else best[0] + path[len(best[1]) :]

    def imports(self, path):
        """Repo paths that `path` imports."""
        found = []
        stream = code_tokens(self.source(path))
        for index, (kind, text) in enumerate(stream):
            if kind != "ident" or text != "import":
                continue
            for kind2, text2 in stream[index + 1 :]:
                if kind2 == "punct" and text2 == ";":
                    break
                if kind2 == "string":
                    found.append(self.resolve(path, text2[1:-1]))
        return found


def declared_names(source):
    """Names declared at file level that take the suffix."""
    names = []
    depth = 0
    stream = code_tokens(source)
    for index, (kind, text) in enumerate(stream):
        if kind == "punct" and text == "{":
            depth += 1
        elif kind == "punct" and text == "}":
            depth -= 1
        elif depth == 0 and kind == "ident" and index + 1 < len(stream):
            if text in CONTRACT_KEYWORDS or text in FREE_KEYWORDS:
                next_kind, next_text = stream[index + 1]
                if next_kind == "ident":
                    names.append(next_text)
    return names


def old_path(path):
    """Where the snapshot of the tag file `path` is written."""
    name = posixpath.basename(path)[: -len(".sol")] + SUFFIX + ".sol"
    if path.startswith(LIB + "/"):
        return posixpath.join(EXTERNAL, path.split("/")[1], name)
    return posixpath.join(posixpath.dirname(path), name)


def render(tag, path, snapshot_set, renamed):
    """The snapshot text for the tag file `path`."""
    out = []
    in_import = False
    previous = ""
    folder = posixpath.dirname(old_path(path))
    for kind, text in tokens(tag.source(path)):
        if kind == "ident":
            if text == "import":
                in_import = True
            # A name after a dot is a member, never a file-level declaration.
            if text in renamed and previous != ".":
                text += SUFFIX
        elif kind == "string" and in_import:
            resolved = tag.resolve(path, text[1:-1])
            if resolved in snapshot_set:
                relative = posixpath.relpath(old_path(resolved), folder)
                if not relative.startswith("."):
                    relative = "./" + relative
                text = text[0] + relative + text[-1]
            elif path.startswith(LIB + "/"):
                text = text[0] + tag.remapped(resolved) + text[-1]
        elif kind == "punct" and text == ";":
            in_import = False
        elif kind in ("line_comment", "block_comment"):
            text = INHERITDOC.sub(
                lambda m: m.group(1) + m.group(2) + (SUFFIX if m.group(2) in renamed else ""),
                text,
            )
        if kind not in ("space", "line_comment", "block_comment"):
            previous = text
        out.append(text)
    return "".join(out)


def fmt(text):
    return subprocess.run(
        ["forge", "fmt", "--raw", "-"],
        cwd=ROOT,
        check=True,
        capture_output=True,
        input=text.encode(),
    ).stdout.decode()


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__.split("\n\n")[1])
    tag = Tag(sys.argv[1])

    listed = git("ls-tree", "-r", "--name-only", tag.tag, "--", CONTRACTS).split("\n")
    by_name = {
        posixpath.basename(p)[: -len(".sol")]: p
        for p in listed
        if p.endswith(".sol") and not p.endswith(SUFFIX + ".sol")
    }
    absent = [name for name in SUBJECTS if name not in by_name]
    if absent:
        sys.exit(f"make-snapshots: no source at {tag.tag} for {absent}")
    subjects = {by_name[name] for name in SUBJECTS}

    # The import graph of everything a subject reaches, dependencies included.
    direct, stack = {}, sorted(subjects)
    while stack:
        node = stack.pop()
        if node not in direct:
            direct[node] = tag.imports(node)
            stack.extend(direct[node])
    paths = sorted(direct)
    leaked = [p for p in paths if p.startswith(CONTRACTS + "/") and p.endswith(SUFFIX + ".sol")]
    if leaked:
        sys.exit(f"make-snapshots: a subject reaches an earlier snapshot at {tag.tag}: {leaked}")

    def reach(start):
        seen, stack = set(), list(direct[start])
        while stack:
            node = stack.pop()
            if node not in seen:
                seen.add(node)
                stack.extend(direct[node])
        return seen

    reachable = {p: reach(p) for p in paths}

    def changed(path):
        try:
            with open(os.path.join(ROOT, path), encoding="utf-8") as handle:
                return handle.read() != tag.source(path)
        except FileNotFoundError:
            return True

    from_subjects = set(paths)
    snapshot_set = set(subjects)
    while True:
        imported = set().union(*(reachable[s] for s in snapshot_set))
        grown = {
            p
            for p in from_subjects - snapshot_set
            if (p in imported and changed(p)) or reachable[p] & snapshot_set
        }
        if not grown:
            break
        snapshot_set |= grown

    targets = {}
    for path in sorted(snapshot_set):
        if targets.setdefault(old_path(path), path) != path:
            sys.exit(f"make-snapshots: {path} and {targets[old_path(path)]} share {old_path(path)}")

    renamed = set()
    for path in sorted(snapshot_set):
        renamed.update(declared_names(tag.source(path)))
    taken = {n for p in paths if p not in snapshot_set for n in declared_names(tag.source(p))}
    if renamed & taken:
        sys.exit(f"make-snapshots: declared in both a snapshot and a shared file: {sorted(renamed & taken)}")

    written = 0
    for path in sorted(snapshot_set):
        target = old_path(path)
        text = fmt(render(tag, path, snapshot_set, renamed))
        full = os.path.join(ROOT, target)
        try:
            with open(full, encoding="utf-8") as handle:
                current = handle.read()
        except FileNotFoundError:
            current = None
        if current != text:
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as handle:
                handle.write(text)
            written += 1
        print(f"  snapshot  {target}")

    shared = sorted(from_subjects - snapshot_set)
    for path in shared:
        if path.startswith(CONTRACTS + "/"):
            print(f"  shared    {path}")
    dependencies = sum(1 for path in shared if not path.startswith(CONTRACTS + "/"))
    print(f"  shared    {dependencies} dependency file(s) under {LIB}/")

    expected = {old_path(p) for p in snapshot_set}
    stale = []
    for folder, _, files in os.walk(os.path.join(ROOT, CONTRACTS)):
        for name in files:
            relative = os.path.relpath(os.path.join(folder, name), ROOT).replace(os.sep, "/")
            if name.endswith(SUFFIX + ".sol") and relative not in expected:
                stale.append(relative)
    for path in sorted(stale):
        print(f"  stale     {path} is outside the generated set", file=sys.stderr)

    print(
        f"make-snapshots: {len(snapshot_set)} snapshot(s) from {tag.tag}, "
        f"{written} written, {len(shared)} file(s) shared"
    )


if __name__ == "__main__":
    main()
