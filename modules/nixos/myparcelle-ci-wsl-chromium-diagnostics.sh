# shellcheck shell=bash

# Shared by the container probe and the host journal writer. Redact before
# truncating. A named credential's value can include arbitrary separators.
redact_chromium_stderr() (
  export LC_ALL=C
  tail -n 39 |
    tr -c '\12\40-\176' ' ' |
    sed -E \
      -e 's~([[:alpha:]][[:alnum:]+.-]*://)[^/?#[:space:]]+@~\1[REDACTED]@~g' \
      -e 's~((token|secret|password|passwd|authorization|bearer|cookie|key)["\x27]?([[:blank:]]*[:=][[:blank:]]*|[[:blank:]]+)).*~\1[REDACTED]~gI' \
      -e 's~[[:alnum:]+/_-]{32,}={0,2}~[REDACTED]~g' |
    cut -b 1-213
)
