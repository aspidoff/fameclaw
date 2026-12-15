#!/usr/bin/env python3
"""Profile-driven partner-checklist scorer.

Runs AFTER score_channels.py (or on a raw extractor CSV). Appends checklist
columns. Weights and keyword groups come from the audience profile's optional
`checklist` block so any brand can define its own partner fit rubric.

Usage:
    python3 checklist_score.py channels.csv scored_checklist.csv
    python3 checklist_score.py channels.csv scored_checklist.csv --profile examples/fameswap/audience.json
"""
import argparse
import csv
import json
import re
import sys

DEFAULT_CHECKLIST = {
    "brand_mention_key": "fameswap",
    "competitors": [
        "flippa", "accs-market", "swapd", "empire flippers",
        "toofame", "z2u", "social tradia", "epicnpc",
    ],
    "weights": {
        "buy_sell_intent": 25,
        "adjacent_niche": 10,
        "tutorial_style": 10,
        "affiliate_friendly": 15,
        "size_fit": 15,
        "public_email": 10,
        "niche_video_5k": 10,
        "cadence": 5,
        "competitor_penalty": -20,
        "brand_mention_bonus": 5,
    },
    "size_fit": {"full_min": 10000, "full_max": 150000, "ok_max": 300000, "micro_min": 5000},
    "patterns": {
        "buy_sell": r"\b(buy|bought|buying|sell|sold|selling|flip|flipping|purchase|purchased)\s+(?:a |an |the |my |your |any |old |aged |dead |failed |monetized |pre-?monetized |verified |tiktok |youtube |instagram |ig |facebook |x |twitter |theme |social media |shop |affiliate )*(?:account|channel|page|handle|profile)s?\b|\b(?:account|channel|theme page|social media account)s? (?:marketplace|for sale)\b|\b(escrow|fameswap|flippa|accs ?market|swapd|toofame|empire flippers)\b|dead (?:youtube )?channel",
        "niche": r"tiktok shop|tiktok affiliate|faceless|youtube automation|cash ?cow|side hustle|make money online|passive income|theme page|creator economy|creator business|content creator|ugc|ai tools?|digital product|dropship|e-?commerce",
        "tutorial": r"\b(how to|tutorial|guide|step[- ]by[- ]step|explained|beginner|full course|review)\b",
    },
}

PLATFORM_EMAIL = re.compile(
    r"@(skool|linktr|gumroad|selar|geni|shopify|substack|beacons|stan|kajabi|"
    r"teachable|wix|squarespace|godaddy|musicradiocreative|streamertemplates)\b",
    re.I,
)
ROLE_EMAIL = re.compile(
    r"^(help|support|press|legal|noreply|no-reply|privacy|abuse|billing|admin|"
    r"webmaster|care|service|customerservice|hello@(?:hostinger|kit|printify))",
    re.I,
)
PLACEHOLDER_EMAIL = re.compile(
    r"(@(?:x|yourcompany|yourbusiness|yourdomain|domain|email|mysite|company)\.|^u00|^%|\.(?:png|jpg|svg)$)",
    re.I,
)


def num(x):
    try:
        return int(float(x))
    except Exception:
        return 0


def load_checklist(profile_path):
    cfg = json.loads(json.dumps(DEFAULT_CHECKLIST))  # deep-ish copy
    if not profile_path:
        return cfg
    with open(profile_path) as f:
        profile = json.load(f)
    block = profile.get("checklist") or {}
    if "brand_mention_key" in block:
        cfg["brand_mention_key"] = block["brand_mention_key"]
    if "competitors" in block:
        cfg["competitors"] = [c.lower() for c in block["competitors"]]
    if "weights" in block:
        cfg["weights"].update(block["weights"])
    if "size_fit" in block:
        cfg["size_fit"].update(block["size_fit"])
    if "patterns" in block:
        cfg["patterns"].update(block["patterns"])
    # Allow brand name from profile root when checklist omits mention key
    if "brand_mention_key" not in block and profile.get("brand"):
        cfg["brand_mention_key"] = profile["brand"].lower().replace(" ", "")
    return cfg


def score_rows(rows, cfg):
    buy_re = re.compile(cfg["patterns"]["buy_sell"], re.I)
    niche_re = re.compile(cfg["patterns"]["niche"], re.I)
    tutor_re = re.compile(cfg["patterns"]["tutorial"], re.I)
    competitors = set(c.lower() for c in cfg["competitors"])
    w = cfg["weights"]
    sf = cfg["size_fit"]
    brand_key = (cfg.get("brand_mention_key") or "").lower()

    for r in rows:
        titles = [t for t in (r.get("recent_titles") or "").split(" || ") if t]
        n_buy = sum(1 for t in titles if buy_re.search(t))
        desc_buy = bool(buy_re.search(r.get("description_full") or ""))
        buy_w = w.get("buy_sell_intent", 25)
        buy = buy_w if n_buy >= 3 else int(buy_w * 0.8) if n_buy == 2 else int(buy_w * 0.6) if n_buy == 1 else int(buy_w * 0.32) if desc_buy else 0

        n_niche = sum(1 for t in titles if niche_re.search(t)) + (
            2 if niche_re.search(r.get("description_full") or "") else 0
        )
        niche_w = w.get("adjacent_niche", 10)
        niche = niche_w if n_niche >= 5 else int(niche_w * 0.6) if n_niche >= 2 else int(niche_w * 0.3) if n_niche >= 1 else 0

        tut_frac = (sum(1 for t in titles if tutor_re.search(t)) / len(titles)) if titles else 0
        tut_w = w.get("tutorial_style", 10)
        tut = tut_w if tut_frac >= 0.3 else int(tut_w * 0.5) if tut_frac >= 0.15 else 0

        aff_cap = w.get("affiliate_friendly", 15)
        aff = min(
            aff_cap,
            (8 if r.get("affiliate_signals") == "yes" else 0)
            + (4 if r.get("affiliate_hosts") else 0)
            + (3 if r.get("business_contact_hint") == "yes" else 0),
        )

        subs = num(r.get("subs_num"))
        size_w = w.get("size_fit", 15)
        if sf["full_min"] <= subs <= sf["full_max"]:
            size = size_w
        elif sf["full_max"] < subs <= sf.get("ok_max", 300000):
            size = int(size_w * 0.53)
        elif sf.get("micro_min", 5000) <= subs < sf["full_min"]:
            size = int(size_w * 0.4)
        elif 0 < subs < sf.get("micro_min", 5000):
            size = int(size_w * 0.13)
        else:
            size = 0

        emails = [e for e in re.split(r";\s*", r.get("email") or "") if e]
        good = [
            e
            for e in emails
            if not PLATFORM_EMAIL.search(e)
            and not ROLE_EMAIL.search(e)
            and not PLACEHOLDER_EMAIL.search(e)
        ]
        email_w = w.get("public_email", 10)
        email = email_w if good else int(email_w * 0.3) if r.get("business_contact_hint") == "yes" else 0

        ge5 = num(r.get("videos_ge_5k"))
        tv = [x.split("\t", 1) for x in (r.get("recent_title_views") or "").split(" || ") if "\t" in x]
        niche_big = sum(1 for n, t in tv if num(n) >= 5000 and (buy_re.search(t) or niche_re.search(t)))
        buy_big = sum(1 for n, t in tv if num(n) >= 5000 and buy_re.search(t))
        vid_w = w.get("niche_video_5k", 10)
        vid5 = (
            vid_w
            if (buy_big >= 1 or niche_big >= 3)
            else int(vid_w * 0.6)
            if niche_big >= 1
            else int(vid_w * 0.2)
            if ge5 >= 1
            else 0
        )

        up = num(r.get("uploads_last_90d")) if r.get("uploads_last_90d") != "" else 0
        cad_w = w.get("cadence", 5)
        cad = cad_w if up >= 3 else int(cad_w * 0.6) if up >= 1 else 0

        comps = set(c.strip().lower() for c in (r.get("competitors_mentioned") or "").split(";") if c.strip())
        tied = comps & competitors
        pen_w = w.get("competitor_penalty", -20)
        pen = pen_w if len(tied) >= 2 else int(pen_w / 2) if tied else 0

        bonus_w = w.get("brand_mention_bonus", 5)
        bonus = bonus_w if brand_key and brand_key in comps else 0

        total = max(0, min(100, buy + niche + tut + aff + size + email + vid5 + cad + pen + bonus))
        r.update(
            {
                "cl_buy_sell_intent": buy,
                "cl_adjacent_niche": niche,
                "cl_tutorial_style": tut,
                "cl_affiliate_friendly": aff,
                "cl_size_fit": size,
                "cl_public_email": email,
                "cl_niche_video_5k": vid5,
                "cl_cadence": cad,
                "cl_competitor_penalty": pen,
                "cl_brand_mention_bonus": bonus,
                "checklist_score": total,
                "niche_videos_ge_5k": niche_big,
                "buysell_videos_ge_5k": buy_big,
                "usable_email": "; ".join(good),
                "competitor_flags": "; ".join(sorted(tied)),
                "combined_score": round(0.75 * total + 0.25 * num(r.get("match_score")), 1),
                "fit_notes": ", ".join(
                    x
                    for x in [
                        f"{n_buy} buy/sell titles" if n_buy else ("buy/sell in bio" if desc_buy else ""),
                        f"{n_niche} niche hits" if n_niche else "",
                        "tutorial-heavy" if tut else "",
                        "affiliate links" if r.get("affiliate_signals") == "yes" else "",
                        f"{subs:,} subs" if subs else "",
                        f"{ge5} vids >=5K" if ge5 else "",
                        "competitor: " + "/".join(sorted(tied)) if tied else "",
                        f"mentions {brand_key}" if bonus else "",
                    ]
                    if x
                ),
            }
        )
    rows.sort(key=lambda r: -float(r["combined_score"]))
    return rows


def main():
    ap = argparse.ArgumentParser(description="FameClaw partner-checklist scorer")
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("--profile", help="Audience profile JSON with optional checklist block")
    args = ap.parse_args()

    cfg = load_checklist(args.profile)
    rows = list(csv.DictReader(open(args.src, newline="", errors="replace")))
    if not rows:
        print("0 scored ->", args.dst)
        open(args.dst, "w").write("")
        return
    rows = score_rows(rows, cfg)
    with open(args.dst, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(rows)
    print(len(rows), "scored ->", args.dst)


if __name__ == "__main__":
    main()
