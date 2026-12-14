#!/usr/bin/env python3
"""Quote regex and cross-page dialogue detection test suite.

Loads the actual `QUOTE_PATTERNS` directly from `dialogue_finder.lua` (decoding
Lua decimal byte escapes into UTF-8), verifies CREngine's `checkEvilRegex`
safety, and simulates CREngine's `lvtinydom.cpp` `offs++` overlapping scan loop
plus `dialogue_finder.lua`'s `filterOverlappingRanges` deduplication.

Covers all seven configurable quote styles (v0.2.0 contract):
  - curly_double:           “…”
  - straight_double:        "…"
  - guillemets:             «…»
  - cjk_brackets:           「…」 and 『…』
  - curly_single:           ‘…’ (without false positives on contractions/apostrophes)
  - quotation_dash:         paragraph-leading — (U+2014) or ― (U+2015)
  - multiparagraph_english: paragraph-opening “ or " without a closing quote in that paragraph
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path
from typing import Dict, List, Sequence, Tuple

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
EMDASH = "\u2014"  # —
BDQUO = "\u201E"  # „
HORBAR = "\u2015"  # ―

EXPECTED_QUOTE_KEYS = {
    "curly_double",
    "straight_double",
    "guillemets",
    "cjk_brackets",
    "curly_single",
    "quotation_dash",
    "multiparagraph_english",
    "low_high",
    "reversed_guillemets",
    "same_double",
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
    """Simulate CREngine's per-block `findTextEnhanced` `offs++` loop + `filterOverlappingRanges`."""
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


def crengine_find_paragraphs(paragraphs: Sequence[str], cfg: Dict[str, bool]) -> List[str]:
    """Simulate CREngine executing regex search independently per paragraph block."""
    results: List[str] = []
    for para in paragraphs:
        results.extend(crengine_find_text_and_filter(para, cfg))
    return results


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
            "quotation_dash": False,
            "multiparagraph_english": False,
        }

    def test_patterns_loaded_and_pass_check_evil_regex(self) -> None:
        self.assertEqual(set(LUA_PATTERNS.keys()), EXPECTED_QUOTE_KEYS)
        for key, pattern in LUA_PATTERNS.items():
            self.assertIsNone(
                CRE_EVIL_REGEX.search(pattern),
                f"Pattern '{key}' triggers CREngine checkEvilRegex: {pattern!r}",
            )
        combined = "|".join(LUA_PATTERNS.values())
        self.assertIsNone(CRE_EVIL_REGEX.search(combined))

    def test_low_high_german_and_polish(self) -> None:
        cfg = {"low_high": True}
        german = f"{BDQUO}Komm her{LDQUO}, sagte er. {BDQUO}Jetzt!{LDQUO}"
        self.assertEqual(
            crengine_find_text_and_filter(german, cfg),
            [f"{BDQUO}Komm her{LDQUO}", f"{BDQUO}Jetzt!{LDQUO}"],
        )
        polish = f"{BDQUO}Tak{RDQUO} \u2013 powiedzia\u0142. {BDQUO}Nie.{RDQUO}"
        self.assertEqual(
            crengine_find_text_and_filter(polish, cfg),
            [f"{BDQUO}Tak{RDQUO}", f"{BDQUO}Nie.{RDQUO}"],
        )

    def test_low_high_with_default_styles_does_not_leak_narration(self) -> None:
        # With curly double and multi-paragraph English also on, the German closing
        # quote must not start a match that runs into the narration after it.
        cfg = dict(self.default_cfg, low_high=True, multiparagraph_english=True)
        text = f"{BDQUO}Komm her{LDQUO}, sagte er und ging."
        self.assertEqual(crengine_find_text_and_filter(text, cfg), [f"{BDQUO}Komm her{LDQUO}"])

    def test_reversed_guillemets_alone_and_with_french_guillemets(self) -> None:
        text = f"{RAQUO}Komm her{LAQUO}, sagte er. {RAQUO}Jetzt!{LAQUO}"
        expected = [f"{RAQUO}Komm her{LAQUO}", f"{RAQUO}Jetzt!{LAQUO}"]
        self.assertEqual(crengine_find_text_and_filter(text, {"reversed_guillemets": True}), expected)
        # French guillemets on too: «, sagte er. » between the quotes must be dropped.
        both = dict(self.default_cfg, reversed_guillemets=True)
        self.assertEqual(crengine_find_text_and_filter(text, both), expected)

    def test_same_double_swedish_no_narration_leak(self) -> None:
        text = f"{RDQUO}Hej{RDQUO}, sa han. {RDQUO}Kom hit.{RDQUO}"
        cfg = dict(self.default_cfg, same_double=True)
        self.assertEqual(
            crengine_find_text_and_filter(text, cfg),
            [f"{RDQUO}Hej{RDQUO}", f"{RDQUO}Kom hit.{RDQUO}"],
        )

    def test_german_low_high_not_matched_by_default_styles(self) -> None:
        # Default styles find nothing in „…“ dialogue, which is why low_high exists.
        text = f"{BDQUO}Komm her{LDQUO}, sagte er. {BDQUO}Jetzt!{LDQUO}"
        self.assertEqual(crengine_find_text_and_filter(text, self.default_cfg), [])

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

    def test_quotation_dash_paragraph_leading_and_inline_ignored(self) -> None:
        self.assertIn("quotation_dash", LUA_PATTERNS)
        cfg = dict(self.default_cfg, quotation_dash=True)
        paragraphs = [
            f"She paused{EMDASH}hesitating{EMDASH}before opening the door.",
            f"{EMDASH} Are you coming? {EMDASH}he asked softly.",
            f"  {HORBAR} Not until sunrise, I{RSQUO}m afraid.",
            "The corridor remained silent.",
        ]
        spans = crengine_find_paragraphs(paragraphs, cfg)
        self.assertEqual(len(spans), 2)
        self.assertTrue(spans[0].lstrip().startswith(EMDASH))
        self.assertIn("Are you coming?", spans[0])
        self.assertTrue(spans[1].lstrip().startswith(HORBAR))
        self.assertIn("Not until sunrise", spans[1])

    def test_quotation_dash_disabled_by_default(self) -> None:
        paragraphs = [
            f"{EMDASH} Are you coming?",
            f"{HORBAR} Not until sunrise.",
        ]
        spans = crengine_find_paragraphs(paragraphs, self.default_cfg)
        self.assertEqual(spans, [])

    def test_multiparagraph_english_curly_double(self) -> None:
        self.assertIn("multiparagraph_english", LUA_PATTERNS)
        cfg = dict(self.default_cfg, multiparagraph_english=True)
        paragraphs = [
            f"{LDQUO}Listen closely, because I{RSQUO}m only going to say this once.",
            f"{LDQUO}When the bell rings at midnight, take the eastern road.",
            f"{LDQUO}Don{RSQUO}t look back until you reach the river.{RDQUO} She turned away.",
            "Narration without any quotes at all.",
        ]
        spans = crengine_find_paragraphs(paragraphs, cfg)
        self.assertEqual(
            spans,
            [
                f"{LDQUO}Listen closely, because I{RSQUO}m only going to say this once.",
                f"{LDQUO}When the bell rings at midnight, take the eastern road.",
                f"{LDQUO}Don{RSQUO}t look back until you reach the river.{RDQUO}",
            ],
        )

    def test_multiparagraph_english_mid_paragraph_after_tag(self) -> None:
        self.assertIn("multiparagraph_english", LUA_PATTERNS)
        cfg = dict(self.default_cfg, multiparagraph_english=True, quotation_dash=True)
        paragraphs = [
            (
                f"{LDQUO}To begin with,{RDQUO} she says. "
                f"{LDQUO}The rest of this speech{EMDASH}with an inline dash{EMDASH}continues past the paragraph break."
            ),
            f"{LDQUO}And finishes in the next paragraph.{RDQUO}",
            f"He paused. {LDQUO}Another speech starting after narration without closing.",
            f"{LDQUO}Done.{RDQUO}",
        ]
        spans = crengine_find_paragraphs(paragraphs, cfg)
        self.assertEqual(
            spans,
            [
                f"{LDQUO}To begin with,{RDQUO}",
                f"{LDQUO}The rest of this speech{EMDASH}with an inline dash{EMDASH}continues past the paragraph break.",
                f"{LDQUO}And finishes in the next paragraph.{RDQUO}",
                f"{LDQUO}Another speech starting after narration without closing.",
                f"{LDQUO}Done.{RDQUO}",
            ],
        )

    def test_multiparagraph_english_straight_double(self) -> None:
        self.assertIn("multiparagraph_english", LUA_PATTERNS)
        cfg = dict(self.default_cfg, multiparagraph_english=True)
        paragraphs = [
            '"First paragraph of a long speech without a closing quote.',
            '"Second paragraph still continuing.',
            '"Final paragraph closes here." He sat down.',
        ]
        spans = crengine_find_paragraphs(paragraphs, cfg)
        self.assertEqual(
            spans,
            [
                '"First paragraph of a long speech without a closing quote.',
                '"Second paragraph still continuing.',
                '"Final paragraph closes here."',
            ],
        )

    def test_multiparagraph_english_does_not_leak_after_closed_quote(self) -> None:
        self.assertIn("multiparagraph_english", LUA_PATTERNS)
        cfg = dict(self.default_cfg, multiparagraph_english=True)
        paragraphs = [
            f"{LDQUO}Short reply,{RDQUO} she said. Then he left the room.",
            '"Another short reply," he added. Silence followed.',
        ]
        spans = crengine_find_paragraphs(paragraphs, cfg)
        self.assertEqual(spans, [f"{LDQUO}Short reply,{RDQUO}", '"Another short reply,"'])

    def test_multiparagraph_english_disabled_by_default(self) -> None:
        paragraphs = [
            f"{LDQUO}Unclosed opening paragraph of a multi-paragraph speech.",
            '"Unclosed straight-quote paragraph.',
        ]
        spans = crengine_find_paragraphs(paragraphs, self.default_cfg)
        self.assertEqual(spans, [])

    def test_mixed_styles_together(self) -> None:
        self.assertIn("quotation_dash", LUA_PATTERNS)
        self.assertIn("multiparagraph_english", LUA_PATTERNS)
        cfg = dict(
            self.default_cfg,
            curly_single=True,
            quotation_dash=True,
            multiparagraph_english=True,
        )
        paragraphs = [
            f"Narration{EMDASH}with an inline dash{EMDASH}and {LDQUO}a curly quote.{RDQUO}",
            f"{EMDASH} A dash-led line of dialogue.",
            f"{LDQUO}An unclosed multi-paragraph speech with it{RSQUO}s contraction.",
            f"French: {LAQUO}Bonjour.{RAQUO}",
        ]
        spans = crengine_find_paragraphs(paragraphs, cfg)
        self.assertEqual(len(spans), 4)
        self.assertEqual(spans[0], f"{LDQUO}a curly quote.{RDQUO}")
        self.assertTrue(spans[1].lstrip().startswith(EMDASH))
        self.assertEqual(spans[2], f"{LDQUO}An unclosed multi-paragraph speech with it{RSQUO}s contraction.")
        self.assertEqual(spans[3], f"{LAQUO}Bonjour.{RAQUO}")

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

    def test_curly_single_closes_before_closing_double_quote_and_guillemet(self) -> None:
        cfg = {k: False for k in self.default_cfg}
        cfg["curly_single"] = True
        text = (
            f"{LDQUO}He said {LSQUO}wait{RSQUO}{RDQUO} and then "
            f'"{LSQUO}stop{RSQUO}" before {LAQUO}{LSQUO}go{RSQUO}{RAQUO} '
            f"and {{{LSQUO}done{RSQUO}}}."
        )
        spans = crengine_find_text_and_filter(text, cfg)
        self.assertEqual(
            spans,
            [
                f"{LSQUO}wait{RSQUO}",
                f"{LSQUO}stop{RSQUO}",
                f"{LSQUO}go{RSQUO}",
                f"{LSQUO}done{RSQUO}",
            ],
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
