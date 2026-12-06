# shellcheck shell=bash

# Shared by the container probe and the host journal writer. Redact before
# truncating. Scrub every assignment; credential-like fields may span tokens.
redact_chromium_stderr() (
  export LC_ALL=C
  tail -n 39 |
    tr -c '\12\40-\176' ' ' |
    sed -E \
      -e 's~(//)[^/?#[:space:]]+@~\1[REDACTED]@~g' \
      -e 's~(([^[:space:]=:,;"\x27]*(token|secret|passphrase|password|passwd|authorization|bearer|cookie|key)[^[:space:]=:,;"\x27]*)["\x27]?([[:blank:]]*[:=][[:blank:]]*|[[:blank:]]+)).*~\1[REDACTED]~gI' \
      -e 's~([^[:space:]=]+[[:blank:]]*=[[:blank:]]*)[^[:space:]]+~\1[REDACTED]~g' \
      -e 's~[[:alnum:]+/_-]{32,}={0,2}~[REDACTED]~g' |
    cut -b 1-213
)
