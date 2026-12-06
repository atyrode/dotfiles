# shellcheck shell=bash

# Redact before ASCII normalization and truncation: replacing a byte with
# a space first could split a credential token and expose its suffix.
redact_chromium_stderr() (
  export LC_ALL=C
  tail -n 39 |
    sed -E \
      -e 's~(//)[^/?#[:space:]]+@~\1[REDACTED]@~g' \
      -e 's~(([^[:space:]=:,;"\x27]*(token|secret|passphrase|password|passwd|authorization|bearer|cookie|key)[^[:space:]=:,;"\x27]*)["\x27]?([[:blank:]]*[:=][[:blank:]]*|[[:blank:]]+)).*~\1[REDACTED]~gI' \
      -e 's~([^[:space:]=]+[[:blank:]]*=[[:blank:]]*)[^[:space:]]+~\1[REDACTED]~g' \
      -e 's~[[:alnum:]+/_-]{32,}={0,2}~[REDACTED]~g' |
    tr -c '\12\40-\176' ' ' |
    cut -b 1-213
)
