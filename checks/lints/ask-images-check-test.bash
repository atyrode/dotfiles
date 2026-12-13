# shellcheck shell=bash
# The ask-images-check command against real images of each supported format: the
# images Tern would drop, the ones not worth sending, and the ones that pass.
#   bash ask-images-check-test.bash CHECK_SH WORKDIR
# ImageMagick and `file` are first on PATH.
set -euo pipefail
check=$1
cd "$2"

expect() { # label expected-status expected-output-pattern args...
  local label=$1 status=$2 pattern=$3 out rc=0
  shift 3
  out=$(bash "$check" "$@" 2>&1) || rc=$?
  [[ "$rc" -eq "$status" ]] || {
    printf 'FAIL %s: exit %s, wanted %s\n%s\n' "$label" "$rc" "$status" "$out" >&2
    exit 1
  }
  [[ "$out" =~ $pattern ]] || {
    printf 'FAIL %s: output does not match %s\n%s\n' "$label" "$pattern" "$out" >&2
    exit 1
  }
}

magick -size 800x500 plasma:fractal real.png
for ext in jpg webp gif; do magick real.png "real.$ext"; done
magick real.png -quality 90 real-lossless.webp
magick -size 1440x900 xc:white blank.png
magick -size 1440x900 xc:white blank.jpg
magick -size 1440x900 xc:white -fill red -draw 'rectangle 40,40,120,100' sparse.png
magick -size 4097x600 plasma:fractal wide.jpg
magick -size 600x4097 plasma:fractal tall.jpg
magick -size 4096x4096 plasma:fractal limit.jpg
magick -size 1500x300 plasma:fractal strip.jpg
printf 'not an image\n' >note.png

for f in real.png real.jpg real.webp real-lossless.webp real.gif; do
  expect "$f passes" 0 '^ok 800x500 ' "$f"
done
expect "side at the limit passes" 0 '^ok 4096x4096 ' limit.jpg
expect "wide image refused" 1 'TOO BIG 4097x600' wide.jpg
expect "tall image refused" 1 'TOO BIG 600x4097' tall.jpg
expect "blank png refused" 1 'BLANK\? 1440x900' blank.png
expect "blank jpeg refused" 1 'BLANK\? 1440x900' blank.jpg
expect "mostly empty capture refused" 1 'BLANK\? 1440x900' sparse.png
expect "strip warns but passes" 0 'WARN: very long' strip.jpg
expect "text named png refused" 1 'UNSUPPORTED' note.png
expect "missing file refused" 1 'MISSING: nope.png' nope.png
expect "one bad image fails the form" 1 'ok 800x500 .*BLANK\?' real.jpg blank.png
expect "no arguments is a usage error" 2 'usage:'

# Batch weight: each image passes alone, together they exceed the limit.
magick -size 1000x600 plasma:fractal -define png:compression-level=0 heavy-a.png
cp heavy-a.png heavy-b.png
expect "heavy image alone" 0 '^ok 1000x600' heavy-a.png
expect "batch over the limit refused" 1 'BATCH' heavy-a.png heavy-b.png
