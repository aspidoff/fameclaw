#!/usr/bin/env python3
"""Add recent_titles (latest ~30 titles) and recent_title_views ("views<TAB>title" joined by ' || ') to a FameClaw channels CSV."""
import csv, re, sys, json, subprocess
from concurrent.futures import ThreadPoolExecutor
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
MULT = {'thousand': 1e3, 'million': 1e6, 'billion': 1e9}
src, dst = sys.argv[1], sys.argv[2]
rows = list(csv.DictReader(open(src, newline='')))
def unesc(s):
    try: return json.loads('"' + s + '"')
    except Exception: return s
def titles(url):
    try:
        html = subprocess.run(["curl", "-sL", "--max-time", "25", url.rstrip('/') + "/videos", "-H", "User-Agent: " + UA], capture_output=True, text=True, errors="replace").stdout
    except Exception:
        return "", ""
    out, outv = [], []
    for blk in html.split('"lockupViewModel":{')[1:]:
        m = re.search(r'"lockupMetadataViewModel":\{"title":\{"content":"((?:[^"\\]|\\.)*)"', blk) or re.search(r'"title":\{"content":"((?:[^"\\]|\\.)*)"', blk)
        v = re.search(r'"accessibilityLabel":"([\d.,]+) ?(thousand|million|billion)? views?"', blk)
        if m:
            t = unesc(m.group(1)); n = int(float(v.group(1).replace(',', '')) * MULT.get(v.group(2) or '', 1)) if v else 0
            out.append(t); outv.append(f"{n}\t{t}")
    return " || ".join(out), " || ".join(outv)
with ThreadPoolExecutor(6) as ex:
    res = list(ex.map(lambda r: titles(r['channel_url']), rows))
for r, (t, tv) in zip(rows, res):
    r['recent_titles'] = t; r['recent_title_views'] = tv
with open(dst, 'w', newline='') as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
print(len(rows), "rows;", sum(1 for r in rows if r['recent_titles']), "with titles")
