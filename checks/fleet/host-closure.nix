{
  budgets,
  ciHostToplevels ? { },
  hostConfigs,
  lib,
  pkgs,
  system,
}:

let
  # Only hosts this system can realise, and only those carrying a budget.
  # A foreign-system activation package cannot be built here, and the desktop
  # and WSL hosts are intentionally unbudgeted (fleet/host-budgets.json).
  budgeted = lib.filterAttrs (name: _config: budgets ? ${name}) hostConfigs;

  measure =
    name: homeConfig:
    let
      budget = budgets.${name};
      packageNames = lib.unique (map lib.getName homeConfig.config.home.packages);
      packageCount = builtins.length packageNames;
    in
    assert lib.assertMsg (packageCount <= budget.maxTopLevelPackages)
      "host ${name} installs ${toString packageCount} top-level packages, over its budget of ${toString budget.maxTopLevelPackages} (fleet/host-budgets.json)";
    {
      inherit name budget packageCount;
      closure = pkgs.closureInfo { rootPaths = [ homeConfig.activationPackage ]; };
    };

  measured = lib.mapAttrsToList measure budgeted;

  measuredCiHosts = lib.mapAttrsToList (name: toplevel: {
    inherit name;
    closure = pkgs.closureInfo { rootPaths = [ toplevel ]; };
  }) ciHostToplevels;

  enforceCiHost = m: ''
    ci_nar_bytes="$(cat ${m.closure}/total-nar-size)"
    ci_store_paths="$(wc -l < ${m.closure}/store-paths)"
    printf 'ci %s: %s NAR bytes, %s store paths\n' \
      ${lib.escapeShellArg m.name} "$ci_nar_bytes" "$ci_store_paths"
    if grep -iE 'omp-configured|clever-tools|atyrode-clever' ${m.closure}/store-paths >&2; then
      echo "CI host ${m.name} closure must not reference omp-configured or clever-tools" >&2
      failed=1
    fi
  '';

  enforce = m: ''
    nar_bytes="$(cat ${m.closure}/total-nar-size)"
    store_paths="$(wc -l < ${m.closure}/store-paths)"
    printf '%s: %s NAR bytes (max ${toString m.budget.maxNarBytes}), %s store paths (max ${toString m.budget.maxStorePaths}), ${toString m.packageCount} packages (max ${toString m.budget.maxTopLevelPackages})\n' \
      ${lib.escapeShellArg m.name} "$nar_bytes" "$store_paths"

    if [ "$nar_bytes" -gt ${toString m.budget.maxNarBytes} ]; then
      echo "host ${m.name} closure $nar_bytes exceeds its budget ${toString m.budget.maxNarBytes} (fleet/host-budgets.json)" >&2
      failed=1
    fi
    if [ "$store_paths" -gt ${toString m.budget.maxStorePaths} ]; then
      echo "host ${m.name} store path count $store_paths exceeds its budget ${toString m.budget.maxStorePaths} (fleet/host-budgets.json)" >&2
      failed=1
    fi

    report="$(jq -nc --argjson report "$report" \
      --arg host ${lib.escapeShellArg m.name} \
      --argjson narBytes "$nar_bytes" \
      --argjson storePaths "$store_paths" \
      '$report + [{
        host: $host,
        narBytes: $narBytes,
        storePaths: $storePaths,
        topLevelPackages: ${toString m.packageCount},
        maxNarBytes: ${toString m.budget.maxNarBytes},
        maxStorePaths: ${toString m.budget.maxStorePaths},
        maxTopLevelPackages: ${toString m.budget.maxTopLevelPackages}
      }]')"
  '';
in
pkgs.runCommand "check-host-closure-${system}"
  {
    nativeBuildInputs = [ pkgs.jq ];
  }
  ''
    failed=0
    report='[]'
    ${lib.concatMapStrings enforce measured}
    ${lib.concatMapStrings enforceCiHost measuredCiHosts}
    [ "$failed" -eq 0 ] || exit 1
    mkdir -p "$out"
    printf '%s' "$report" | jq . > "$out/host-closure.json"
  ''
