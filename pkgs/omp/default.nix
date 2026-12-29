{
  fetchurl,
  lib,
  makeBinaryWrapper,
  patchelf,
  stdenv,
}:

let
  version = "19.8.15";
  sources = {
    "x86_64-linux" = {
      asset = "omp-linux-x64";
      hash = "sha256-IhKPIOrxsotpcId1SEhRIM4zBh1A74QmIvTVMnhdC04=";
    };
    "aarch64-linux" = {
      asset = "omp-linux-arm64";
      hash = "sha256-5ROPvdU+XCohEf4EHugNOrdkqjH3kyLFw/XK+XwsyTM=";
    };
    "aarch64-darwin" = {
      asset = "omp-darwin-arm64";
      hash = "sha256-JIxhtbs5Rd7Sv6/zd1bby9RUUytczSFQ0MkkjF/hoZ8=";
    };
  };
  source =
    sources.${stdenv.hostPlatform.system}
      or (throw "Unsupported OMP platform: ${stdenv.hostPlatform.system}");
in
stdenv.mkDerivation {
  pname = "omp";
  inherit version;

  src = fetchurl {
    url = "https://github.com/can1357/oh-my-pi/releases/download/v${version}/${source.asset}";
    inherit (source) hash;
  };

  dontUnpack = true;
  dontPatchELF = true;
  dontStrip = true;

  nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [
    makeBinaryWrapper
    patchelf
  ];

  installPhase = ''
    runHook preInstall

    ${
      if stdenv.hostPlatform.isLinux then
        ''
          # omp is a Bun single-file executable. It re-execs itself
          # (process.execPath) to spawn its subprocess workers
          # (__omp_worker_stt & co), so it must run as the binary itself,
          # not via an `ld.so <binary>` wrapper: that makes process.execPath
          # the loader and every worker dies with `error while loading
          # shared libraries: __omp_worker_*` (exit 127). Patch PT_INTERP in
          # place instead -- --set-interpreter rewrites one page and leaves
          # the appended Bun payload intact (--set-rpath relocates sections
          # and segfaults it).
          install -Dm755 "$src" "$out/libexec/omp"
          patchelf --set-interpreter ${stdenv.cc.bintools.dynamicLinker} "$out/libexec/omp"

          # The speech workers dlopen a downloaded manylinux prebuilt
          # (sherpa-onnx.node) that needs libstdc++/libgcc_s; under the pinned
          # loader those are not on the default search path. Expose them via
          # the wrapper -- the re-exec'd workers inherit the env, and execPath
          # stays correct because the wrapper execs the patched binary itself.
          # A binary wrapper keeps the caller's argv0, which omp reports as the
          # command that restores a chat.
          makeWrapper "$out/libexec/omp" "$out/bin/omp" \
            --inherit-argv0 \
            --suffix LD_LIBRARY_PATH : ${lib.makeLibraryPath [ stdenv.cc.cc.lib ]}
        ''
      else
        ''
          install -Dm755 "$src" "$out/bin/omp"
        ''
    }

    runHook postInstall
  '';

  postFixup = ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME" "$out/share/zsh/site-functions"
    "$out/bin/omp" completions zsh > "$out/share/zsh/site-functions/_omp"
  '';

  meta = {
    description = "AI coding agent for the terminal";
    homepage = "https://github.com/can1357/oh-my-pi";
    license = lib.licenses.mit;
    mainProgram = "omp";
    platforms = builtins.attrNames sources;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
  };
}
