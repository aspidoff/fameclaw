#!/bin/bash
# Find related YouTube channels by checking recommended/related videos
# on a creator's top 3 most-viewed videos.
#
# Usage: ./find_related_channels.sh <youtube_channel_url> [count]
# Example: ./find_related_channels.sh "https://youtube.com/@DerekKumo" 10
#
# Outputs unique channel handles sorted by frequency (most recommended first)

set -euo pipefail

UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
CHANNEL_URL="${1:-}"
COUNT="${2:-10}"
TMPDIR_WORK=$(mktemp -d)
trap "rm -rf $TMPDIR_WORK" EXIT

if [ -z "$CHANNEL_URL" ]; then
  echo "Usage: $0 <youtube_channel_url> [count]"
  exit 1
fi

CHANNEL_URL=$(echo "$CHANNEL_URL" | sed 's/[?#].*//' | sed 's:/*$::')

echo "=== Find Related Channels ==="
echo "Source: $CHANNEL_URL"
echo ""

# Step 1: Get channel's videos page and find top videos by view count
echo "[1/3] Fetching channel videos..."
# Sort by popular to get highest-viewed videos
curl -sL "${CHANNEL_URL}/videos?view=0&sort=p" -H "User-Agent: $UA" > "$TMPDIR_WORK/videos.html" 2>/dev/null || true

# Extract source channel handle to exclude it
SOURCE_HANDLE=$(echo "$CHANNEL_URL" | grep -oE '@[^/]+' | sed 's/@//' || true)
if [ -z "$SOURCE_HANDLE" ]; then
  # Try to get it from the page
  SOURCE_HANDLE=$(python3 -c "
import re
with open('$TMPDIR_WORK/videos.html', 'r', errors='replace') as f:
    html = f.read()
m = re.search(r'\"vanityChannelUrl\":\"[^\"]*/@([^\"]+)\"', html)
print(m.group(1) if m else '')
" 2>/dev/null || true)
fi
echo "  Source handle: @${SOURCE_HANDLE}"

# Get video IDs with view counts, pick top 3
python3 - "$TMPDIR_WORK/videos.html" "$TMPDIR_WORK/top_videos.txt" << 'PYEOF'
import sys, re
html = open(sys.argv[1], 'r', errors='replace').read()
MULT = {'thousand': 1e3, 'million': 1e6, 'billion': 1e9}
paired = []
for blk in html.split('"lockupViewModel":{')[1:]:
    mid = re.search(r'"contentId":"([\w-]{11})"', blk)
    mv = re.search(r'"accessibilityLabel":"([\d.,]+) ?(thousand|million|billion)? views?"', blk)
    if mid and mv:
        paired.append((mid.group(1), int(float(mv.group(1).replace(',', '')) * MULT.get(mv.group(2) or '', 1))))
if not paired:
    for m in re.finditer(r'"videoId":"([\w-]{11})".{0,1500}?"viewCountText":\{"simpleText":"([\d,]+) views?"', html, re.S):
        paired.append((m.group(1), int(m.group(2).replace(',', ''))))
seen = set(); uniq = []
for v, n in paired:
    if v not in seen:
        seen.add(v); uniq.append((v, n))
uniq.sort(key=lambda x: x[1], reverse=True)
with open(sys.argv[2], 'w') as f:
    for vid, views in uniq[:3]:
        f.write(f'{vid}\t{views}\n')
        print(f'  Video {vid} ({views:,} views)')
PYEOF

echo ""
echo "[2/3] Fetching related videos from top 3..."

# Step 2: For each top video, fetch the watch page and extract related video channels
RELATED_FILE="$TMPDIR_WORK/related_channels.txt"
touch "$RELATED_FILE"

while IFS=$'\t' read -r VIDEO_ID VIEW_COUNT; do
  [ -z "$VIDEO_ID" ] && continue
  echo "  Scanning related videos for $VIDEO_ID..."
  
  curl -sL "https://www.youtube.com/watch?v=${VIDEO_ID}" \
    -H "User-Agent: $UA" > "$TMPDIR_WORK/watch_${VIDEO_ID}.html" 2>/dev/null || true
  
  python3 - "$TMPDIR_WORK/watch_${VIDEO_ID}.html" "$SOURCE_HANDLE" >> "$RELATED_FILE" << 'PYEOF'
import sys, re
html = open(sys.argv[1], 'r', errors='replace').read()
source_handle = sys.argv[2].lower()
i = html.find('"secondaryResults"')
region = html[i:] if i >= 0 else html
channels = {}
for m in re.finditer(r'"canonicalBaseUrl":"/@([^"]+)"', region):
    h = m.group(1)
    if h.lower() != source_handle:
        channels[h] = h
for handle, name in channels.items():
    print(f'{handle}\t{name}')
PYEOF

done < "$TMPDIR_WORK/top_videos.txt"

echo ""
echo "[3/3] Ranking related channels..."

# Step 3: Count frequency (channels appearing in multiple video recommendations rank higher)
python3 - "$RELATED_FILE" "$COUNT" << 'PYEOF'
import sys
from collections import Counter

channel_counts = Counter()
channel_names = {}

with open(sys.argv[1]) as f:
    for line in f:
        line = line.strip()
        if '\t' not in line:
            continue
        handle, name = line.split('\t', 1)
        channel_counts[handle] += 1
        channel_names[handle] = name

count = int(sys.argv[2])

print(f"\nFound {len(channel_counts)} unique related channels")
print(f"Top {min(count, len(channel_counts))} by recommendation frequency:\n")
print(f"{'#':<4} {'Channel':<35} {'Handle':<25} {'Freq'}")
print("-" * 70)

for i, (handle, freq) in enumerate(channel_counts.most_common(count), 1):
    name = channel_names[handle]
    print(f"{i:<4} {name:<35} @{handle:<24} {freq}x")
    # Also output in machine-readable format to stderr
    print(f"HANDLE:@{handle}", file=sys.stderr)
PYEOF
