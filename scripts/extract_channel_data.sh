#!/bin/bash
# Extract YouTube channel data: email, subscribers, avg views, and video stats
# Appends a row to a CSV file
#
# Usage: ./extract_channel_data.sh <youtube_channel_url> [output_file]
# Example: ./extract_channel_data.sh "https://youtube.com/@tbpnlive" channels.csv

set -euo pipefail

UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
EMAIL_RE='[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}'
JUNK_EMAILS='@skool\.com\|@linktr\.ee\|@selar\.com\|@geni\.us\|@gumroad\.com\|@anthropic\.com\|@openai\.com\|@shopify\.com\|@substack\.com\|@beacons\.ai\|@stan\.store\|@kajabi\.com\|@teachable\.com\|@wix\.com\|@squarespace\.com\|@godaddy\.com\|@contentrewards\.com\|example\.\|email\.com\|sentry\.\|domain\.\|wixpress\.\|placeholder\|noreply\|no-reply\|@google\.\|@youtube\.\|@gstatic\.'

CHANNEL_URL="${1:-}"
OUTPUT="${2:-channel_data.csv}"
TMPDIR_WORK=$(mktemp -d)
trap "rm -rf $TMPDIR_WORK" EXIT

if [ -z "$CHANNEL_URL" ]; then
  echo "Usage: $0 <youtube_channel_url> [output_file.csv]"
  exit 1
fi

CHANNEL_URL=$(echo "$CHANNEL_URL" | sed 's/[?#].*//' | sed 's:/*$::')

echo "=== YouTube Channel Data Extractor ==="
echo "Channel: $CHANNEL_URL"
echo ""

# Fetch pages and save to temp files
echo "[1/3] Fetching channel..."
curl -sL "$CHANNEL_URL" -H "User-Agent: $UA" > "$TMPDIR_WORK/main.html" 2>/dev/null || true
curl -sL "${CHANNEL_URL}/videos" -H "User-Agent: $UA" > "$TMPDIR_WORK/videos.html" 2>/dev/null || true

# Extract stats with Python (reads from temp files)
echo "[2/3] Extracting stats..."
python3 - "$TMPDIR_WORK/main.html" "$TMPDIR_WORK/videos.html" "$CHANNEL_URL" "$TMPDIR_WORK/stats.txt" << 'PYEOF'
import sys, re, json, urllib.parse

main_file, videos_file, channel_url, out_file = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

with open(main_file, 'r', errors='replace') as f:
    yt = f.read()
with open(videos_file, 'r', errors='replace') as f:
    vids = f.read()

def unesc(s):
    try:
        return json.loads('"' + s + '"')
    except Exception:
        return s.replace('\\n', ' ').replace('\\u0026', '&')

def human(n):
    if n >= 1_000_000: return ('%.2f' % (n / 1e6)).rstrip('0').rstrip('.') + 'M'
    if n >= 1_000: return ('%.1f' % (n / 1e3)).rstrip('0').rstrip('.') + 'K'
    return str(n)

MULT = {'thousand': 1e3, 'million': 1e6, 'billion': 1e9, 'K': 1e3, 'M': 1e6, 'B': 1e9}
def to_num(num, unit):
    try:
        return int(float(num.replace(',', '')) * MULT.get((unit or '').strip(), 1))
    except Exception:
        return 0

r = {}

# Name (strip trailing whitespace; YouTube pads some names)
m = re.search(r'"channelMetadataRenderer":\{"title":"([^"]+)"', yt) or re.search(r'"pageTitle":"([^"]+)"', yt) or re.search(r'"ownerChannelName":"([^"]+)"', yt)
r['name'] = unesc(m.group(1)).strip() if m else 'unknown'

# Handle
m = re.search(r'@([a-zA-Z0-9_.-]+)', channel_url)
r['handle'] = '@' + m.group(1) if m else ''

# Subscribers + total videos: new header exposes "20.5 thousand subscribers, 256 videos"
subs_num = 0
m = None
for mm_ in re.finditer(r'"accessibilityLabel":"([\d.,]+) ?(thousand|million|billion)? subscribers?(?:, ([\d.,]+[KMB]?) videos?)?"', yt):
    if m is None or (mm_.group(3) and not m.group(3)):
        m = mm_
if m:
    subs_num = to_num(m.group(1), m.group(2))
    r['subscribers'] = human(subs_num)
    r['total_videos'] = m.group(3) or ''
else:
    r['subscribers'] = ''
    for p in [r'"subscriberCountText":"([^"]+)"', r'"subscriberCountText":\{"simpleText":"([^"]+)"', r'"content":"([\d.]+[KMB]? subscribers)"']:
        m = re.search(p, yt)
        if m:
            s = m.group(1).replace(' subscribers', '').strip()
            mm = re.match(r'([\d.,]+)([KMB])?', s)
            if mm:
                subs_num = to_num(mm.group(1), mm.group(2))
                r['subscribers'] = human(subs_num)
            break
    r['total_videos'] = ''
    for p in [r'"([\d,.]+[KMB]?) videos"', r'([\d,.]+[KMB]?) videos']:
        m = re.search(p, yt)
        if m:
            r['total_videos'] = m.group(1).strip(); break
if not r.get('total_videos'):
    for p_ in [r'"([\d.,]+[KMB]?) videos"', r'"content":"([\d.,]+[KMB]?) videos"', r'([\d,.]+[KMB]?) videos']:
        m_ = re.search(p_, yt)
        if m_:
            r['total_videos'] = m_.group(1).strip(); break
r['subs_num'] = str(subs_num)

# Videos: parse each lockupViewModel on the /videos page (new YouTube layout);
# fall back to the legacy viewCountText patterns.
videos = []
for blk in vids.split('"lockupViewModel":{')[1:]:
    mid = re.search(r'"contentId":"([\w-]{11})"', blk)
    mv = re.search(r'"accessibilityLabel":"([\d.,]+) ?(thousand|million|billion)? views?"', blk)
    mt = re.search(r'"title":\{"content":"((?:[^"\\]|\\.)*)"', blk) or re.search(r'"lockupMetadataViewModel":\{"title":\{"content":"((?:[^"\\]|\\.)*)"', blk)
    ma = re.search(r'"content":"([^"]*(?:ago|Streamed[^"]*))"', blk)
    if mid and mv:
        videos.append({'id': mid.group(1), 'views': to_num(mv.group(1), mv.group(2)),
                       'title': unesc(mt.group(1)) if mt else '', 'age': ma.group(1) if ma else ''})
if not videos:
    both = yt + vids
    for m in re.finditer(r'"viewCountText":\{"simpleText":"([\d,]+) views?"', both):
        videos.append({'id': '', 'views': to_num(m.group(1), ''), 'title': '', 'age': ''})
    for m in re.finditer(r'"simpleText":"([\d.]+)([KMB])? views?"', both):
        videos.append({'id': '', 'views': to_num(m.group(1), m.group(2)), 'title': '', 'age': ''})

def age_days(a):
    m = re.match(r'(?:Streamed )?(\d+)\s*(mo|min|month|sec|hour|day|week|year|s|m|h|d|w|y)', a or '')
    if not m: return None
    n, u = int(m.group(1)), m.group(2)
    return n * {'s':0,'sec':0,'m':0,'min':0,'h':0,'hour':0,'d':1,'day':1,'w':7,'week':7,'mo':30,'month':30,'y':365,'year':365}[u]

if videos:
    vs = sorted(v['views'] for v in videos)
    r['avg_views'] = str(int(sum(vs) / len(vs)))
    r['median_views'] = str(vs[len(vs) // 2])
    r['min_views'] = str(vs[0]); r['max_views'] = str(vs[-1])
    r['videos_sampled'] = str(len(vs))
    top = max(videos, key=lambda v: v['views'])
    r['top_video_title'] = top['title']
    r['top_video_url'] = ('https://www.youtube.com/watch?v=' + top['id']) if top['id'] else ''
    r['top_video_views'] = str(top['views'])
    r['videos_ge_5k'] = str(sum(1 for v in videos if v['views'] >= 5000))
    days = [age_days(v['age']) for v in videos if age_days(v['age']) is not None]
    r['uploads_last_90d'] = str(sum(1 for d in days if d <= 90)) if days else ''
    r['last_upload_age'] = videos[0]['age']
    r['top_video_ids'] = ','.join(v['id'] for v in sorted(videos, key=lambda v: -v['views'])[:3] if v['id'])
    r['latest_video_ids'] = ','.join(v['id'] for v in videos[:2] if v['id'])
    # Per-video evidence for scoring (same request — no extra fetches)
    titled = [v for v in videos if v.get('title')]
    r['recent_titles'] = ' || '.join(v['title'] for v in titled)
    r['recent_title_views'] = ' || '.join(f"{v['views']}\t{v['title']}" for v in titled)
else:
    for k in ['avg_views','median_views','min_views','max_views','top_video_title','top_video_url','top_video_views','videos_ge_5k','uploads_last_90d','last_upload_age','top_video_ids','latest_video_ids','recent_titles','recent_title_views']:
        r[k] = ''
    r['videos_sampled'] = '0'

# Description (full text kept separately for email/sponsor scans)
m = re.search(r'channelMetadataRenderer.*?"description":"((?:[^"\\]|\\.)*)"', yt)
full_desc = re.sub(r'\s+', ' ', unesc(m.group(1))).strip() if m else ''
r['description'] = full_desc[:200]
r['description_full'] = full_desc[:2000]

# External links: header links use ...redirect?...\u0026q=<url> (JSON-escaped ampersand), plus JSON-LD sameAs
urls = []
for m in re.finditer(r'youtube\.com/redirect\?([^"]+)', yt):
    qs = m.group(1).replace('\\u0026', '&')
    qm = re.search(r'(?:^|&)q=([^&"]+)', qs)
    if qm:
        urls.append(urllib.parse.unquote(qm.group(1)))
for m in re.finditer(r'"sameAs":\[([^\]]*)\]', yt):
    urls += re.findall(r'"(https?://[^"]+)"', m.group(1))
seen = []
for u in urls:
    if u not in seen: seen.append(u)
r['external_links'] = ' | '.join(seen)

# Social handles: only from the channel's own links/description, not the whole page (which includes recommendations/footers)
scope = r['external_links'] + ' ' + full_desc
platforms = {
    "x": r"(?<![\w.-])(?:twitter\.com|x\.com)/(@?[a-zA-Z0-9_]+)",
    "tiktok": r"tiktok\.com/@?([a-zA-Z0-9_.]+)",
    "instagram": r"instagram\.com/([a-zA-Z0-9_.]+)",
}
junk_handles = {"share", "intent", "web", "home", "search", "explore", "p", "reel", "about", "privacy", "terms", "login", "signup", "help", "settings", "i", "hashtag", "youtube"}
for platform, pattern in platforms.items():
    ms = [x.lstrip("@") for x in re.findall(pattern, scope, re.I)]
    ms = [x for x in ms if len(x) > 1 and x.lower() not in junk_handles]
    r[f"{platform}_handle"] = ms[0] if ms else ""

r['channel_url'] = channel_url

with open(out_file, 'w') as f:
    for k, v in r.items():
        f.write(f'{k}={v}\n')

PYEOF

# Read stats
get_stat() { grep "^$1=" "$TMPDIR_WORK/stats.txt" 2>/dev/null | sed "s/^$1=//" | head -1 || echo ""; }

NAME=$(get_stat name)
HANDLE_VAL=$(get_stat handle)
SUBS=$(get_stat subscribers)
TOTAL_VIDS=$(get_stat total_videos)
AVG_VIEWS=$(get_stat avg_views)
MEDIAN_VIEWS=$(get_stat median_views)
MIN_VIEWS=$(get_stat min_views)
MAX_VIEWS=$(get_stat max_views)
SAMPLED=$(get_stat videos_sampled)
DESC=$(get_stat description)
EXT_LINKS=$(get_stat external_links)
X_HANDLE=$(get_stat x_handle)
TIKTOK_HANDLE=$(get_stat tiktok_handle)
IG_HANDLE=$(get_stat instagram_handle)
SUBS_NUM=$(get_stat subs_num)
TOP_TITLE=$(get_stat top_video_title)
TOP_URL=$(get_stat top_video_url)
TOP_VIEWS=$(get_stat top_video_views)
GE5K=$(get_stat videos_ge_5k)
UP90=$(get_stat uploads_last_90d)
LAST_AGE=$(get_stat last_upload_age)
DESC_FULL=$(get_stat description_full)
TOP_IDS=$(get_stat top_video_ids)
LATEST_IDS=$(get_stat latest_video_ids)
RECENT_TITLES=$(get_stat recent_titles)
RECENT_TITLE_VIEWS=$(get_stat recent_title_views)

echo "  Name:        $NAME"
echo "  Handle:      $HANDLE_VAL"
echo "  Subscribers: $SUBS"
echo "  Videos:      $TOTAL_VIDS"
echo "  Avg views:   ${AVG_VIEWS:-n/a} (sampled ${SAMPLED:-0} videos)"
echo "  Median:      ${MEDIAN_VIEWS:-n/a}"
echo "  Range:       ${MIN_VIEWS:-n/a} - ${MAX_VIEWS:-n/a}"

# --- Find emails ---
echo ""
echo "[3/3] Finding emails..."
IMG_JUNK='\.png\|\.jpe\?g\|\.webp\|\.gif\|\.svg\|@2x\|@3x'
# Emails in the channel's own description (YouTube's About "business email" button is behind a captcha and is not reachable by curl)
YT_EMAILS=$(printf '%s\n' "$DESC_FULL" | grep -oiE "$EMAIL_RE" | sort -fu | grep -vi "$JUNK_EMAILS" | grep -vi "$IMG_JUNK" || true)
EMAIL_SOURCE=""
EMAIL_STATUS="none"
SITE_BLOCKED=0

# Candidate websites: domains the channel itself links to (header links / sameAs / description), then handle-based guesses as a fallback
SKIP_DOMAINS='skool\.com\|linktr\.ee\|gumroad\.com\|selar\.com\|geni\.us\|netlify\.app\|notion\.site\|beacons\.ai\|stan\.store\|bio\.link\|tinyurl\.com\|ow\.ly\|youtube\.com\|youtu\.be\|instagram\.com\|tiktok\.com\|twitter\.com\|^x\.com\|facebook\.com\|discord\.\|t\.me\|bit\.ly\|amzn\.\|amazon\.\|patreon\.com\|spotify\.com\|apple\.com\|google\.com\|twitch\.tv\|linkedin\.com\|reddit\.com\|whatsapp\.\|wa\.me\|snapchat\.com'
LINK_DOMAINS=$( { printf '%s\n' "$EXT_LINKS" | tr '|' '\n'; printf '%s\n' "$DESC_FULL" | grep -oE 'https?://[^ )"]+'; } | sed -E 's#^ *https?://##; s#/.*$##; s#^www\.##' | grep -v '^$' | grep -vi "$SKIP_DOMAINS" | sort -u | head -6 || true)
HANDLE_CLEAN=$(echo "$HANDLE_VAL" | sed 's/@//')
BASE_HANDLE=$(echo "$HANDLE_CLEAN" | sed -E 's/(live|official|hq|tv|channel|yt|tube)$//i' | tr '[:upper:]' '[:lower:]')
GUESS_DOMAINS=""
if [ -z "$LINK_DOMAINS" ]; then GUESS_DOMAINS=$(printf '%s\n%s\n' "${BASE_HANDLE}.com" "${HANDLE_CLEAN}.com" | sort -u); fi
OWN_SITE_EMAILS=""
for d in $LINK_DOMAINS $GUESS_DOMAINS; do
  TMP_BODY=$(mktemp)
  CODE=$(curl -sL -o "$TMP_BODY" -w "%{http_code}" "https://$d" --max-time 5 -H "User-Agent: $UA" 2>/dev/null || echo "000")
  BODY_SIZE=$(wc -c < "$TMP_BODY" 2>/dev/null | tr -d ' ' || echo 0)
  BODY_HINT=$(head -c 400 "$TMP_BODY" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
  rm -f "$TMP_BODY"
  # Treat 202 / tiny bodies / challenge markers as bot-blocked (not a usable site scan)
  if [ "$CODE" = "202" ] || { [ "$BODY_SIZE" -lt 1024 ] 2>/dev/null && echo "$BODY_HINT" | grep -qE 'challenge|just a moment|cf-browser|captcha|enable javascript'; }; then
    SITE_BLOCKED=1
    echo "  ⚠ $d unreadable (HTTP $CODE, ${BODY_SIZE}B) — site_blocked"
    continue
  fi
  if [ "$CODE" -ge 200 ] 2>/dev/null && [ "$CODE" -lt 400 ] 2>/dev/null; then
    FOUND=""
    for path in "/" "/contact" "/about" "/contact-us" "/business" "/partnerships" "/sponsor"; do
      PAGE_EMAILS=$(curl -sL "https://${d}${path}" --max-time 8 -H "User-Agent: $UA" 2>/dev/null | sed -E "s/\\\\?u003[ce]//g; s/%40/@/g; s/&#64;/@/g" | grep -oiE "$EMAIL_RE" | sort -u | grep -vi "$JUNK_EMAILS" | grep -vi "$IMG_JUNK" || true)
      [ -n "$PAGE_EMAILS" ] && FOUND=$(printf "%s\n%s" "$FOUND" "$PAGE_EMAILS")
    done
    FOUND=$(echo "$FOUND" | sort -fu | grep -v '^$' || true)
    if [ -n "$FOUND" ]; then
      echo "  From $d:"
      echo "$FOUND" | while read -r e; do echo "    ✅ $e"; done
      OWN_SITE_EMAILS=$(printf "%s\n%s" "$OWN_SITE_EMAILS" "$FOUND")
    fi
  fi
done

# Drop role/platform/placeholder local-parts (help@, support@, press@, etc.)
ROLE_LOCAL='^(help|support|press|legal|noreply|no-reply|privacy|abuse|billing|admin|webmaster|care|service|customerservice)@'
PLACEHOLDER_EMAIL='@(x|yourcompany|yourbusiness|yourdomain|domain|email|mysite|company)\.|info@your|\.png$|\.jpe?g$|\.svg$'
filter_emails() { printf '%s\n' "$1" | tr 'A-Z' 'a-z' | grep -v '^$' | grep -Ev "$ROLE_LOCAL" | grep -Evi "$PLACEHOLDER_EMAIL" | sort -u || true; }
YT_CLEAN=$(filter_emails "$YT_EMAILS")
SITE_CLEAN=$(filter_emails "$OWN_SITE_EMAILS")
ALL_EMAILS=$(printf "%s\n%s\n" "$YT_CLEAN" "$SITE_CLEAN" | grep -v '^$' | sort -u || true)
EMAIL_STR=$(printf '%s\n' "$ALL_EMAILS" | grep -v '^$' | paste -sd';' - | sed 's/;/; /g' || true)
[ -z "$ALL_EMAILS" ] && EMAIL_STR=""

# email_source / email_type / email_status metadata
if [ -n "$YT_CLEAN" ] && [ -n "$SITE_CLEAN" ]; then EMAIL_SOURCE="description+own-site"
elif [ -n "$YT_CLEAN" ]; then EMAIL_SOURCE="description"
elif [ -n "$SITE_CLEAN" ]; then EMAIL_SOURCE="own-site"
else EMAIL_SOURCE=""
fi
EMAIL_TYPE=$(python3 -c "
import re, sys
emails = [e for e in sys.argv[1].split(';') if e.strip()]
role = re.compile(r'^(help|support|press|legal|noreply|no-reply|privacy|abuse|billing|admin|webmaster|care|service|customerservice)@', re.I)
biz = re.compile(r'^(hello|hi|contact|collab|partnerships?|business|booking|info|team|work)@', re.I)
if not emails:
    print('')
elif all(role.search(e.strip()) for e in emails):
    print('role')
elif any(biz.search(e.strip()) for e in emails):
    print('business')
else:
    print('personal')
" "${EMAIL_STR}" 2>/dev/null || true)
if [ -n "$EMAIL_STR" ]; then EMAIL_STATUS="found"
elif [ "$SITE_BLOCKED" = "1" ]; then EMAIL_STATUS="site_blocked"
else EMAIL_STATUS="none"
fi

# Brand / company channel heuristic (official product channels, pricing language, press@)
BRAND_CHANNEL=$(python3 -c "
import re, sys
name, desc, email = sys.argv[1:4]
text = (name + ' ' + desc).lower()
signals = 0
if re.search(r'\\b(official|inc\\.?|llc|ltd|corp|company|platform|marketplace)\\b', text): signals += 1
if re.search(r'\\b(pricing|enterprise|sign up|get started|our product|our platform|customers? love)\\b', text): signals += 1
if re.search(r'\\bpress@', email, re.I) or re.search(r'\\b(press|media)@', email, re.I): signals += 1
if re.search(r'\\bofficial\\b', name, re.I): signals += 1
print('yes' if signals >= 2 else '')
" "$NAME" "$DESC_FULL" "$EMAIL_STR" 2>/dev/null || true)

# --- Sponsor / affiliate / competitor signals ---
# Scans the channel description and (when FAMECLAW_DEEP=1) the descriptions of the top-3 + 2 latest videos.
SIGNALS=$(python3 - "$TMPDIR_WORK" "$DESC_FULL" "$EXT_LINKS" "$TOP_IDS" "$LATEST_IDS" "${FAMECLAW_DEEP:-0}" << 'PYEOF2'
import sys, re, json, subprocess, urllib.parse
tmp, desc, ext, top_ids, latest_ids, deep = sys.argv[1:7]
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
text = desc + " " + ext
if deep == "1":
    for vid in [v for v in (top_ids + "," + latest_ids).split(",") if v][:5]:
        try:
            html = subprocess.run(["curl", "-sL", "--max-time", "15", "https://www.youtube.com/watch?v=" + vid, "-H", "User-Agent: " + UA], capture_output=True, text=True, errors="replace").stdout
            m = re.search(r'"shortDescription":"((?:[^"\\]|\\.)*)"', html)
            if m:
                try: text += " " + json.loads('"' + m.group(1) + '"')
                except Exception: text += " " + m.group(1)
        except Exception:
            pass
low = text.lower()
COMP = {"fameswap": r"fame ?swap", "flippa": r"flippa", "accs-market": r"accs[- ]?market", "swapd": r"swapd", "empire flippers": r"empire ?flippers", "toofame": r"toofame", "z2u": r"z2u\.com|\bz2u\b", "social tradia": r"social ?tradia", "epicnpc": r"epicnpc"}
comp = [k for k, p in COMP.items() if re.search(p, low)]
aff = bool(re.search(r"affiliate|sponsor|paid promotion|promo code|use code|discount code|coupon|referral|partner link|commission", low))
aff_domains = sorted(set(re.findall(r"(?:https?://)?([a-z0-9-]+\.[a-z]{2,})/(?:recommends?|go|link|ref|refer|aff|deal|partner|discount|promo)/", low)))
bizcontact = bool(re.search(r"business inquir|collab|partnership|sponsorship|brand deal|work with me|for inquiries|booking", low))
print(json.dumps({"competitors": "; ".join(comp), "affiliate_signals": "yes" if aff else "", "affiliate_hosts": "; ".join(aff_domains), "business_contact_hint": "yes" if bizcontact else ""}))
PYEOF2
)
sig() { printf '%s' "$SIGNALS" | python3 -c "import sys,json; print(json.load(sys.stdin).get('$1',''))" 2>/dev/null || true; }
COMPETITORS=$(sig competitors); AFF_SIG=$(sig affiliate_signals); AFF_HOSTS=$(sig affiliate_hosts); BIZ_HINT=$(sig business_contact_hint)

# --- Write CSV ---
echo ""
if [ ! -s "$OUTPUT" ]; then
  echo "channel_name,handle,subscribers,total_videos,avg_views,median_views,min_views,max_views,videos_sampled,email,description,external_links,x_handle,tiktok_handle,instagram_handle,channel_url,subs_num,top_video_title,top_video_url,top_video_views,videos_ge_5k,uploads_last_90d,last_upload_age,competitors_mentioned,affiliate_signals,affiliate_hosts,business_contact_hint,description_full,email_source,email_type,email_status,brand_channel,recent_titles,recent_title_views" > "$OUTPUT"
fi

csv_escape() { printf '"%s"' "$(printf '%s' "$1" | tr '\r\n' '  ' | sed 's/"/""/g')"; }

ROW="$(csv_escape "$NAME"),$(csv_escape "$HANDLE_VAL"),$(csv_escape "$SUBS"),$(csv_escape "$TOTAL_VIDS"),$(csv_escape "$AVG_VIEWS"),$(csv_escape "$MEDIAN_VIEWS"),$(csv_escape "$MIN_VIEWS"),$(csv_escape "$MAX_VIEWS"),$(csv_escape "$SAMPLED"),$(csv_escape "$EMAIL_STR"),$(csv_escape "$DESC"),$(csv_escape "$EXT_LINKS"),$(csv_escape "$X_HANDLE"),$(csv_escape "$TIKTOK_HANDLE"),$(csv_escape "$IG_HANDLE"),$(csv_escape "$CHANNEL_URL"),$(csv_escape "$SUBS_NUM"),$(csv_escape "$TOP_TITLE"),$(csv_escape "$TOP_URL"),$(csv_escape "$TOP_VIEWS"),$(csv_escape "$GE5K"),$(csv_escape "$UP90"),$(csv_escape "$LAST_AGE"),$(csv_escape "$COMPETITORS"),$(csv_escape "$AFF_SIG"),$(csv_escape "$AFF_HOSTS"),$(csv_escape "$BIZ_HINT"),$(csv_escape "$DESC_FULL"),$(csv_escape "$EMAIL_SOURCE"),$(csv_escape "$EMAIL_TYPE"),$(csv_escape "$EMAIL_STATUS"),$(csv_escape "$BRAND_CHANNEL"),$(csv_escape "$RECENT_TITLES"),$(csv_escape "$RECENT_TITLE_VIEWS")"
echo "$ROW" >> "$OUTPUT"

echo "✅ Saved to $OUTPUT"
echo ""
echo "=== Summary ==="
echo "  $NAME ($HANDLE_VAL)"
echo "  📊 $SUBS subs | $TOTAL_VIDS videos | ~${AVG_VIEWS:-?} avg views"
echo "  📧 ${EMAIL_STR:-no email found}"
echo "  🔗 X: ${X_HANDLE:-none} | TikTok: ${TIKTOK_HANDLE:-none} | IG: ${IG_HANDLE:-none}"
