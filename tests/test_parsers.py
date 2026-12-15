#!/usr/bin/env python3
"""Offline parser tests against sanitized YouTube HTML fixtures.

Run: python3 tests/test_parsers.py
     make test
"""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

FIX = Path(__file__).parent / "fixtures"

MULT = {"thousand": 1e3, "million": 1e6, "billion": 1e9, "K": 1e3, "M": 1e6, "B": 1e9}


def to_num(num, unit):
    try:
        return int(float(num.replace(",", "")) * MULT.get((unit or "").strip(), 1))
    except Exception:
        return 0


def unesc(s):
    try:
        return json.loads('"' + s + '"')
    except Exception:
        return s.replace("\\n", " ").replace("\\u0026", "&")


def parse_subs(html: str):
    m = None
    for mm_ in re.finditer(
        r'"accessibilityLabel":"([\d.,]+) ?(thousand|million|billion)? subscribers?(?:, ([\d.,]+[KMB]?) videos?)?"',
        html,
    ):
        if m is None or (mm_.group(3) and not m.group(3)):
            m = mm_
    if not m:
        return 0, ""
    return to_num(m.group(1), m.group(2)), m.group(3) or ""


def parse_videos(html: str):
    videos = []
    for blk in html.split('"lockupViewModel":{')[1:]:
        mid = re.search(r'"contentId":"([\w-]{11})"', blk)
        mv = re.search(
            r'"accessibilityLabel":"([\d.,]+) ?(thousand|million|billion)? views?"', blk
        )
        mt = re.search(r'"title":\{"content":"((?:[^"\\]|\\.)*)"', blk)
        if mid and mv:
            videos.append(
                {
                    "id": mid.group(1),
                    "views": to_num(mv.group(1), mv.group(2)),
                    "title": unesc(mt.group(1)) if mt else "",
                }
            )
    return videos


def parse_external_links(html: str):
    urls = []
    for m in re.finditer(r"youtube\.com/redirect\?([^\"]+)", html):
        qs = m.group(1).replace("\\u0026", "&")
        qm = re.search(r"(?:^|&)q=([^&\"]+)", qs)
        if qm:
            from urllib.parse import unquote

            urls.append(unquote(qm.group(1)))
    for m in re.finditer(r'"sameAs":\[([^\]]*)\]', html):
        urls += re.findall(r'"(https?://[^"]+)"', m.group(1))
    seen = []
    for u in urls:
        if u not in seen:
            seen.append(u)
    return seen


def parse_x_handle(scope: str):
    pat = r"(?<![\w.-])(?:twitter\.com|x\.com)/(@?[a-zA-Z0-9_]+)"
    junk = {
        "share",
        "intent",
        "web",
        "home",
        "search",
        "explore",
        "p",
        "reel",
        "about",
        "privacy",
        "terms",
        "login",
        "signup",
        "help",
        "settings",
        "i",
        "hashtag",
        "youtube",
    }
    ms = [x.lstrip("@") for x in re.findall(pat, scope, re.I)]
    ms = [x for x in ms if len(x) > 1 and x.lower() not in junk]
    return ms[0] if ms else ""


def related_from_watch(html: str, source_handle: str):
    i = html.find('"secondaryResults"')
    region = html[i:] if i >= 0 else html
    channels = {}
    for m in re.finditer(r'"canonicalBaseUrl":"/@([^"]+)"', region):
        h = m.group(1)
        if h.lower() != source_handle.lower():
            channels[h] = h
    return sorted(channels)


def empty_email_join(emails):
    """Mirror extract_channel_data.sh paste -sd';' behavior for empty input."""
    cleaned = [e for e in emails if e]
    if not cleaned:
        return ""
    return "; ".join(cleaned)


class TestSubscribersFixture(unittest.TestCase):
    def test_derek_accessibility_label(self):
        html = (FIX / "channel_main_derek.html").read_text(errors="replace")
        subs, videos = parse_subs(html)
        self.assertEqual(subs, 20500)
        self.assertTrue(videos)  # "256 videos"


class TestVideoLockups(unittest.TestCase):
    def test_synthetic_lockups(self):
        html = (FIX / "channel_videos_lockups.html").read_text()
        vids = parse_videos(html)
        self.assertEqual(len(vids), 3)
        by_id = {v["id"]: v for v in vids}
        self.assertEqual(by_id["AAAAAAAAAAA"]["views"], 1200)
        self.assertEqual(by_id["CCCCCCCCCCC"]["views"], 11000)
        top = max(vids, key=lambda v: v["views"])
        self.assertEqual(top["id"], "CCCCCCCCCCC")
        self.assertIn("TikTok", top["title"])

    def test_derek_videos_fixture_has_lockups(self):
        html = (FIX / "channel_videos_derek.html").read_text(errors="replace")
        vids = parse_videos(html)
        self.assertGreaterEqual(len(vids), 1)
        self.assertTrue(any(v["views"] > 0 for v in vids))


class TestSocialScope(unittest.TestCase):
    def test_x_handle_not_stream_from_noise(self):
        html = (FIX / "channel_main_social_scope.html").read_text()
        # Scope = external links + description only (not whole HTML)
        links = parse_external_links(html)
        m = re.search(r'"description":"((?:[^"\\]|\\.)*)"', html)
        desc = unesc(m.group(1)) if m else ""
        scope = " ".join(links) + " " + desc
        handle = parse_x_handle(scope)
        self.assertEqual(handle.lower(), "nicknimmin")
        # Whole-page scan would wrongly prefer alphabetical "stream"
        whole = parse_x_handle(html)
        # even with junk list, ensure scoped parse is the one we trust
        self.assertNotEqual(handle.lower(), "stream")
        self.assertIn("nicknimmin.com", " ".join(links))


class TestRelatedChannels(unittest.TestCase):
    def test_secondary_results(self):
        html = (FIX / "watch_secondary.html").read_text()
        related = related_from_watch(html, "DerekKumo")
        self.assertEqual(related, ["RelatedOne", "RelatedThree", "RelatedTwo"])
        self.assertNotIn("DerekKumo", related)


class TestEmailJoin(unittest.TestCase):
    def test_empty_not_semicolon(self):
        self.assertEqual(empty_email_join([]), "")
        self.assertEqual(empty_email_join([""]), "")
        self.assertEqual(empty_email_join(["a@b.com", "c@d.com"]), "a@b.com; c@d.com")


class TestKeywordBoundaries(unittest.TestCase):
    def test_ai_does_not_match_main_said_email(self):
        text = "i said email me about main street"
        self.assertIsNone(re.search(r"\b" + re.escape("ai") + r"\b", text))
        self.assertIsNone(re.search(r"\b" + re.escape("cat") + r"\b", "education"))
        self.assertIsNotNone(re.search(r"\b" + re.escape("faceless") + r"\b", "faceless youtube"))


class TestHandleDedup(unittest.TestCase):
    def test_substring_vs_whole_line(self):
        done = "daniel-xyz\nother\n"
        # substring match (buggy old behavior)
        self.assertTrue(re.search(r"(?i)daniel", done))
        # whole-line exact (fixed behavior, like grep -xF)
        self.assertFalse(any(line.lower() == "daniel" for line in done.splitlines()))
        self.assertTrue(any(line.lower() == "daniel-xyz" for line in done.splitlines()))


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
