#!/usr/bin/env bash
# Gate for images put in an operator question (Tern renders them): prints one
# line per image and exits 1 if the form would lose any of them or one is not
# worth sending.
#   - a side over 4096 px, or a batch over 6 MB: Tern drops the image silently
#   - a file that is not a readable jpg, png, webp or gif, or does not exist
#   - a near-uniform image: its bytes per pixel are far below a real capture,
#     so it is blank, failed or almost all empty margin
# A very long or wide image only warns: split it into a few meaningful crops.
# The size test needs only `file`; it reads headers, never pixels, so the blank
# test is a compressed-size heuristic. Bash 3.2 compatible.
set -euo pipefail

max_side=4096
max_total=$((6 * 1024 * 1024))
# Compressed bytes per pixel (in thousandths) below which an image is blank or
# nearly all empty margin. A uniform 1440x900 PNG or JPEG is a few KB (about
# 3 thousandths); a 1440x900 capture with one small widget in a white page is
# about 8; real component and page captures start around 15.
blank_milli_bpp=10
# Longer side over this many times the shorter one: a strip, not a picture.
max_aspect=3

if [ "$#" -eq 0 ]; then
  echo "usage: check.sh IMAGE..." >&2
  exit 2
fi

total=0
bad=0
for f in "$@"; do
  if [ ! -f "$f" ]; then
    echo "MISSING: $f"
    bad=1
    continue
  fi
  desc=$(file -L -b "$f")
  case "$desc" in
    *"JPEG image"* | *"PNG image"* | *"WebP image"* | *"Web/P image"* | *"GIF image"*) ;;
    *)
      echo "UNSUPPORTED (not jpg, png, webp or gif): $f"
      bad=1
      continue
      ;;
  esac
  dims=$(printf '%s\n' "$desc" | grep -oE '[0-9]{2,5} ?x ?[0-9]{2,5}' | tail -1 | tr -d ' ')
  if [ -z "$dims" ]; then
    echo "UNREADABLE size: $f"
    bad=1
    continue
  fi
  w=${dims%x*}
  h=${dims#*x}
  s=$(wc -c <"$f" | tr -d ' ')
  total=$((total + s))
  if [ "$w" -gt "$max_side" ] || [ "$h" -gt "$max_side" ]; then
    echo "TOO BIG ${w}x${h}: $f (split at native size, never downscale: magick in -crop WxH +repage out-%d.jpg)"
    bad=1
    continue
  fi
  if [ $((s * 1000)) -lt $((w * h * blank_milli_bpp)) ]; then
    echo "BLANK? ${w}x${h} $((s / 1024)) KB is blank or nearly all empty: $f (look at it; crop to the content or drop it)"
    bad=1
    continue
  fi
  long=$w
  short=$h
  if [ "$h" -gt "$w" ]; then
    long=$h
    short=$w
  fi
  if [ "$long" -gt $((short * max_aspect)) ]; then
    echo "ok ${w}x${h} $((s / 1024)) KB: $f (WARN: very long; group it into a few meaningful crops)"
  else
    echo "ok ${w}x${h} $((s / 1024)) KB: $f"
  fi
done
if [ "$total" -gt "$max_total" ]; then
  echo "BATCH $((total / 1024)) KB > 6144 KB: save big PNGs as JPEG, or split across asks"
  bad=1
fi
exit "$bad"
