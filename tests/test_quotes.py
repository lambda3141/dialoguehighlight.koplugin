#!/usr/bin/env python3
"""Quote regex and cross-page dialogue detection test suite.

Loads the actual `QUOTE_PATTERNS` directly from `dialogue_finder.lua` (decoding
Lua decimal byte escapes into UTF-8), verifies CREngine's `checkEvilRegex`
safety, and simulates CREngine's `lvtinydom.cpp` `offs++` overlapping scan loop
plus `dialogue_finder.lua`'s `filterOverlappingRanges` deduplication.

Covers all five configurable quote styles:
  - curly_double:    “…”
  - straight_double: "…"
  - guillemets:      «…»
  - cjk_brackets:    「…」 and 『…』
  - curly_single:    ‘…’ (without false positives on contractions/apostrophes)
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path
from typing import Dict, List, Tuple

ROOT = Path(__file__).resolve().parent.parent
FINDER_PATH = ROOT / "dialogue_finder.lua"

# Unicode quotation characters
LDQUO = "\u201C"  # “
RDQUO = "\u201D"  # ”
LSQUO = "\u2018"  # ‘
RSQUO = "\u2019"  # ’
LAQUO = "\u00AB"  # «
RAQUO = "\u00BB"  # »
LCJK1 = "\u300C"  # 「
RCJK1 = "\u300D"  # 」
LCJK2 = "\u300E"  # 『
RCJK2 = "\u300F"  # 』

OPEN_CLOSE_PAIRS: Dict[str, List[Tuple[str, str]]] = {
    "curly_double": [(LDQUO, RDQUO)],
    "straight_double": [('"', '"')],
    "guillemets": [(LAQUO, RAQUO)],
    "cjk_brackets": [(LCJK1, RCJK1), (LCJK2, RCJK2)],
    "curly_single": [(LSQUO, RSQUO)],
}

# CREngine lvtinydom.cpp checkEvilRegex rejects nested quantifiers matching this pattern
CRE_EVIL_REGEX = re.compile(r"[*+][^)]*\)[*+]")


def decode_lua_string_literal(raw: str) -> str:
    """Decode a Lua single- or double-quoted string literal (including \\ddd UTF-8 bytes)."""
    out = bytearray()
    i = 0
    n = len(raw)
    while i < n:
        ch = raw[i]
        if ch == "\\" and i + 1 < n:
            nxt = raw[i + 1]
            if nxt.isdigit():
                j = i + 1
                while j < n and j < i + 4 and raw[j].isdigit():
                    j += 1
                out.append(int(raw[i + 1 : j]))
                i = j
                continue
            elif nxt == "\\":
                out.extend(b"\\")
                i += 2
                continue
            elif nxt == '"':
                out.extend(b'"')
                i += 2
                continue
            elif nxt == "'":
                out.extend(b"'")
                i += 2
                continue
            elif nxt == "n":
                out.extend(b"\n")
                i += 2
                continue
            elif nxt == "r":
                out.extend(b"\r")
                i += 2
                continue
            elif nxt == "t":
                out.extend(b"\t")
                i += 2
                continue
        out.extend(ch.encode("utf-8"))
        i += 1
    return out.decode("utf-8")


def load_lua_quote_patterns() -> Dict[str, str]:
    """Extract QUOTE_PATTERNS table entries directly from dialogue_finder.lua."""
    src = FINDER_PATH.read_text(encoding="utf-8")
    m = re.search(r"local\s+QUOTE_PATTERNS\s*=\s*\{(.*?)\n\}", src, re.DOTALL)
    if not m:
        raise RuntimeError("Could not find QUOTE_PATTERNS in dialogue_finder.lua")
    body = m.group(1)
    patterns: Dict[str, str] = {}
    for line in body.splitlines():
        line = line.strip()
        if not line or line.startswith("--"):
            continue
        em = re.match(r"^([a-z_]+)\s*=\s*(['\"])(.*)\2\s*,?\s*(?:--.*)?$", line)
        if em:
            key = em.group(1)
            raw_val = em.group(3)
            patterns[key] = decode_lua_string_literal(raw_val)
    return patterns


LUA_PATTERNS = load_lua_quote_patterns()


def crengine_find_text_and_filter(text: str, cfg: Dict[str, bool]) -> List[str]:
    """Simulate CREngine's `findTextEnhanced` `offs++` loop + `filterOverlappingRanges`."""
    parts = [LUA_PATTERNS[k] for k in LUA_PATTERNS if cfg.get(k)]
    if not parts:
        return []
    combined = "|".join(parts)
    pat = re.compile(combined)

    # Simulate lvtinydom.cpp:13773-13803 (forward scan advances offs++ after every match)
    raw_matches: List[Tuple[int, int]] = []
    seen = set()
    offs = 0
    while offs < len(text):
        m = pat.search(text, offs)
        if not m:
            break
        span = (m.start(), m.end())
        if span not in seen:
            seen.add(span)
            raw_matches.append(span)
        offs = m.start() + 1

    # Simulate dialogue_finder.lua filterOverlappingRanges:
    # sort by start ascending, tie-break longer span first, drop cur.start < prev_end
    raw_matches.sort(key=lambda s: (s[0], -(s[1] - s[0])))
    accepted: List[Tuple[int, int]] = []
    for s, e in raw_matches:
        if not accepted or s >= accepted[-1][1]:
            accepted.append((s, e))

    return [text[s:e] for s, e in accepted]


def find_cross_page_spans(prev_page: str, curr_page: str, cfg: Dict[str, bool]) -> List[str]:
    """Simulate cross-page dialogue carryover from prev_page onto curr_page."""
    full_text = prev_page + "\n" + curr_page
    curr_start = len(prev_page) + 1
    parts = [LUA_PATTERNS[k] for k in LUA_PATTERNS if cfg.get(k)]
    if not parts:
        return []
    pat = re.compile("|".join(parts))

    # Full-document scan + overlap filter, then clip matches to curr_page
    raw_matches: List[Tuple[int, int]] = []
    offs = 0
    while offs < len(full_text):
        m = pat.search(full_text, offs)
        if not m:
            break
        raw_matches.append((m.start(), m.end()))
        offs = m.start() + 1

    raw_matches.sort(key=lambda s: (s[0], -(s[1] - s[0])))
    accepted: List[Tuple[int, int]] = []
    for s, e in raw_matches:
        if not accepted or s >= accepted[-1][1]:
            accepted.append((s, e))

    visible: List[str] = []
    for s, e in accepted:
        if e > curr_start:
            cs = max(s, curr_start)
            visible.append(full_text[cs:e])
    return visible


class TestDialogueQuotes(unittest.TestCase):
    def setUp(self) -> None:
        self.default_cfg = {
            "curly_double": True,
            "straight_double": True,
            "guillemets": True,
            "cjk_brackets": True,
            "curly_single": False,
        }

    def test_patterns_loaded_and_pass_check_evil_regex(self) -> None:
        expected_keys = {"curly_double", "straight_double", "guillemets", "cjk_brackets", "curly_single"}
        self.assertEqual(set(LUA_PATTERNS.keys()), expected_keys)
        combined = "|".join(LUA_PATTERNS.values())
        self.assertIsNone(CRE_EVIL_REGEX.search(combined))

    def test_curly_double_quotes(self) -> None:
        text = f"He paused. {LDQUO}Wait for me,{RDQUO} she called out."
        spans = crengine_find_text_and_filter(text, self.default_cfg)
        self.assertEqual(spans, [f"{LDQUO}Wait for me,{RDQUO}"])

    def test_straight_double_quotes_multiple_in_paragraph_no_narration_leak(self) -> None:
        # Regression test for CREngine offs++ overlapping match on symmetric '"'
        text = '"Hello," she said. "Goodbye." Then "Wait!"'
        spans = crengine_find_text_and_filter(text, self.default_cfg)
        self.assertEqual(spans, ['"Hello,"', '"Goodbye."', '"Wait!"'])

    def test_straight_double_quotes_strictly_adjacent(self) -> None:
        text = '"A""B"'
        spans = crengine_find_text_and_filter(text, self.default_cfg)
        self.assertEqual(spans, ['"A"', '"B"'])

    def test_guillemets(self) -> None:
        text = f"Il répondit : {LAQUO}\u00A0Je suis prêt.\u00A0{RAQUO} Puis il partit."
        spans = crengine_find_text_and_filter(text, self.default_cfg)
        self.assertEqual(spans, [f"{LAQUO}\u00A0Je suis prêt.\u00A0{RAQUO}"])

    def test_cjk_brackets(self) -> None:
        text = f"彼は{LCJK1}大丈夫だよ{RCJK1}と言い、さらに{LCJK2}本当だ{RCJK2}と続けた。"
        spans = crengine_find_text_and_filter(text, self.default_cfg)
        self.assertEqual(spans, [f"{LCJK1}大丈夫だよ{RCJK1}", f"{LCJK2}本当だ{RCJK2}"])

    def test_curly_single_quotes_and_contractions(self) -> None:
        cfg = dict(self.default_cfg, curly_single=True)
        text = (
            f"It{RSQUO}s not right, don{RSQUO}t you think? "
            f"{LSQUO}I can{RSQUO}t believe it{RSQUO}s over,{RSQUO} said O{RSQUO}Connor. "
            f"{LSQUO}C{RSQUO}était l{RSQUO}été.{RSQUO}"
        )
        spans = crengine_find_text_and_filter(text, cfg)
        self.assertEqual(
            spans,
            [
                f"{LSQUO}I can{RSQUO}t believe it{RSQUO}s over,{RSQUO}",
                f"{LSQUO}C{RSQUO}était l{RSQUO}été.{RSQUO}",
            ],
        )

    def test_contractions_do_not_trigger_when_single_disabled(self) -> None:
        text = f"It{RSQUO}s a dark night; {RSQUO}twas quiet and they didn{RSQUO}t speak."
        spans = crengine_find_text_and_filter(text, self.default_cfg)
        self.assertEqual(spans, [])

    def test_adjacent_quotes(self) -> None:
        text = f"{LDQUO}Hello.{RDQUO} {LDQUO}Goodbye.{RDQUO}"
        spans = crengine_find_text_and_filter(text, self.default_cfg)
        self.assertEqual(spans, [f"{LDQUO}Hello.{RDQUO}", f"{LDQUO}Goodbye.{RDQUO}"])

    def test_nested_quotes_do_not_duplicate(self) -> None:
        cfg = dict(self.default_cfg, curly_single=True)
        text = f"She muttered, {LDQUO}He told me {LSQUO}never look back{RSQUO} at the gate.{RDQUO}"
        spans = crengine_find_text_and_filter(text, cfg)
        self.assertEqual(
            spans,
            [f"{LDQUO}He told me {LSQUO}never look back{RSQUO} at the gate.{RDQUO}"],
        )

    def test_cross_page_quote_continuation(self) -> None:
        page1 = f"She stepped forward and said, {LDQUO}We have to leave before dawn"
        page2 = f"or the road will be flooded.{RDQUO} He nodded. {LDQUO}Pack light.{RDQUO}"
        spans_p2 = find_cross_page_spans(page1, page2, self.default_cfg)
        self.assertEqual(
            spans_p2,
            [f"or the road will be flooded.{RDQUO}", f"{LDQUO}Pack light.{RDQUO}"],
        )

    def test_cross_page_full_page_inside_quote(self) -> None:
        page1 = f"{LDQUO}Let me tell you the whole story from the beginning"
        page2 = f"The winter of that year was colder than anyone remembered.{RDQUO}"
        spans_p2 = find_cross_page_spans(page1, page2, self.default_cfg)
        self.assertEqual(spans_p2, [page2])


if __name__ == "__main__":
    unittest.main(verbosity=2)
