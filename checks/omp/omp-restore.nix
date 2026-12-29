{ lib, pkgs }:

# A chat Tern brings back runs through the installed launcher: the real omp
# names the launcher as its restore command, and the Tern plugin swaps the bare
# package for the installed `omp` in the commands Tern builds.
let
  # A stand-in for every omp a chat may have been started with: it says which
  # one ran, and with what.
  stub = label: ''
    #!${pkgs.runtimeShell}
    printf '%s\n' ${label} "$@"
  '';
  # Named like the real package: the plugin knows the bare one by its store path.
  bare = pkgs.runCommand "omp-0.0.0" { } ''
    mkdir -p "$out/bin" "$out/libexec"
    for program in "$out/bin/omp" "$out/libexec/omp"; do
      cp ${pkgs.writeText "bare-omp" (stub "bare")} "$program"
      chmod +x "$program"
    done
  '';
in
pkgs.runCommand "check-omp-restore"
  {
    nativeBuildInputs = [
      pkgs.luau
      pkgs.python3
      pkgs.zsh
    ];
  }
  ''
    cp ${./omp-restore-test.py} omp-restore-test.py
    cp ${../../ci/check-agent-context.py} check-agent-context.py
    python3 omp-restore-test.py \
      --plugin ${../../modules/home/tern/omp-launcher/host.luau} \
      --bare ${bare} \
      --raw ${lib.getExe pkgs.omp} \
      --configured ${lib.getExe pkgs.omp-configured}
    touch "$out"
  ''
