#!/usr/bin/env python3
"""Static verification suite for AirCue Windows (macOS-host friendly, stdlib Python 3).

Checks:
1. XML validity for .xml, .xaml, .csproj, .props, .manifest, .appxmanifest under windows/
2. YAML validity for .yml/.yaml under .github/workflows/ (PyYAML if installed + stdlib check)
3. .sln project paths exist on disk (with unique project GUIDs)
4. Every .xaml x:Class has a matching .xaml.cs partial class file
5. Every .cs file has balanced braces/parens/brackets/quotes (C# string/comment-aware)
   and AirCue.Core has zero System.Drawing / macOS / Microsoft.UI / Windows.* leakage
6. P/Invoke <-> C-ABI parity: CoreNative.cs <-> Core/cpt_core_ffi.h <-> PE DLL exports
7. Secret scan across all new/modified files (sk-, ark-, private keys, raw Bearer tokens)
8. Branch isolation: no edits in Sources/ or Tests/, strictly inside AirCue-windows
   (does NOT touch /Users/yuyan/工作/AirCue per hard isolation rules)
9. [WIN-001] No `namespace AirCue.Platform.Windows.System` shadowing `global::System`
10. [WIN-002] No invalid `DesktopAcrylicBackdrop { Kind = ... }` initializer
11. [WIN-003] Every manifest path referenced by `.csproj` exists on disk
12. [WIN-004] Exactly one `Direct2DOverlayHost` class definition across `windows/src/`
13. [WIN-005] `App.xaml.cs` wires `AirCueAppHost` with a non-null `PlatformServicesBundle`
14. [WIN-007] `.github/workflows/windows.yml` core DLL env var matches `CoreNative.cs` / tests
15. [WIN-008] If `Microsoft.Windows.CsWin32` is referenced, `NativeMethods.txt` exists in that project
16. [F1/DUP-001] No duplicate `CoordinateSpaceCacheEntry` or `DestructiveGuard` in `AirCue.Core`
17. [CS-001/CS-002] No ambiguous unqualified `Action?` when importing both `System` and `AirCue.Core.Domain`
18. [CS-003] `SpeechCommands.cs` imports `AirCue.Core.Interfaces` if referencing interface types
19. [GIT] `Core/target/` is ignored by `git check-ignore Core/target/`
20. [V065] Lightweight v0.6.5 fusion invariants (`VisualTargetTracker.cs`, `Action::Follow`, `VoiceReleaseEpoch`, no blind VAD mouse release)
"""

from __future__ import annotations

import os
import re
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterable

REPO_ROOT = Path(__file__).resolve().parents[2]
WINDOWS_DIR = REPO_ROOT / "windows"
WORKFLOWS_DIR = REPO_ROOT / ".github" / "workflows"
CORE_DIR = WINDOWS_DIR / "src" / "AirCue.Core"
CORE_NATIVE_CS = CORE_DIR / "Interop" / "CoreNative.cs"
FFI_HEADER = REPO_ROOT / "Core" / "cpt_core_ffi.h"
PE_DLL = REPO_ROOT / "Core" / "target" / "x86_64-pc-windows-msvc" / "release" / "cptdive_core.dll"
BASE_COMMIT = "9a9a08a"
EXPECTED_BRANCH = "feat/windows-aircue"
SOLUTION_FOLDER_GUID = "{2150E333-8FDC-42A3-9474-1A3956D46DE8}"
XML_EXTS = {".xml", ".xaml", ".csproj", ".props", ".manifest", ".appxmanifest"}
SKIP_DIRS = {"bin", "obj", ".git", "target"}


@dataclass
class CheckResult:
    name: str
    passed: bool = True
    summary: str = ""
    errors: list[str] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)

    def fail(self, msg: str) -> None:
        self.passed = False
        self.errors.append(msg)


def rel(path: Path) -> str:
    try:
        return path.relative_to(REPO_ROOT).as_posix()
    except ValueError:
        return str(path)


def iter_files(root: Path, exts: set[str] | None = None) -> Iterable[Path]:
    if not root.exists():
        return
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for fname in sorted(filenames):
            p = Path(dirpath) / fname
            if exts is None or p.suffix.lower() in exts:
                yield p


# ---------------------------------------------------------------------------
# Check 1: XML validity
# ---------------------------------------------------------------------------
def check_xml_files() -> CheckResult:
    res = CheckResult("1. XML/XAML/project manifest validity")
    files = list(iter_files(WINDOWS_DIR, XML_EXTS))
    if not files:
        res.fail(f"No XML-family files found under {rel(WINDOWS_DIR)}")
        return res

    for f in files:
        try:
            ET.parse(f)
        except ET.ParseError as exc:
            res.fail(f"{rel(f)}: {exc}")
        except OSError as exc:
            res.fail(f"{rel(f)}: IO error: {exc}")

    res.summary = f"Checked {len(files)} file(s)"
    return res


# ---------------------------------------------------------------------------
# Check 2: YAML workflow validation
# ---------------------------------------------------------------------------
def _validate_yaml_stdlib(text: str, path_label: str) -> list[str]:
    """Structural YAML check (tabs, block scalar/mapping syntax, quote/bracket balance)."""
    errs: list[str] = []
    block_indent: int | None = None
    in_flow_brackets = 0

    for lineno, raw_line in enumerate(text.splitlines(), start=1):
        line = raw_line.rstrip("\r")
        stripped = line.lstrip(" ")
        indent = len(line) - len(stripped)

        if "\t" in line[: indent + 1]:
            errs.append(f"{path_label}:{lineno}: tab character used in indentation")
            continue

        if block_indent is not None:
            if stripped == "" or indent > block_indent:
                continue
            block_indent = None

        if stripped == "" or stripped.startswith("#"):
            continue

        # Check quotes and flow brackets outside comments.
        quote: str | None = None
        i = 0
        bracket_stack: list[str] = []
        while i < len(stripped):
            ch = stripped[i]
            if quote is not None:
                if quote == '"' and ch == "\\":
                    i += 2
                    continue
                if quote == "'" and ch == "'" and i + 1 < len(stripped) and stripped[i + 1] == "'":
                    i += 2
                    continue
                if ch == quote:
                    quote = None
            else:
                if ch == "#" and (i == 0 or stripped[i - 1].isspace()):
                    break
                if ch in ('"', "'"):
                    quote = ch
                elif ch in "[{":
                    bracket_stack.append(ch)
                    in_flow_brackets += 1
                elif ch in "]}":
                    in_flow_brackets -= 1
                    if not bracket_stack:
                        if in_flow_brackets < 0:
                            errs.append(f"{path_label}:{lineno}: unexpected closing '{ch}'")
                            in_flow_brackets = 0
                    else:
                        opener = bracket_stack.pop()
                        if (opener, ch) not in {("[", "]"), ("{", "}")}:
                            errs.append(f"{path_label}:{lineno}: mismatched '{opener}' and '{ch}'")
            i += 1

        if quote is not None:
            errs.append(f"{path_label}:{lineno}: unclosed {quote} quote")
        if bracket_stack:
            # Allow multi-line flow collections only if line ends with opener or comma.
            if not stripped.rstrip().endswith(("[", "{", ",")):
                errs.append(f"{path_label}:{lineno}: unclosed flow bracket(s): {''.join(bracket_stack)}")

        content = stripped
        if content.startswith("- "):
            content = content[2:].lstrip(" ")
        elif content == "-":
            continue

        # Detect literal/folded block scalar indicator at end of mapping value.
        if re.search(r":\s*[|>][+-]?\d*(?:\s+#.*)?$", content) or re.match(r"^[|>][+-]?\d*(?:\s+#.*)?$", content):
            block_indent = indent
            continue

        # Check non-comment mapping colon spacing.
        if in_flow_brackets == 0 and not content.startswith(('"', "'")):
            m = re.match(r"^([^:\s][^:]*?):(.*)$", content)
            if m:
                after = m.group(2)
                if after and not after[0].isspace() and not after.startswith(("/", "\\")):
                    # Allow values like `foo:bar` only when clearly a mapping key? Flag suspicious missing space.
                    errs.append(f"{path_label}:{lineno}: possible missing space after ':' in '{content[:60]}'")

    return errs


def check_yaml_workflows() -> CheckResult:
    res = CheckResult("2. GitHub workflow YAML validity")
    files = list(iter_files(WORKFLOWS_DIR, {".yml", ".yaml"}))
    if not files:
        res.fail(f"No workflow YAML files found under {rel(WORKFLOWS_DIR)}")
        return res

    try:
        import yaml  # type: ignore[import-untyped]
        has_pyyaml = True
    except ImportError:
        yaml = None
        has_pyyaml = False

    for f in files:
        label = rel(f)
        try:
            text = f.read_text(encoding="utf-8")
        except OSError as exc:
            res.fail(f"{label}: IO error: {exc}")
            continue

        for err in _validate_yaml_stdlib(text, label):
            res.fail(err)

        if has_pyyaml:
            try:
                doc = yaml.safe_load(text)
                if not isinstance(doc, dict):
                    res.fail(f"{label}: top-level YAML document is not a mapping")
                else:
                    if "on" not in doc and True not in doc:
                        res.fail(f"{label}: missing top-level 'on:' trigger key")
                    if "jobs" not in doc or not isinstance(doc["jobs"], dict) or not doc["jobs"]:
                        res.fail(f"{label}: missing or empty top-level 'jobs:' mapping")
            except Exception as exc:  # noqa: BLE001
                res.fail(f"{label}: PyYAML parse error: {exc}")

    mode = "PyYAML + stdlib structural validator" if has_pyyaml else "stdlib structural validator (PyYAML absent)"
    res.summary = f"Checked {len(files)} file(s) using {mode}"
    return res


# ---------------------------------------------------------------------------
# Check 3: .sln project paths
# ---------------------------------------------------------------------------
def check_sln_files() -> CheckResult:
    res = CheckResult("3. Solution (.sln) project paths")
    slns = list(iter_files(WINDOWS_DIR, {".sln"}))
    if not slns:
        res.fail(f"No .sln files found under {rel(WINDOWS_DIR)}")
        return res

    proj_re = re.compile(
        r'^Project\("(?P<type>\{[0-9A-Fa-f-]+\})"\)\s*=\s*"(?P<name>[^"]+)"\s*,\s*"(?P<path>[^"]+)"\s*,\s*"(?P<guid>\{[0-9A-Fa-f-]+\})"'
    )
    total_projects = 0
    for sln in slns:
        seen_guids: dict[str, str] = {}
        try:
            lines = sln.read_text(encoding="utf-8-sig").splitlines()
        except OSError as exc:
            res.fail(f"{rel(sln)}: IO error: {exc}")
            continue

        for lineno, line in enumerate(lines, start=1):
            m = proj_re.match(line.strip())
            if not m:
                continue
            type_guid = m.group("type").upper()
            name = m.group("name")
            raw_path = m.group("path")
            proj_guid = m.group("guid").upper()

            if proj_guid in seen_guids:
                res.fail(f"{rel(sln)}:{lineno}: duplicate project GUID {proj_guid} ({name} vs {seen_guids[proj_guid]})")
            seen_guids[proj_guid] = name

            if type_guid == SOLUTION_FOLDER_GUID:
                continue

            total_projects += 1
            resolved = (sln.parent / raw_path.replace("\\", "/")).resolve()
            if not resolved.is_file():
                res.fail(f"{rel(sln)}:{lineno}: project '{name}' not found at '{raw_path}' (resolved: {resolved})")

    res.summary = f"Checked {len(slns)} solution(s), {total_projects} project reference(s)"
    return res


# ---------------------------------------------------------------------------
# Check 4: .xaml x:Class <-> .xaml.cs partial class
# ---------------------------------------------------------------------------
def _strip_cs_comments(text: str) -> str:
    """Replace comments with spaces/newlines while preserving line numbers and strings."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and nxt == "*":
            i += 2
            while i < n - 1 and not (text[i] == "*" and text[i + 1] == "/"):
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            i += 2
            continue
        if ch == '"':
            # Raw string literal check (3+ quotes)
            q_end = i
            while q_end < n and text[q_end] == '"':
                q_end += 1
            q_len = q_end - i
            if q_len >= 3:
                out.append(text[i:q_end])
                i = q_end
                closer = '"' * q_len
                while i < n:
                    if text.startswith(closer, i):
                        out.append(closer)
                        i += q_len
                        break
                    out.append(text[i])
                    i += 1
                continue
            out.append(ch)
            i += 1
            while i < n:
                c = text[i]
                out.append(c)
                if c == "\\" and i + 1 < n:
                    out.append(text[i + 1])
                    i += 2
                    continue
                i += 1
                if c == '"':
                    break
            continue
        if ch == "@" and nxt == '"':
            out.append('@"')
            i += 2
            while i < n:
                c = text[i]
                out.append(c)
                if c == '"':
                    if i + 1 < n and text[i + 1] == '"':
                        out.append('"')
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            continue
        if ch == "'":
            out.append(ch)
            i += 1
            while i < n:
                c = text[i]
                out.append(c)
                if c == "\\" and i + 1 < n:
                    out.append(text[i + 1])
                    i += 2
                    continue
                i += 1
                if c == "'":
                    break
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def check_xaml_codebehind() -> CheckResult:
    res = CheckResult("4. XAML x:Class <-> .xaml.cs partial class")
    xamls = list(iter_files(WINDOWS_DIR, {".xaml"}))
    if not xamls:
        res.fail(f"No .xaml files found under {rel(WINDOWS_DIR)}")
        return res

    x_class_attr = "{http://schemas.microsoft.com/winfx/2006/xaml}Class"
    checked_classes = 0
    for xf in xamls:
        try:
            root = ET.parse(xf).getroot()
        except ET.ParseError as exc:
            res.fail(f"{rel(xf)}: XML parse error: {exc}")
            continue

        xclass = root.attrib.get(x_class_attr)
        if not xclass:
            res.notes.append(f"{rel(xf)}: no x:Class (resource dictionary or standalone XAML)")
            continue

        checked_classes += 1
        cs_file = xf.with_name(xf.name + ".cs")
        if not cs_file.is_file():
            res.fail(f"{rel(xf)}: x:Class='{xclass}' missing code-behind {rel(cs_file)}")
            continue

        cs_code = _strip_cs_comments(cs_file.read_text(encoding="utf-8-sig"))
        if "." in xclass:
            expected_ns, expected_cls = xclass.rsplit(".", 1)
            ns_re = re.compile(rf"\bnamespace\s+{re.escape(expected_ns)}\s*[;{{]")
            if not ns_re.search(cs_code):
                res.fail(f"{rel(cs_file)}: missing namespace '{expected_ns}' for x:Class='{xclass}'")
        else:
            expected_cls = xclass

        cls_re = re.compile(rf"\bpartial\s+(?:sealed\s+|abstract\s+)?class\s+{re.escape(expected_cls)}\b")
        if not cls_re.search(cs_code):
            res.fail(f"{rel(cs_file)}: missing 'partial class {expected_cls}' for x:Class='{xclass}'")

    res.summary = f"Checked {len(xamls)} XAML file(s), {checked_classes} x:Class binding(s)"
    return res


# ---------------------------------------------------------------------------
# Check 5: C# balance (string/comment-aware) & AirCue.Core isolation
# ---------------------------------------------------------------------------
class _CsScanner:
    """C# lexical scanner verifying balanced (), {}, [], strings, chars, and comments."""

    MATCH = {")": "(", "}": "{", "]": "["}

    def __init__(self, text: str) -> None:
        self.text = text
        self.n = len(text)
        self.i = 0
        self.line = 1
        self.col = 1
        self.errors: list[str] = []
        # Stack entries: (char, line, col, kind)
        # kind == "code" for normal brackets, or ("interp", dollar_count, verbatim, raw_quotes) for interp braces
        self.stack: list[tuple[str, int, int, object]] = []

    def _adv(self, count: int = 1) -> str:
        s = self.text[self.i : self.i + count]
        for ch in s:
            if ch == "\n":
                self.line += 1
                self.col = 1
            else:
                self.col += 1
        self.i += count
        return s

    def _peek(self, offset: int = 0) -> str:
        idx = self.i + offset
        return self.text[idx] if idx < self.n else ""

    def _push_open(self, ch: str, line: int, col: int, kind: object = "code") -> None:
        self.stack.append((ch, line, col, kind))

    def _pop_close(self, ch: str, line: int, col: int) -> None:
        want = self.MATCH[ch]
        if not self.stack:
            self.errors.append(f"L{line}:{col}: unmatched closing '{ch}'")
            return
        opener, oline, ocol, _ = self.stack.pop()
        if opener != want:
            self.errors.append(f"L{line}:{col}: mismatched '{ch}' (expected closing for '{opener}' from L{oline}:{ocol})")

    def _scan_raw_string(self, dollar_count: int) -> None:
        sline, scol = self.line, self.col
        q_len = 0
        while self._peek(q_len) == '"':
            q_len += 1
        self._adv(q_len)
        closer = '"' * q_len
        while self.i < self.n:
            if self.text.startswith(closer, self.i):
                self._adv(q_len)
                return
            if dollar_count > 0 and self._peek() == "{":
                bcount = 0
                while self._peek(bcount) == "{":
                    bcount += 1
                if bcount >= dollar_count:
                    # Leave extra opening braces as literal; consume `dollar_count` to start interpolation.
                    self._adv(bcount - dollar_count)
                    bl, bc = self.line, self.col
                    self._adv(dollar_count)
                    self._scan_interp_expr(dollar_count, bl, bc, raw_quotes=q_len)
                    continue
                self._adv(bcount)
                continue
            self._adv()
        self.errors.append(f"L{sline}:{scol}: unclosed raw string literal ({q_len} quotes)")

    def _scan_quoted_string(self, verbatim: bool, interpolated: bool) -> None:
        sline, scol = self.line, self.col
        self._adv()  # opening "
        while self.i < self.n:
            ch = self._peek()
            if ch == "\n" and not verbatim:
                self.errors.append(f"L{sline}:{scol}: unclosed string literal before newline")
                return
            if interpolated and ch == "{":
                if self._peek(1) == "{":
                    self._adv(2)
                    continue
                bl, bc = self.line, self.col
                self._adv()
                self._scan_interp_expr(1, bl, bc, verbatim=verbatim, raw_quotes=0)
                continue
            if interpolated and ch == "}":
                if self._peek(1) == "}":
                    self._adv(2)
                    continue
                self.errors.append(f"L{self.line}:{self.col}: unescaped '}}' in interpolated string")
                self._adv()
                continue
            if ch == '"':
                if verbatim and self._peek(1) == '"':
                    self._adv(2)
                    continue
                self._adv()
                return
            if not verbatim and ch == "\\":
                self._adv(2 if self.i + 1 < self.n else 1)
                continue
            self._adv()
        self.errors.append(f"L{sline}:{scol}: unclosed string literal")

    def _scan_char(self) -> None:
        sline, scol = self.line, self.col
        self._adv()  # opening '
        while self.i < self.n:
            ch = self._peek()
            if ch == "\n":
                self.errors.append(f"L{sline}:{scol}: unclosed char literal before newline")
                return
            if ch == "\\":
                self._adv(2 if self.i + 1 < self.n else 1)
                continue
            if ch == "'":
                self._adv()
                return
            self._adv()
        self.errors.append(f"L{sline}:{scol}: unclosed char literal")

    def _scan_interp_expr(
        self,
        brace_count: int,
        open_line: int,
        open_col: int,
        verbatim: bool = False,
        raw_quotes: int = 0,
    ) -> None:
        """Scan inside `{ ... }` interpolation expression until matching closing braces."""
        depth = 0
        while self.i < self.n:
            ch = self._peek()
            if ch == "/" and self._peek(1) == "/":
                while self.i < self.n and self._peek() != "\n":
                    self._adv()
                continue
            if ch == "/" and self._peek(1) == "*":
                cline, ccol = self.line, self.col
                self._adv(2)
                while self.i < self.n and not (self._peek() == "*" and self._peek(1) == "/"):
                    self._adv()
                if self.i >= self.n:
                    self.errors.append(f"L{cline}:{ccol}: unclosed block comment")
                    return
                self._adv(2)
                continue
            if ch == "}" and depth == 0:
                if raw_quotes > 0:
                    if self.text.startswith("}" * brace_count, self.i):
                        self._adv(brace_count)
                        return
                else:
                    self._adv()
                    return
            if ch == "{":
                depth += 1
                self._push_open(ch, self.line, self.col)
                self._adv()
                continue
            if ch == "}":
                depth -= 1
                self._pop_close(ch, self.line, self.col)
                self._adv()
                continue
            if ch in "([":
                self._push_open(ch, self.line, self.col)
                self._adv()
                continue
            if ch in ")]":
                self._pop_close(ch, self.line, self.col)
                self._adv()
                continue
            if ch == ":" and depth == 0:
                # Format specifier inside interpolation (e.g. {x:F2}); consume until matching }.
                self._adv()
                continue
            if self._try_scan_string_or_char():
                continue
            self._adv()
        self.errors.append(f"L{open_line}:{open_col}: unclosed interpolation expression")

    def _try_scan_string_or_char(self) -> bool:
        ch = self._peek()
        if ch == "'":
            self._scan_char()
            return True
        if ch == "$":
            d = 0
            while self._peek(d) == "$":
                d += 1
            if self._peek(d) == "@" and self._peek(d + 1) == '"':
                self._adv(d + 1)
                self._scan_quoted_string(verbatim=True, interpolated=True)
                return True
            if self._peek(d) == '"':
                self._adv(d)
                q = 0
                while self._peek(q) == '"':
                    q += 1
                if q >= 3:
                    self._scan_raw_string(dollar_count=d)
                else:
                    self._scan_quoted_string(verbatim=False, interpolated=True)
                return True
            return False
        if ch == "@":
            if self._peek(1) == "$" and self._peek(2) == '"':
                self._adv(2)
                self._scan_quoted_string(verbatim=True, interpolated=True)
                return True
            if self._peek(1) == '"':
                self._adv(1)
                self._scan_quoted_string(verbatim=True, interpolated=False)
                return True
            return False
        if ch == '"':
            q = 0
            while self._peek(q) == '"':
                q += 1
            if q >= 3:
                self._scan_raw_string(dollar_count=0)
            else:
                self._scan_quoted_string(verbatim=False, interpolated=False)
            return True
        return False

    def scan(self) -> list[str]:
        # Stack of (entry_stack_snapshot, branch_exit_stacks, open_line) for #if/#elif/#else/#endif
        pp_stack: list[tuple[list[tuple[str, int, int, object]], list[list[tuple[str, int, int, object]]], int]] = []
        while self.i < self.n:
            ch = self._peek()
            # Preprocessor directives at line start.
            if ch == "#" and self.col == 1:
                pline = self.line
                dir_start = self.i
                while self.i < self.n and self._peek() != "\n":
                    self._adv()
                directive_line = self.text[dir_start : self.i]
                dm = re.match(r"^#\s*(if|elif|else|endif)\b", directive_line)
                if dm:
                    kw = dm.group(1)
                    if kw == "if":
                        pp_stack.append((list(self.stack), [], pline))
                    elif kw in ("elif", "else"):
                        if not pp_stack:
                            self.errors.append(f"L{pline}:1: unexpected #{kw} without matching #if")
                        else:
                            entry, exits, open_l = pp_stack[-1]
                            exits.append(list(self.stack))
                            self.stack = list(entry)
                            pp_stack[-1] = (entry, exits, open_l)
                    elif kw == "endif":
                        if not pp_stack:
                            self.errors.append(f"L{pline}:1: unexpected #endif without matching #if")
                        else:
                            entry, exits, open_l = pp_stack.pop()
                            exits.append(list(self.stack))
                            # Pick first branch depth if all branches agree; otherwise flag mismatch.
                            shapes = {tuple((x[0]) for x in s) for s in exits}
                            if len(shapes) > 1:
                                self.errors.append(
                                    f"L{open_l}:1–L{pline}:1: inconsistent bracket depth across #if/#else branches"
                                )
                            self.stack = exits[0]
                continue
            if ch == "/" and self._peek(1) == "/":
                while self.i < self.n and self._peek() != "\n":
                    self._adv()
                continue
            if ch == "/" and self._peek(1) == "*":
                cline, ccol = self.line, self.col
                self._adv(2)
                while self.i < self.n and not (self._peek() == "*" and self._peek(1) == "/"):
                    self._adv()
                if self.i >= self.n:
                    self.errors.append(f"L{cline}:{ccol}: unclosed block comment")
                    break
                self._adv(2)
                continue
            if self._try_scan_string_or_char():
                continue
            if ch in "({[":
                self._push_open(ch, self.line, self.col)
                self._adv()
                continue
            if ch in ")}]":
                self._pop_close(ch, self.line, self.col)
                self._adv()
                continue
            self._adv()

        if pp_stack:
            for _, _, open_l in pp_stack:
                self.errors.append(f"L{open_l}:1: unclosed #if directive")
        for opener, oline, ocol, _ in self.stack:
            self.errors.append(f"L{oline}:{ocol}: unclosed '{opener}'")
        return self.errors


def _strip_cs_comments_and_strings(text: str) -> str:
    """Replace C# comments and string literal bodies with spaces, preserving lines."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and nxt == "*":
            i += 2
            while i < n - 1 and not (text[i] == "*" and text[i + 1] == "/"):
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            i += 2
            continue
        if ch == '"':
            q_end = i
            while q_end < n and text[q_end] == '"':
                q_end += 1
            q_len = q_end - i
            if q_len >= 3:
                closer = '"' * q_len
                i = q_end
                while i < n:
                    if text.startswith(closer, i):
                        i += q_len
                        break
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
                out.append('""')
                continue
            i += 1
            while i < n:
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            out.append('""')
            continue
        if ch == "@" and nxt == '"':
            i += 2
            while i < n:
                if text[i] == '"':
                    if i + 1 < n and text[i + 1] == '"':
                        i += 2
                        continue
                    i += 1
                    break
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            out.append('""')
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def check_cs_balance_and_isolation() -> CheckResult:
    res = CheckResult("5. C# balance & AirCue.Core platform isolation")
    cs_files = list(iter_files(WINDOWS_DIR, {".cs"}))
    if not cs_files:
        res.fail(f"No .cs files found under {rel(WINDOWS_DIR)}")
        return res

    forbidden_code_patterns: list[tuple[str, re.Pattern[str]]] = [
        ("System.Drawing", re.compile(r"\bSystem\.Drawing\b")),
        ("AppKit", re.compile(r"\bAppKit\b")),
        ("CoreGraphics", re.compile(r"\bCoreGraphics\b")),
        ("IOKit", re.compile(r"\bIOKit\b")),
        ("NSWindow", re.compile(r"\bNSWindow\b")),
        ("CGEvent", re.compile(r"\bCGEvent\b")),
        ("using Microsoft.UI", re.compile(r"\busing\s+(?:global::)?Microsoft\.UI\b")),
        ("using Windows.*", re.compile(r"\busing\s+(?:global::)?Windows\.")),
        ("Microsoft.UI.* reference", re.compile(r"\b(?:global::)?Microsoft\.UI\.")),
        ("Windows.* namespace reference", re.compile(r"(?<!Platform\.)\b(?:global::)?Windows\.[A-Z]")),
    ]

    core_count = 0
    for f in cs_files:
        try:
            text = f.read_text(encoding="utf-8-sig")
        except OSError as exc:
            res.fail(f"{rel(f)}: IO error: {exc}")
            continue

        scanner = _CsScanner(text)
        for err in scanner.scan():
            res.fail(f"{rel(f)}: {err}")

        if CORE_DIR in f.parents:
            core_count += 1
            code_only = _strip_cs_comments_and_strings(text)
            for lineno, line in enumerate(code_only.splitlines(), start=1):
                for label, pat in forbidden_code_patterns:
                    if pat.search(line):
                        res.fail(f"{rel(f)}:{lineno}: forbidden {label} usage inside AirCue.Core")

    # Also verify AirCue.Core.csproj stays pure net9.0.
    core_csproj = CORE_DIR / "AirCue.Core.csproj"
    if core_csproj.is_file():
        root = ET.parse(core_csproj).getroot()
        tfms = [el.text.strip() for el in root.findall(".//TargetFramework") if el.text]
        if tfms != ["net9.0"]:
            res.fail(f"{rel(core_csproj)}: expected pure TargetFramework net9.0, got {tfms}")

    res.summary = f"Checked {len(cs_files)} .cs file(s) ({core_count} in AirCue.Core)"
    return res


# ---------------------------------------------------------------------------
# Check 6: P/Invoke <-> C-ABI header <-> Windows PE DLL export directory
# ---------------------------------------------------------------------------
def _parse_core_native_symbols(path: Path) -> tuple[dict[str, int], list[str]]:
    errors: list[str] = []
    text = _strip_cs_comments(path.read_text(encoding="utf-8-sig"))

    # Resolve simple `const string Name = "value";` constants so LibraryName works.
    consts: dict[str, str] = {}
    for m in re.finditer(r'\bconst\s+string\s+(\w+)\s*=\s*"([^"]+)"\s*;', text):
        consts[m.group(1)] = m.group(2)

    symbols: dict[str, int] = {}
    attr_re = re.compile(
        r'\[(DllImport|LibraryImport)\(\s*(?:"([^"]+)"|(\w+))(?P<args>[^\]]*)\)\]\s*'
        r'(?:(?:public|internal|private|static|extern|partial|unsafe)\s+)*'
        r'[\w<>\[\]\*\?]+\s+(?P<method>\w+)\s*\((?P<params>[^)]*)\)',
        re.MULTILINE,
    )
    for m in attr_re.finditer(text):
        dll_lit = m.group(2)
        dll_const = m.group(3)
        dll_name = dll_lit if dll_lit is not None else consts.get(dll_const, "")
        if dll_name != "cptdive_core":
            continue
        args = m.group("args")
        ep_m = re.search(r'EntryPoint\s*=\s*"([^"]+)"', args)
        sym = ep_m.group(1) if ep_m else m.group("method")
        params_raw = m.group("params").strip()
        param_count = 0 if not params_raw else len([p for p in params_raw.split(",") if p.strip()])
        if sym in symbols:
            errors.append(f"{rel(path)}: duplicate P/Invoke entry point '{sym}'")
        symbols[sym] = param_count
    return symbols, errors


def _parse_ffi_header_symbols(path: Path) -> dict[str, int]:
    text = path.read_text(encoding="utf-8")
    # Strip C comments.
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    text = re.sub(r"//[^\n]*", "", text)
    symbols: dict[str, int] = {}
    decl_re = re.compile(r"\bCPT_CORE_API\s+[^;()]+?\bCPT_CALL\s+(\w+)\s*\(([^)]*)\)\s*;")
    for m in decl_re.finditer(text):
        sym = m.group(1)
        params_raw = m.group(2).strip()
        if not params_raw or params_raw == "void":
            param_count = 0
        else:
            param_count = len([p for p in params_raw.split(",") if p.strip()])
        symbols[sym] = param_count
    return symbols


def _parse_pe_exports(dll_path: Path) -> tuple[int, list[str]]:
    """Parse Windows PE32/PE32+ export directory using stdlib struct."""
    data = dll_path.read_bytes()
    if len(data) < 0x40 or data[:2] != b"MZ":
        raise ValueError("Invalid DOS header (missing MZ magic)")
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    if e_lfanew + 24 > len(data) or data[e_lfanew : e_lfanew + 4] != b"PE\x00\x00":
        raise ValueError("Invalid PE signature")

    machine, num_sections, _, _, _, opt_header_size, _ = struct.unpack_from("<HHIIIHH", data, e_lfanew + 4)
    opt_off = e_lfanew + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    if magic == 0x20B:  # PE32+
        dd_off = opt_off + 112
    elif magic == 0x10B:  # PE32
        dd_off = opt_off + 96
    else:
        raise ValueError(f"Unsupported PE optional header magic: 0x{magic:04x}")

    export_rva, export_size = struct.unpack_from("<II", data, dd_off)
    if export_rva == 0 or export_size == 0:
        return machine, []

    sec_off = opt_off + opt_header_size
    sections: list[tuple[int, int, int, int]] = []
    for idx in range(num_sections):
        off = sec_off + idx * 40
        vsize, vaddr, raw_size, raw_ptr = struct.unpack_from("<IIII", data, off + 8)
        sections.append((vaddr, max(vsize, raw_size), raw_ptr, raw_size))

    def rva_to_off(rva: int) -> int:
        for vaddr, span, raw_ptr, raw_size in sections:
            if vaddr <= rva < vaddr + span:
                delta = rva - vaddr
                if delta >= raw_size:
                    break
                return raw_ptr + delta
        raise ValueError(f"RVA 0x{rva:x} not mapped to any file section")

    exp_off = rva_to_off(export_rva)
    # IMAGE_EXPORT_DIRECTORY: 40 bytes
    _, _, _, _, _, _, _num_funcs, num_names, _, addr_names_rva, _ = struct.unpack_from(
        "<IIHHIIIIIII", data, exp_off
    )
    names_off = rva_to_off(addr_names_rva)
    names: list[str] = []
    for idx in range(num_names):
        name_rva = struct.unpack_from("<I", data, names_off + idx * 4)[0]
        no = rva_to_off(name_rva)
        end = data.find(b"\x00", no)
        if end == -1:
            raise ValueError(f"Unterminated export name at file offset 0x{no:x}")
        names.append(data[no:end].decode("ascii", errors="strict"))
    return machine, names


def check_pinvoke_abi_parity() -> CheckResult:
    res = CheckResult("6. P/Invoke <-> cpt_core_ffi.h <-> PE DLL exports")
    for p in (CORE_NATIVE_CS, FFI_HEADER, PE_DLL):
        if not p.is_file():
            res.fail(f"Required file missing: {rel(p)}")
            return res

    cs_syms, cs_errs = _parse_core_native_symbols(CORE_NATIVE_CS)
    for err in cs_errs:
        res.fail(err)

    h_syms = _parse_ffi_header_symbols(FFI_HEADER)

    try:
        machine, dll_exports = _parse_pe_exports(PE_DLL)
    except (ValueError, OSError, struct.error) as exc:
        res.fail(f"{rel(PE_DLL)}: PE export parse failed: {exc}")
        return res

    if machine != 0x8664:
        res.fail(f"{rel(PE_DLL)}: expected AMD64 machine 0x8664, got 0x{machine:04x}")

    dll_set = set(dll_exports)
    if not cs_syms:
        res.fail(f"No cptdive_core P/Invoke symbols parsed from {rel(CORE_NATIVE_CS)}")
    if not h_syms:
        res.fail(f"No CPT_CORE_API symbols parsed from {rel(FFI_HEADER)}")

    for sym, cs_arity in sorted(cs_syms.items()):
        if sym not in h_syms:
            res.fail(f"P/Invoke symbol '{sym}' missing from {rel(FFI_HEADER)}")
        elif h_syms[sym] != cs_arity:
            res.fail(f"Arity mismatch for '{sym}': CoreNative.cs={cs_arity}, header={h_syms[sym]}")
        if sym not in dll_set:
            res.fail(f"P/Invoke symbol '{sym}' missing from PE DLL exports ({rel(PE_DLL)})")

    for sym in sorted(set(h_syms) - set(cs_syms)):
        res.fail(f"Header symbol '{sym}' not bound in {rel(CORE_NATIVE_CS)}")
    for sym in sorted(set(h_syms) - dll_set):
        res.fail(f"Header symbol '{sym}' missing from PE DLL exports ({rel(PE_DLL)})")
    extra_dll = sorted(dll_set - set(h_syms))
    if extra_dll:
        res.notes.append(f"Extra DLL exports not in header: {extra_dll}")

    res.summary = (
        f"PE machine=0x{machine:04x}; CoreNative={len(cs_syms)}, "
        f"header={len(h_syms)}, DLL exports={len(dll_exports)} ({', '.join(sorted(cs_syms))})"
    )
    return res


# ---------------------------------------------------------------------------
# Check 7: Secret scan across new/modified files
# ---------------------------------------------------------------------------
SECRET_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("sk- token", re.compile(r"\bsk-[A-Za-z0-9_-]{8,}")),
    ("ark- token", re.compile(r"\bark-[A-Za-z0-9_-]{8,}")),
    ("private key block", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")),
    ("raw Bearer token", re.compile(r"\bBearer\s+[A-Za-z0-9._~+/=-]{12,}")),
    ("AWS access key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("GitHub PAT", re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}\b")),
]

# Narrow, auditable exclusions strictly for intentional test/redaction fixture lines.
def _is_intentional_fixture(rel_path: str, line: str, matched: str) -> str | None:
    if rel_path.startswith("Core/src/lib.rs") and (
        "secret" in matched.lower()
        or "1234567890abcdef" in matched.lower()
        or "fake" in matched.lower()
    ):
        return "Rust unit-test redaction fixture"
    if (
        "tests/" in rel_path.lower()
        or "test" in Path(rel_path).name.lower()
    ) and any(
        tok in (line + " " + matched).lower()
        for tok in (
            "fake",
            "dummy",
            "synthetic",
            "syn-tok-",
            "redacted",
            "example",
            "fixture",
            "placeholder",
            "secret123",
        )
    ):
        return "test fixture string"
    if "redaction" in rel_path.lower() and any(tok in (line + " " + matched).lower() for tok in ("fake", "dummy", "example", "placeholder")):
        return "redaction fixture string"
    return None


def _git_lines(*args: str) -> list[str]:
    proc = subprocess.run(
        ["git", "-C", str(REPO_ROOT), *args],
        capture_output=True,
        text=True,
        check=True,
    )
    return [ln for ln in proc.stdout.splitlines() if ln]


def check_secrets() -> CheckResult:
    res = CheckResult("7. Secret scan (new/modified files)")
    modified = _git_lines("diff", "--name-only", BASE_COMMIT)
    untracked = _git_lines("ls-files", "--others", "--exclude-standard")
    candidates = sorted(set(modified + untracked))

    scanned = 0
    skipped_binary_or_target = 0
    excluded_fixtures: list[str] = []

    for rpath in candidates:
        p = REPO_ROOT / rpath
        if not p.is_file():
            continue
        parts = Path(rpath).parts
        if "target" in parts or "bin" in parts or "obj" in parts:
            skipped_binary_or_target += 1
            continue
        try:
            raw = p.read_bytes()
        except OSError as exc:
            res.fail(f"{rpath}: IO error: {exc}")
            continue
        if b"\x00" in raw[:4096]:
            skipped_binary_or_target += 1
            continue
        text = raw.decode("utf-8", errors="replace")
        scanned += 1
        for lineno, line in enumerate(text.splitlines(), start=1):
            for label, pat in SECRET_PATTERNS:
                for m in pat.finditer(line):
                    matched = m.group(0)
                    reason = _is_intentional_fixture(rpath, line, matched)
                    if reason:
                        # Redact value in report so no secret-looking string is dumped unnecessarily.
                        excluded_fixtures.append(f"{rpath}:{lineno} ({label}, {reason})")
                        continue
                    res.fail(f"{rpath}:{lineno}: potential {label} ('{matched[:12]}...')")

    res.summary = f"Scanned {scanned} text file(s) (skipped {skipped_binary_or_target} build/binary artifact(s))"
    if excluded_fixtures:
        res.notes.append(f"Excluded {len(excluded_fixtures)} intentional fixture match(es):")
        for item in excluded_fixtures:
            res.notes.append(f"  - {item}")
    return res


# ---------------------------------------------------------------------------
# Check 8: Isolation (no edits in Sources/ or Tests/, stays on feat/windows-aircue)
# ---------------------------------------------------------------------------
def check_isolation() -> CheckResult:
    res = CheckResult("8. Branch & path isolation")
    toplevel = Path(_git_lines("rev-parse", "--show-toplevel")[0]).resolve()
    branch = _git_lines("branch", "--show-current")[0]

    if toplevel != REPO_ROOT:
        res.fail(f"Expected git toplevel {REPO_ROOT}, got {toplevel}")
    if branch != EXPECTED_BRANCH:
        res.fail(f"Expected branch '{EXPECTED_BRANCH}', got '{branch}'")

    diff_names = _git_lines("diff", "--name-only", BASE_COMMIT)
    untracked = _git_lines("ls-files", "--others", "--exclude-standard")
    all_touched = sorted(set(diff_names + untracked))

    forbidden_prefixes = ("Sources/", "Tests/")
    leaks = [p for p in all_touched if p.startswith(forbidden_prefixes)]
    for leak in leaks:
        res.fail(f"Unexpected edit in macOS source/test tree: {leak}")

    # Verify all touched paths stay strictly inside approved branch areas.
    allowed_prefixes = ("Core/", "windows/", ".github/", "docs/windows-research/")
    allowed_exact = {".gitignore"}
    unexpected = [
        p for p in all_touched
        if p not in allowed_exact and not p.startswith(allowed_prefixes)
    ]
    for u in unexpected:
        res.fail(f"Unexpected touched path outside approved Windows areas: {u}")

    if ".gitignore" in all_touched:
        gi_diff = _git_lines("diff", BASE_COMMIT, "--", ".gitignore")
        added = [ln[1:] for ln in gi_diff if ln.startswith("+") and not ln.startswith("+++")]
        removed = [ln[1:] for ln in gi_diff if ln.startswith("-") and not ln.startswith("---")]
        if removed or added != ["Core/target/"]:
            res.fail(f".gitignore diff outside allowed 'Core/target/' addition (added={added}, removed={removed})")
        else:
            res.notes.append("Allowlisted .gitignore (only adds 'Core/target/').")

    res.notes.append(
        "Note: sibling macOS repo directory is intentionally NOT inspected or touched per hard isolation rule."
    )
    res.summary = f"Branch={branch}, toplevel={toplevel.name}, checked {len(all_touched)} touched path(s)"
    return res


# ---------------------------------------------------------------------------
# Helpers for targeted regression checks (9-19)
# ---------------------------------------------------------------------------
def _line_of(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def _extract_balanced_parens(text: str, open_paren_idx: int) -> str | None:
    """Return contents inside balanced (...) starting at open_paren_idx, or None."""
    if open_paren_idx >= len(text) or text[open_paren_idx] != "(":
        return None
    depth = 0
    for i in range(open_paren_idx, len(text)):
        ch = text[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren_idx + 1 : i]
    return None


def _split_top_level_commas(text: str) -> list[str]:
    parts: list[str] = []
    start = 0
    depth = 0
    for i, ch in enumerate(text):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            item = text[start:i].strip()
            if item:
                parts.append(item)
            start = i + 1
    tail = text[start:].strip()
    if tail:
        parts.append(tail)
    return parts


def _read_bool_prop(xml_path: Path, tag: str) -> bool | None:
    if not xml_path.is_file():
        return None
    try:
        root = ET.parse(xml_path).getroot()
    except ET.ParseError:
        return None
    val: bool | None = None
    for el in root.findall(f".//{tag}"):
        if el.text:
            low = el.text.strip().lower()
            if low == "enable" or low == "true":
                val = True
            elif low == "disable" or low == "false":
                val = False
    return val


def _project_has_implicit_system(csproj: Path) -> bool:
    """Check whether a .csproj effectively imports System via ImplicitUsings or <Using>."""
    props_path = WINDOWS_DIR / "Directory.Build.props"
    implicit = _read_bool_prop(props_path, "ImplicitUsings")
    proj_implicit = _read_bool_prop(csproj, "ImplicitUsings")
    if proj_implicit is not None:
        implicit = proj_implicit

    try:
        root = ET.parse(csproj).getroot()
    except ET.ParseError:
        return bool(implicit)

    removed_system = False
    added_system = False
    for el in root.findall(".//Using"):
        rem = (el.attrib.get("Remove") or "").strip()
        inc = (el.attrib.get("Include") or "").strip()
        if rem == "System":
            removed_system = True
        if inc == "System":
            added_system = True

    if added_system:
        return True
    if removed_system:
        return False
    return bool(implicit)


# ---------------------------------------------------------------------------
# Check 9: [WIN-001] No AirCue.Platform.Windows.System namespace shadowing
# ---------------------------------------------------------------------------
def check_win001_no_system_namespace_shadow() -> CheckResult:
    res = CheckResult("9. [WIN-001] No AirCue.Platform.Windows.System shadowing")
    cs_files = list(iter_files(WINDOWS_DIR, {".cs"}))
    bad_ns = re.compile(r"\bnamespace\s+(?:global::)?AirCue\.Platform\.Windows\.System(?:\s*[;{]|\.)")
    bad_using = re.compile(r"\busing\s+(?:(?:static|global::)\s*)*AirCue\.Platform\.Windows\.System(?:\s*;|\.)")

    for f in cs_files:
        code = _strip_cs_comments_and_strings(f.read_text(encoding="utf-8-sig"))
        for m in bad_ns.finditer(code):
            res.fail(f"{rel(f)}:{_line_of(code, m.start())}: forbidden shadowing namespace '{m.group(0).strip()}'")
        for m in bad_using.finditer(code):
            res.fail(f"{rel(f)}:{_line_of(code, m.start())}: forbidden reference to shadowed namespace '{m.group(0).strip()}'")

    res.summary = f"Scanned {len(cs_files)} .cs file(s)"
    return res


# ---------------------------------------------------------------------------
# Check 10: [WIN-002] No DesktopAcrylicBackdrop { Kind = ... } initializer
# ---------------------------------------------------------------------------
def check_win002_no_acrylic_kind_initializer() -> CheckResult:
    res = CheckResult("10. [WIN-002] No invalid DesktopAcrylicBackdrop { Kind } initializer")
    cs_files = list(iter_files(WINDOWS_DIR, {".cs"}))
    bad_init = re.compile(r"\bDesktopAcrylicBackdrop\b\s*(?:\(\s*\))?\s*\{[^}]*\bKind\s*=", re.DOTALL)

    for f in cs_files:
        code = _strip_cs_comments_and_strings(f.read_text(encoding="utf-8-sig"))
        for m in bad_init.finditer(code):
            snippet = " ".join(m.group(0).split())
            res.fail(f"{rel(f)}:{_line_of(code, m.start())}: invalid DesktopAcrylicBackdrop initializer '{snippet[:80]}'")

    res.summary = f"Scanned {len(cs_files)} .cs file(s)"
    return res


# ---------------------------------------------------------------------------
# Check 11: [WIN-003] Every manifest path referenced by .csproj exists
# ---------------------------------------------------------------------------
def check_win003_csproj_manifests_exist() -> CheckResult:
    res = CheckResult("11. [WIN-003] Referenced .csproj manifest paths exist")
    csprojs = list(iter_files(WINDOWS_DIR, {".csproj"}))
    if not csprojs:
        res.fail(f"No .csproj files found under {rel(WINDOWS_DIR)}")
        return res

    manifest_tags = ("ApplicationManifest", "AppxManifest", "PackageManifest")
    manifest_suffixes = (".manifest", ".appxmanifest", ".uiaccess")
    checked_refs = 0

    for proj in csprojs:
        try:
            root = ET.parse(proj).getroot()
        except ET.ParseError as exc:
            res.fail(f"{rel(proj)}: XML parse error: {exc}")
            continue

        for tag in manifest_tags:
            for el in root.findall(f".//{tag}"):
                raw = (el.text or "").strip()
                if not raw:
                    res.fail(f"{rel(proj)}: empty <{tag}> element")
                    continue
                if "$(" in raw:
                    res.notes.append(f"{rel(proj)}: skipped parameterized <{tag}>{raw}</{tag}>")
                    continue
                checked_refs += 1
                resolved = (proj.parent / raw.replace("\\", "/")).resolve()
                if not resolved.is_file():
                    res.fail(f"{rel(proj)}: <{tag}> '{raw}' not found (resolved: {resolved})")

        for el in root.iter():
            for attr in ("Include", "Update"):
                val = (el.attrib.get(attr) or "").strip()
                if not val or "$(" in val or "*" in val or "?" in val:
                    continue
                if val.lower().endswith(manifest_suffixes):
                    checked_refs += 1
                    resolved = (proj.parent / val.replace("\\", "/")).resolve()
                    if not resolved.is_file():
                        res.fail(f"{rel(proj)}: <{el.tag} {attr}='{val}'> not found (resolved: {resolved})")

    res.summary = f"Checked {len(csprojs)} .csproj file(s), {checked_refs} manifest path reference(s)"
    return res


# ---------------------------------------------------------------------------
# Check 12: [WIN-004] Exactly ONE Direct2DOverlayHost class in windows/src/
# ---------------------------------------------------------------------------
def check_win004_single_direct2d_overlay_host() -> CheckResult:
    res = CheckResult("12. [WIN-004] Single Direct2DOverlayHost class in windows/src/")
    src_dir = WINDOWS_DIR / "src"
    cs_files = list(iter_files(src_dir, {".cs"}))
    decl_re = re.compile(r"\b(?:class|record(?:\s+(?:class|struct))?|struct|interface)\s+Direct2DOverlayHost\b")
    hits: list[str] = []

    for f in cs_files:
        code = _strip_cs_comments_and_strings(f.read_text(encoding="utf-8-sig"))
        for m in decl_re.finditer(code):
            hits.append(f"{rel(f)}:{_line_of(code, m.start())}")

    if len(hits) != 1:
        res.fail(f"Expected exactly 1 Direct2DOverlayHost definition in windows/src/, found {len(hits)}: {hits}")

    res.summary = f"Found {len(hits)} definition(s) across {len(cs_files)} file(s)" + (f" ({hits[0]})" if hits else "")
    return res


# ---------------------------------------------------------------------------
# Check 13: [WIN-005] App.xaml.cs wires AirCueAppHost / non-null PlatformServicesBundle
# ---------------------------------------------------------------------------
def check_win005_app_wires_host_bundle() -> CheckResult:
    res = CheckResult("13. [WIN-005] App.xaml.cs wires AirCueAppHost & non-null PlatformServicesBundle")
    app_cs = WINDOWS_DIR / "src" / "AirCue.App" / "App.xaml.cs"
    host_cs = WINDOWS_DIR / "src" / "AirCue.App" / "Services" / "AirCueAppHost.cs"
    if not app_cs.is_file():
        res.fail(f"Missing {rel(app_cs)}")
        return res

    declared_params: list[str] = []
    if host_cs.is_file():
        host_code = _strip_cs_comments_and_strings(host_cs.read_text(encoding="utf-8-sig"))
        hm = re.search(r"\brecord\s+PlatformServicesBundle\s*\(", host_code)
        if hm:
            raw_params = _extract_balanced_parens(host_code, hm.end() - 1) or ""
            for p in _split_top_level_commas(raw_params):
                pm = re.search(r"\b(\w+)\s*(?:=[^,]*)?$", p)
                if pm:
                    declared_params.append(pm.group(1))

    app_code = _strip_cs_comments_and_strings(app_cs.read_text(encoding="utf-8-sig"))
    bundle_matches = list(re.finditer(r"(?:\b(?:var|PlatformServicesBundle)\s+(\w+)\s*=\s*)?\bnew\s+PlatformServicesBundle\s*\(", app_code))
    if not bundle_matches:
        res.fail(f"{rel(app_cs)}: missing 'new PlatformServicesBundle(...)' wiring")
        return res

    wired_count = 0
    host_wired = False
    for bm in bundle_matches:
        var_name = bm.group(1)
        args_raw = _extract_balanced_parens(app_code, bm.end() - 1)
        if args_raw is None:
            res.fail(f"{rel(app_cs)}:{_line_of(app_code, bm.start())}: unclosed PlatformServicesBundle(...) constructor")
            continue
        args = _split_top_level_commas(args_raw)
        if not args:
            res.fail(f"{rel(app_cs)}:{_line_of(app_code, bm.start())}: PlatformServicesBundle() is empty")
            continue

        wired_count = len(args)
        provided_names: set[str] = set()
        for arg in args:
            if ":" in arg:
                name, expr = arg.split(":", 1)
                name = name.strip()
                expr = expr.strip()
                provided_names.add(name)
            else:
                name = "<positional>"
                expr = arg.strip()
            if expr in ("null", "default", "default!"):
                res.fail(f"{rel(app_cs)}:{_line_of(app_code, bm.start())}: PlatformServicesBundle parameter '{name}' is wired to '{expr}'")

        if declared_params and provided_names:
            missing = [p for p in declared_params if p not in provided_names]
            if missing:
                res.fail(f"{rel(app_cs)}: PlatformServicesBundle missing argument(s): {', '.join(missing)}")

        if var_name:
            if re.search(rf"\bnew\s+AirCueAppHost\s*\(\s*{re.escape(var_name)}\s*(?:,|\))", app_code):
                host_wired = True
        elif re.search(r"\bnew\s+AirCueAppHost\s*\(\s*new\s+PlatformServicesBundle\s*\(", app_code):
            host_wired = True

    if not host_wired:
        res.fail(f"{rel(app_cs)}: does not pass constructed PlatformServicesBundle into 'new AirCueAppHost(...)'")

    if re.search(r"\bnew\s+AirCueAppHost\s*\(\s*\)", app_code):
        res.notes.append("Parameterless 'new AirCueAppHost()' fallback exists (expected only on non-Windows branch).")

    res.summary = f"Wired {wired_count}/{len(declared_params) or wired_count} PlatformServicesBundle arg(s) into AirCueAppHost"
    return res


# ---------------------------------------------------------------------------
# Check 14: [WIN-007] CI workflow core DLL env var matches CoreNative.cs / tests
# ---------------------------------------------------------------------------
def _extract_workflow_core_dll_vars(wf_path: Path) -> tuple[set[str], list[str], list[str]]:
    """Return (env_var_names, jobs_running_dotnet_test_without_var, errors)."""
    text = wf_path.read_text(encoding="utf-8")
    vars_found: set[str] = set()
    missing_jobs: list[str] = []
    errors: list[str] = []

    try:
        import yaml  # type: ignore[import-untyped]
        doc = yaml.safe_load(text)
    except ImportError:
        doc = None
    except Exception as exc:  # noqa: BLE001
        errors.append(f"{rel(wf_path)}: PyYAML parse error: {exc}")
        doc = None

    if isinstance(doc, dict):
        top_env = doc.get("env") if isinstance(doc.get("env"), dict) else {}
        top_core_vars = {k for k in top_env if "CORE_DLL" in str(k).upper()}
        vars_found.update(top_core_vars)

        jobs = doc.get("jobs") if isinstance(doc.get("jobs"), dict) else {}
        for job_name, job in jobs.items():
            if not isinstance(job, dict):
                continue
            job_env = job.get("env") if isinstance(job.get("env"), dict) else {}
            job_core_vars = {k for k in job_env if "CORE_DLL" in str(k).upper()}
            vars_found.update(job_core_vars)

            steps = job.get("steps") if isinstance(job.get("steps"), list) else []
            for step in steps:
                if not isinstance(step, dict):
                    continue
                step_env = step.get("env") if isinstance(step.get("env"), dict) else {}
                step_core_vars = {k for k in step_env if "CORE_DLL" in str(k).upper()}
                vars_found.update(step_core_vars)
                run_cmd = str(step.get("run") or "")
                if "dotnet test" in run_cmd and not (top_core_vars | job_core_vars | step_core_vars):
                    missing_jobs.append(f"{job_name}/{step.get('name', '<unnamed>')}")
    else:
        for m in re.finditer(r"^\s*([A-Z0-9_]*CORE_DLL[A-Z0-9_]*)\s*:", text, re.MULTILINE):
            vars_found.add(m.group(1))

    return vars_found, missing_jobs, errors


def _extract_code_core_dll_vars(paths: list[Path]) -> tuple[set[str], list[str]]:
    consts: dict[str, str] = {}
    raw_calls: list[tuple[str, str, int]] = []  # (relpath, arg, lineno)
    const_re = re.compile(r'\bconst\s+string\s+(\w+)\s*=\s*"([^"]+)"\s*;')
    env_re = re.compile(r'\bEnvironment\.GetEnvironmentVariable\s*\(\s*(?:"([^"]+)"|([\w.]+))\s*\)')

    for p in paths:
        if not p.is_file():
            continue
        code = _strip_cs_comments(p.read_text(encoding="utf-8-sig"))
        for cm in const_re.finditer(code):
            consts[cm.group(1)] = cm.group(2)
        for em in env_re.finditer(code):
            arg = em.group(1) if em.group(1) is not None else f"IDENT:{em.group(2)}"
            raw_calls.append((rel(p), arg, _line_of(code, em.start())))

    found: set[str] = set()
    sources: list[str] = []
    for rpath, arg, lineno in raw_calls:
        if arg.startswith("IDENT:"):
            ident = arg.split(":", 1)[1].split(".")[-1]
            resolved = consts.get(ident)
        else:
            resolved = arg
        if resolved and "CORE_DLL" in resolved.upper():
            found.add(resolved)
            sources.append(f"{rpath}:{lineno}={resolved}")
    return found, sources


def check_win007_workflow_core_dll_env_parity() -> CheckResult:
    res = CheckResult("14. [WIN-007] CI workflow core DLL env var matches CoreNative/tests")
    wf = WORKFLOWS_DIR / "windows.yml"
    if not wf.is_file():
        res.fail(f"Missing {rel(wf)}")
        return res

    wf_vars, missing_steps, wf_errs = _extract_workflow_core_dll_vars(wf)
    for err in wf_errs:
        res.fail(err)
    for step in missing_steps:
        res.fail(f"{rel(wf)}: 'dotnet test' step '{step}' missing CORE_DLL env var")

    test_files = list(iter_files(WINDOWS_DIR / "tests", {".cs"}))
    code_vars, code_sources = _extract_code_core_dll_vars([CORE_NATIVE_CS, *test_files])

    if not wf_vars:
        res.fail(f"{rel(wf)}: no *_CORE_DLL env var defined")
    if not code_vars:
        res.fail("No *_CORE_DLL env var read in CoreNative.cs or windows/tests/**/*.cs")

    if wf_vars and code_vars and wf_vars != code_vars:
        res.fail(
            f"Env var mismatch: workflow={sorted(wf_vars)} vs code={sorted(code_vars)} "
            f"(sources: {', '.join(code_sources)})"
        )

    res.summary = f"workflow={sorted(wf_vars)}, code={sorted(code_vars)} ({', '.join(code_sources)})"
    return res


# ---------------------------------------------------------------------------
# Check 15: [WIN-008] CsWin32 NativeMethods.txt exists when referenced
# ---------------------------------------------------------------------------
def check_win008_cswin32_native_methods_txt() -> CheckResult:
    res = CheckResult("15. [WIN-008] CsWin32 NativeMethods.txt presence")
    csprojs = list(iter_files(WINDOWS_DIR, {".csproj"}))
    referencing = 0

    for proj in csprojs:
        try:
            root = ET.parse(proj).getroot()
        except ET.ParseError as exc:
            res.fail(f"{rel(proj)}: XML parse error: {exc}")
            continue

        uses_cswin32 = False
        for el in root.findall(".//PackageReference"):
            pkg = (el.attrib.get("Include") or el.attrib.get("Update") or "").strip()
            if pkg.lower() == "microsoft.windows.cswin32":
                uses_cswin32 = True
                break

        if not uses_cswin32:
            continue

        referencing += 1
        additional = [
            (el.attrib.get("Include") or "").strip()
            for el in root.findall(".//AdditionalFiles")
            if "nativemethods.txt" in (el.attrib.get("Include") or "").lower()
        ]
        if additional:
            for item in additional:
                if "$(" in item:
                    continue
                resolved = (proj.parent / item.replace("\\", "/")).resolve()
                if not resolved.is_file():
                    res.fail(f"{rel(proj)}: CsWin32 AdditionalFiles '{item}' not found (resolved: {resolved})")
        elif not (proj.parent / "NativeMethods.txt").is_file():
            res.fail(f"{rel(proj)}: references Microsoft.Windows.CsWin32 but missing {rel(proj.parent / 'NativeMethods.txt')}")

    if referencing == 0:
        res.summary = f"Checked {len(csprojs)} .csproj file(s); 0 reference Microsoft.Windows.CsWin32"
    else:
        res.summary = f"Checked {referencing} CsWin32-referencing .csproj file(s)"
    return res


# ---------------------------------------------------------------------------
# Check 16: [F1/DUP-001] No duplicate CoordinateSpaceCacheEntry / DestructiveGuard
# ---------------------------------------------------------------------------
def check_dup001_no_duplicate_core_types() -> CheckResult:
    res = CheckResult("16. [F1/DUP-001] Unique CoordinateSpaceCacheEntry & DestructiveGuard in AirCue.Core")
    cs_files = list(iter_files(CORE_DIR, {".cs"}))
    targets = ("CoordinateSpaceCacheEntry", "DestructiveGuard")
    decl_re = re.compile(
        r"\b(?:class|record(?:\s+(?:class|struct))?|struct|interface|enum)\s+(CoordinateSpaceCacheEntry|DestructiveGuard)\b"
    )
    hits: dict[str, list[str]] = {t: [] for t in targets}

    for f in cs_files:
        code = _strip_cs_comments_and_strings(f.read_text(encoding="utf-8-sig"))
        for m in decl_re.finditer(code):
            hits[m.group(1)].append(f"{rel(f)}:{_line_of(code, m.start())}")

    for name in targets:
        count = len(hits[name])
        if count > 1:
            res.fail(f"Duplicate '{name}' definitions ({count}): {hits[name]}")
        elif count == 0:
            res.fail(f"Missing expected '{name}' definition in {rel(CORE_DIR)}")

    res.summary = ", ".join(f"{k}={len(v)}" for k, v in hits.items())
    return res


# ---------------------------------------------------------------------------
# Check 17: [CS-001/CS-002] No ambiguous unqualified Action?
# ---------------------------------------------------------------------------
def check_cs001_cs002_no_ambiguous_action() -> CheckResult:
    res = CheckResult("17. [CS-001/CS-002] No ambiguous unqualified Action? (System + AirCue.Core.Domain)")
    csprojs = sorted(iter_files(WINDOWS_DIR, {".csproj"}))
    proj_meta: list[tuple[Path, bool, bool]] = []  # (dir, implicit_system, global_using_system)
    for proj in csprojs:
        pdir = proj.parent.resolve()
        implicit_sys = _project_has_implicit_system(proj)
        global_sys = False
        for f in iter_files(pdir, {".cs"}):
            code = _strip_cs_comments_and_strings(f.read_text(encoding="utf-8-sig"))
            if re.search(r"\bglobal\s+using\s+(?:global::)?System\s*;", code):
                global_sys = True
                break
        proj_meta.append((pdir, implicit_sys, global_sys))
    proj_meta.sort(key=lambda item: len(item[0].parts), reverse=True)

    cs_files = list(iter_files(WINDOWS_DIR, {".cs"}))
    domain_re = re.compile(r"\busing\s+(?:global::)?AirCue\.Core\.Domain\s*;")
    sys_re = re.compile(r"\busing\s+(?:global::)?System\s*;")
    alias_re = re.compile(r"\busing\s+Action\s*=")
    ambig_re = re.compile(r"(?<![.\w:])Action\?(?![.?])")

    checked_both = 0
    for f in cs_files:
        f_res = f.resolve()
        implicit_sys = False
        for pdir, imp, gsys in proj_meta:
            if pdir in f_res.parents:
                implicit_sys = imp or gsys
                break

        code = _strip_cs_comments_and_strings(f.read_text(encoding="utf-8-sig"))
        has_domain = bool(domain_re.search(code))
        has_sys = implicit_sys or bool(sys_re.search(code))
        if not (has_domain and has_sys):
            continue
        if alias_re.search(code):
            continue
        checked_both += 1
        for m in ambig_re.finditer(code):
            res.fail(f"{rel(f)}:{_line_of(code, m.start())}: ambiguous unqualified 'Action?' (use System.Action? or alias AirCue.Core.Domain.Action)")

    res.summary = f"Scanned {len(cs_files)} .cs file(s) ({checked_both} importing both System and AirCue.Core.Domain without Action alias)"
    return res


# ---------------------------------------------------------------------------
# Check 18: [CS-003] SpeechCommands.cs imports AirCue.Core.Interfaces if needed
# ---------------------------------------------------------------------------
def check_cs003_speech_commands_imports_interfaces() -> CheckResult:
    res = CheckResult("18. [CS-003] SpeechCommands.cs imports AirCue.Core.Interfaces when referencing its types")
    interfaces_dir = CORE_DIR / "Interfaces"
    speech_cs = CORE_DIR / "Live" / "SpeechCommands.cs"
    if not interfaces_dir.is_dir() or not speech_cs.is_file():
        res.fail(f"Required path missing ({rel(interfaces_dir)} or {rel(speech_cs)})")
        return res

    type_decl_re = re.compile(
        r"\bpublic\s+(?:(?:sealed|abstract|static|partial)\s+)*(?:interface|record(?:\s+(?:class|struct))?|class|struct|enum)\s+(\w+)\b"
    )
    interface_types: set[str] = set()
    for f in iter_files(interfaces_dir, {".cs"}):
        code = _strip_cs_comments_and_strings(f.read_text(encoding="utf-8-sig"))
        for m in type_decl_re.finditer(code):
            interface_types.add(m.group(1))

    speech_code = _strip_cs_comments_and_strings(speech_cs.read_text(encoding="utf-8-sig"))
    # Remove using lines when scanning for type references.
    body_only = re.sub(r"^\s*(?:global\s+)?using\s+[^;]+;", "", speech_code, flags=re.MULTILINE)
    referenced = sorted(
        t for t in interface_types
        if re.search(rf"(?<![.\w]){re.escape(t)}\b", body_only)
    )

    has_import = bool(re.search(r"\busing\s+(?:global::)?AirCue\.Core\.Interfaces\s*;", speech_code))
    if not has_import:
        for f in iter_files(CORE_DIR, {".cs"}):
            c = _strip_cs_comments_and_strings(f.read_text(encoding="utf-8-sig"))
            if re.search(r"\bglobal\s+using\s+(?:global::)?AirCue\.Core\.Interfaces\s*;", c):
                has_import = True
                break

    if referenced and not has_import:
        res.fail(
            f"{rel(speech_cs)}: references AirCue.Core.Interfaces type(s) {referenced} without 'using AirCue.Core.Interfaces;'"
        )

    res.summary = (
        f"Referenced {len(referenced)}/{len(interface_types)} interface type(s) "
        f"({', '.join(referenced) if referenced else 'none'}); import_present={has_import}"
    )
    return res


# ---------------------------------------------------------------------------
# Check 19: [GIT] Core/target/ is ignored by git check-ignore Core/target/
# ---------------------------------------------------------------------------
def check_core_target_gitignored() -> CheckResult:
    res = CheckResult("19. [GIT] Core/target/ ignored by git")
    proc = subprocess.run(
        ["git", "-C", str(REPO_ROOT), "check-ignore", "-v", "Core/target/"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        res.fail(f"'git check-ignore Core/target/' exited with code {proc.returncode} (not ignored)")
        res.summary = "Core/target/ is NOT ignored"
    else:
        rule = proc.stdout.strip().replace("\t", " -> ")
        res.summary = f"Ignored ({rule})"
    return res


# ---------------------------------------------------------------------------
# Check 20: [V065] Lightweight v0.6.5 fusion invariants
# ---------------------------------------------------------------------------
def check_v065_invariants() -> CheckResult:
    res = CheckResult("20. [V065] Fusion invariants (VisualTargetTracker, Action::Follow, VoiceReleaseEpoch, no blind VAD release)")
    tracker_cs = CORE_DIR / "Engine" / "VisualTargetTracker.cs"
    session_cs = CORE_DIR / "Engine" / "AirCueSession.cs"
    router_cs = CORE_DIR / "Live" / "LiveTurnRouter.cs"
    core_lib_rs = REPO_ROOT / "Core" / "src" / "lib.rs"

    if not tracker_cs.is_file():
        res.fail(f"Missing {rel(tracker_cs)}")

    if not core_lib_rs.is_file():
        res.fail(f"Missing {rel(core_lib_rs)}")
    else:
        rust_src = core_lib_rs.read_text(encoding="utf-8")
        if not re.search(r"\benum\s+Action\b[\s\S]*?\bFollow\s*\{", rust_src):
            res.fail(f"{rel(core_lib_rs)}: missing Action::Follow enum variant")

    if not session_cs.is_file():
        res.fail(f"Missing {rel(session_cs)}")
    else:
        session_code = _strip_cs_comments_and_strings(session_cs.read_text(encoding="utf-8-sig"))
        has_epoch = bool(re.search(r"\b_?voiceReleaseEpoch\b|\bVoiceReleaseEpoch\b", session_code))
        if not has_epoch:
            res.fail(f"{rel(session_cs)}: missing voiceReleaseEpoch / VoiceReleaseEpoch guard")

    if not router_cs.is_file():
        res.fail(f"Missing {rel(router_cs)}")
    else:
        router_code = _strip_cs_comments(router_cs.read_text(encoding="utf-8-sig"))
        # Ensure raw VAD events never directly trigger mouse release.
        started_m = re.search(r'type\s*==\s*"input_audio_buffer\.speech_started"\s*\)\s*\{([^}]*)\}', router_code)
        stopped_m = re.search(r'case\s+"input_audio_buffer\.speech_stopped"\s*:\s*\{([^}]*)\}', router_code)
        if not started_m:
            res.fail(f"{rel(router_cs)}: could not locate speech_started handler block")
        elif re.search(r"OnLiveMouseRelease|ReleaseHeldMouse", started_m.group(1)):
            res.fail(f"{rel(router_cs)}: blind VAD mouse release detected in speech_started handler")
        if not stopped_m:
            res.fail(f"{rel(router_cs)}: could not locate speech_stopped handler block")
        elif re.search(r"OnLiveMouseRelease|ReleaseHeldMouse", stopped_m.group(1)):
            res.fail(f"{rel(router_cs)}: blind VAD mouse release detected in speech_stopped handler")

    res.summary = "Checked VisualTargetTracker.cs, Action::Follow, VoiceReleaseEpoch, and VAD handlers"
    return res


def main() -> int:
    checks = [
        check_xml_files,
        check_yaml_workflows,
        check_sln_files,
        check_xaml_codebehind,
        check_cs_balance_and_isolation,
        check_pinvoke_abi_parity,
        check_secrets,
        check_isolation,
        check_win001_no_system_namespace_shadow,
        check_win002_no_acrylic_kind_initializer,
        check_win003_csproj_manifests_exist,
        check_win004_single_direct2d_overlay_host,
        check_win005_app_wires_host_bundle,
        check_win007_workflow_core_dll_env_parity,
        check_win008_cswin32_native_methods_txt,
        check_dup001_no_duplicate_core_types,
        check_cs001_cs002_no_ambiguous_action,
        check_cs003_speech_commands_imports_interfaces,
        check_core_target_gitignored,
        check_v065_invariants,
    ]
    results = [fn() for fn in checks]

    all_passed = True
    for r in results:
        status = "PASS" if r.passed else "FAIL"
        print(f"[{status}] {r.name} — {r.summary}")
        for note in r.notes:
            print(f"       INFO: {note}")
        for err in r.errors:
            print(f"       ERR : {err}")
        if not r.passed:
            all_passed = False

    passed_count = sum(1 for r in results if r.passed)
    print(f"\nSummary: {passed_count}/{len(results)} checks passed.")
    return 0 if all_passed else 1


if __name__ == "__main__":
    sys.exit(main())
