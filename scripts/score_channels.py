#!/usr/bin/env python3
# Copyright (c) 2026 Pocketsnap Inc.
# Licensed under FSL-1.1-MIT. See LICENSE-FSL for terms.
# Companies over $1M/year revenue require a commercial license.
"""FameClaw Audience Matcher — Score scraped channels against a brand's audience profile.

Reads a CSV of scraped channels + an audience profile, outputs a scored/ranked CSV
with match scores, match type (demographic vs authority), and content category tags.

Usage:
    python3 score_channels.py --csv channels.csv --profile audience.json --output scored.csv
"""

import argparse
import csv
import json
import re
import sys
from collections import Counter

# Content category keywords — used to tag channels (word-boundary matched)
CATEGORY_KEYWORDS = {
    "Beauty & Skincare": [
        "beauty", "skincare", "makeup", "cosmetic", "skin care", "anti-aging",
        "foundation", "lipstick", "skinroutine", "get ready with me", "grwm",
        "dermatologist", "esthetician", "glow up", "hair care", "nails",
    ],
    "Fitness & Health": [
        "fitness", "workout", "gym", "exercise", "weight loss", "muscle",
        "nutrition", "supplement", "protein", "health", "wellness", "yoga",
        "crossfit", "running", "bodybuilding", "diet", "meal prep",
    ],
    "Tech & Gadgets": [
        "tech", "gadget", "smartphone", "laptop", "unboxing",
        "software", "coding", "programming", "robot",
        "computer", "iphone", "android", "camera", "gear",
    ],
    "Fashion & Lifestyle": [
        "fashion", "style", "outfit", "clothing", "thrift", "haul",
        "lookbook", "ootd", "wardrobe", "luxury", "lifestyle", "vlog",
        "aesthetic", "minimalist", "sustainable fashion",
    ],
    "Food & Cooking": [
        "food", "cooking", "recipe", "chef", "kitchen", "baking",
        "restaurant", "meal", "foodie", "taste test", "mukbang",
        "grocery", "healthy eating", "vegan", "keto",
    ],
    "E-commerce & Business": [
        "ecommerce", "e-commerce", "dropshipping", "shopify", "amazon fba",
        "entrepreneur", "business", "startup", "side hustle", "passive income",
        "make money", "online business", "selling", "retail", "wholesale",
    ],
    "TikTok & Social Media": [
        "tiktok", "tiktok shop", "social media", "instagram", "content creator",
        "influencer", "viral", "algorithm", "followers", "engagement",
        "monetization", "creator fund", "brand deal", "ugc",
    ],
    "Finance & Investing": [
        "finance", "investing", "stock", "crypto", "budget",
        "savings", "real estate", "trading", "wealth", "financial",
        "retirement", "credit", "debt", "tax",
    ],
    "Gaming": [
        "gaming", "gamer", "gameplay", "playthrough", "twitch",
        "esports", "console", "pc gaming", "minecraft", "fortnite",
        "call of duty", "nintendo", "xbox", "playstation",
    ],
    "Education & Tutorial": [
        "tutorial", "how to", "learn", "course", "education", "teach",
        "guide", "tips", "masterclass", "lesson", "training", "academy",
        "study", "school", "university",
    ],
    "Home & DIY": [
        "diy", "decor", "interior", "renovation", "garden",
        "organization", "cleaning", "furniture", "apartment",
        "craft", "handmade", "woodworking",
    ],
    "Parenting & Family": [
        "mom", "dad", "parent", "baby", "kid", "family", "toddler",
        "pregnancy", "motherhood", "fatherhood", "children", "newborn",
    ],
    "Pets & Animals": [
        "pet", "dog", "cat", "puppy", "kitten", "animal", "veterinarian",
        "pet care", "grooming", "rescue",
    ],
    "Travel & Outdoor": [
        "travel", "adventure", "outdoor", "camping", "hiking", "explore",
        "vacation", "destination", "backpacking", "road trip", "van life",
    ],
    # New niches (Fameswap / creator-economy run, Dec 2026)
    "Digital Assets & Account Marketplaces": [
        "buy account", "sell account", "buy channel", "sell channel",
        "channel for sale", "theme page", "account marketplace", "escrow",
        "flip account", "aged account", "social media account", "fameswap",
        "flippa", "accs market", "empire flippers",
    ],
    "Faceless / YouTube Automation": [
        "faceless", "youtube automation", "cash cow", "faceless youtube",
        "automation channel", "ai youtube", "compiled content",
    ],
    "TikTok Shop Affiliate": [
        "tiktok shop", "tiktok affiliate", "tiktok shop affiliate",
        "shop affiliate", "tiktok commission", "sample request",
    ],
    "Creator Economy & Creator Business": [
        "creator economy", "creator business", "creator fund", "brand deal",
        "sponsorship", "media kit", "rate card", "creator tools",
        "content business", "audience building",
    ],
    "AI Tools for Creators": [
        "ai tools", "ai for creators", "chatgpt", "midjourney",
        "ai editing", "ai thumbnail", "ai script", "generative ai",
    ],
    "Side Hustles / Make Money Online": [
        "side hustle", "make money online", "passive income", "mmo",
        "online income", "digital product", "print on demand",
    ],
}

# Authority signal keywords (word-boundary matched; avoid short substrings like "md"/"he")
AUTHORITY_SIGNALS = [
    "doctor", "dr.", "phd", "certified", "licensed", "registered",
    "professional", "expert", "specialist", "coach", "trainer", "therapist",
    "nutritionist", "dietitian", "pharmacist", "nurse", "engineer",
    "consultant", "advisor", "founder", "ceo", "years of experience",
    "board certified", "published", "award", "degree",
]

# Demographic signal patterns
AGE_PATTERNS = [
    (r"\b(?:teen|teenager|gen ?z)\b", "13-24"),
    (r"\b(?:college|university|student|20s)\b", "18-25"),
    (r"\b(?:millennial|30s|young professional)\b", "25-40"),
    (r"\b(?:40s|middle.?age|established)\b", "35-55"),
    (r"\b(?:50s|60s|senior|retired|boomer|mature)\b", "50+"),
]

GENDER_PATTERNS = [
    (r"\b(?:mom|mother|woman|women|girl|she|her|wife|feminine|queen|goddess|lady|ladies)\b", "female"),
    (r"\b(?:dad|father|man|men|guy|he|him|husband|masculine|king|bro|dude)\b", "male"),
]


def _kw_hit(kw, text):
    """Word-boundary keyword match (multi-word phrases allowed)."""
    parts = [re.escape(p) for p in kw.lower().split()]
    if not parts:
        return False
    if len(parts) == 1:
        return bool(re.search(r"\b" + parts[0] + r"\b", text))
    return bool(re.search(r"\b" + r"\s+".join(parts) + r"\b", text))


def categorize_channel(name, handle, description, titles=""):
    """Tag a channel with content categories based on name + description + titles."""
    text = f"{name} {handle} {description} {titles}".lower()
    scores = {}

    for category, keywords in CATEGORY_KEYWORDS.items():
        hits = sum(1 for kw in keywords if _kw_hit(kw, text))
        if hits >= 2:
            scores[category] = hits

    sorted_cats = sorted(scores.items(), key=lambda x: -x[1])
    return [cat for cat, _ in sorted_cats[:3]]


def detect_authority(name, description):
    """Check for authority signals in channel info."""
    text = f"{name} {description}".lower()
    found = [sig for sig in AUTHORITY_SIGNALS if _kw_hit(sig, text)]
    return found


def detect_demographics(name, description):
    """Extract demographic signals from channel info."""
    text = f"{name} {description}".lower()
    demos = {}

    for pattern, age_range in AGE_PATTERNS:
        if re.search(pattern, text, re.I):
            demos["age_hint"] = age_range
            break

    for pattern, gender in GENDER_PATTERNS:
        if re.search(pattern, text, re.I):
            demos["gender_hint"] = gender
            break

    return demos


def _num(x):
    try:
        return int(float(str(x).replace(",", "").strip() or 0))
    except (TypeError, ValueError):
        return 0


def compute_match_score(channel_categories, channel_authority, channel_demos,
                        target_categories, target_demographics, target_authority_preferred,
                        row=None):
    """
    Score 0-100 how well a channel matches the audience profile.

    Base scoring:
    - Category overlap: 0-40 points
    - Demographic match: 0-20 points
    - Authority signals: 0-15 points (skipped when authority_preferred is false)
    Enrichment from extractor columns (when present):
    - Size fit / views / email / cadence / affiliate / competitor: up to ~25 pts
    """
    score = 0
    match_type = "none"
    reasons = []
    row = row or {}

    # Category match (0-40)
    if target_categories and channel_categories:
        target_set = set(c.lower() for c in target_categories)
        channel_set = set(c.lower() for c in channel_categories)
        overlap = target_set & channel_set
        if overlap:
            cat_score = min(40, len(overlap) * 20)
            score += cat_score
            reasons.append(f"category:{','.join(overlap)}")

    # Demographic match (0-20)
    demo_score = 0
    if target_demographics:
        t_age = target_demographics.get("age_range", "")
        t_gender = target_demographics.get("gender", "")
        c_age = channel_demos.get("age_hint", "")
        c_gender = channel_demos.get("gender_hint", "")

        if t_gender and c_gender:
            if t_gender.lower() == c_gender.lower():
                demo_score += 10
                reasons.append(f"gender:{c_gender}")
            elif t_gender.lower() == "all":
                demo_score += 5
        if t_age and c_age:
            if t_age in c_age or c_age in t_age:
                demo_score += 10
                reasons.append(f"age:{c_age}")

        # Interest keyword overlap from profile
        interests = target_demographics.get("interests") or []
        blob = " ".join([
            row.get("description_full") or row.get("description") or "",
            row.get("recent_titles") or "",
            row.get("top_video_title") or "",
        ]).lower()
        interest_hits = sum(1 for i in interests if i and i.lower() in blob)
        if interest_hits:
            demo_score = min(20, demo_score + min(10, interest_hits * 3))
            reasons.append(f"interests:{interest_hits}")

    score += demo_score
    if demo_score > 8:
        match_type = "demographic"

    # Authority (0-15) — only when preferred
    if target_authority_preferred and channel_authority:
        auth_score = min(15, len(channel_authority) * 8)
        score += auth_score
        reasons.append(f"authority:{','.join(channel_authority[:3])}")
        if auth_score >= 8:
            match_type = "authority" if match_type == "none" else "demographic+authority"

    # Extractor-signal enrichment (0-25)
    enrichment = 0
    subs = _num(row.get("subs_num"))
    if 5_000 <= subs <= 300_000:
        enrichment += 5
        reasons.append(f"size:{subs}")
    elif 1_000 <= subs < 5_000:
        enrichment += 2

    med = _num(row.get("median_views"))
    top = _num(row.get("top_video_views"))
    ge5 = _num(row.get("videos_ge_5k"))
    if ge5 >= 1 or top >= 5000 or med >= 2000:
        enrichment += 5
        reasons.append("views")

    email = (row.get("email") or "").strip()
    if email and email != ";":
        enrichment += 5
        reasons.append("email")
    elif (row.get("business_contact_hint") or "") == "yes":
        enrichment += 2
        reasons.append("biz_contact")

    up = _num(row.get("uploads_last_90d")) if row.get("uploads_last_90d") not in (None, "") else 0
    if up >= 3:
        enrichment += 3
        reasons.append("cadence")
    elif up >= 1:
        enrichment += 1

    if (row.get("affiliate_signals") or "") == "yes" or row.get("affiliate_hosts"):
        enrichment += 3
        reasons.append("affiliate")

    comps = (row.get("competitors_mentioned") or "").strip()
    if comps:
        enrichment -= 5  # already tied to a competitor marketplace
        reasons.append(f"competitor:{comps.split(';')[0].strip()}")

    if (row.get("brand_channel") or "") == "yes":
        enrichment -= 8
        reasons.append("brand_channel")

    score += enrichment

    if score == 0 and channel_authority and target_authority_preferred:
        score = 15
        match_type = "authority"

    return min(100, max(0, score)), match_type, reasons


def score_csv(input_csv, profile_json, output_csv):
    """Read channels CSV, score each against profile, write scored CSV."""
    with open(profile_json) as f:
        profile = json.load(f)

    target_categories = profile.get("target_categories", [])
    target_demographics = profile.get("target_demographics", {})
    target_authority = profile.get("authority_preferred", False)

    with open(input_csv, newline="", errors="replace") as f:
        reader = csv.DictReader(f)
        fieldnames = list(reader.fieldnames or [])
        rows = list(reader)

    extra_cols = ["content_category", "match_score", "match_type", "match_reasons"]
    out_fields = fieldnames + [c for c in extra_cols if c not in fieldnames]

    scored_rows = []
    for row in rows:
        name = row.get("channel_name") or ""
        handle = row.get("handle") or ""
        description = row.get("description_full") or row.get("description") or ""
        titles = row.get("recent_titles") or row.get("top_video_title") or ""

        categories = categorize_channel(name, handle, description, titles)
        authority = detect_authority(name, description)
        demographics = detect_demographics(name, description)

        score, match_type, reasons = compute_match_score(
            categories, authority, demographics,
            target_categories, target_demographics, target_authority,
            row=row,
        )

        out = dict(row)
        out["content_category"] = "; ".join(categories) if categories else "uncategorized"
        out["match_score"] = str(score)
        out["match_type"] = match_type
        out["match_reasons"] = "; ".join(reasons) if reasons else ""
        scored_rows.append((score, out))

    scored_rows.sort(key=lambda x: -x[0])

    with open(output_csv, "w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=out_fields, extrasaction="ignore")
        writer.writeheader()
        for score, row in scored_rows:
            writer.writerow(row)

    total = len(scored_rows)

    def has_email(r):
        e = (r.get("email") or "").strip()
        return bool(e and e != ";")

    with_email = sum(1 for _, r in scored_rows if has_email(r))
    high_match = sum(1 for s, _ in scored_rows if s >= 50)
    mid_match = sum(1 for s, _ in scored_rows if 25 <= s < 50)
    low_match = sum(1 for s, _ in scored_rows if 0 < s < 25)
    no_match = sum(1 for s, _ in scored_rows if s == 0)

    demo_count = sum(1 for _, r in scored_rows if "demographic" in (r.get("match_type") or ""))
    auth_count = sum(1 for _, r in scored_rows if "authority" in (r.get("match_type") or ""))

    print(f"\n=== Audience Match Results ===")
    print(f"  Total channels: {total}")
    print(f"  With email: {with_email}")
    print(f"  High match (50+): {high_match}")
    print(f"  Mid match (25-49): {mid_match}")
    print(f"  Low match (1-24): {low_match}")
    print(f"  No match: {no_match}")
    print(f"  Demographic matches: {demo_count}")
    print(f"  Authority matches: {auth_count}")
    print(f"\n  Output: {output_csv}")

    print(f"\n  Top 10 matches:")
    for i, (score, row) in enumerate(scored_rows[:10], 1):
        name = (row.get("channel_name") or "")[:30]
        handle = (row.get("handle") or "")[:20]
        email = "📧" if has_email(row) else "  "
        cat = (row.get("content_category") or "")[:40]
        mtype = (row.get("match_type") or "")[:15]
        print(f"  {i:>3}. [{score:>3}] {email} {name:<30} @{handle:<20} {mtype:<15} {cat}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="FameClaw Audience Matcher")
    parser.add_argument("--csv", required=True, help="Input channels CSV")
    parser.add_argument("--profile", required=True, help="Audience profile JSON")
    parser.add_argument("--output", required=True, help="Output scored CSV")
    args = parser.parse_args()

    score_csv(args.csv, args.profile, args.output)
