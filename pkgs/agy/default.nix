{
  fetchurl,
  lib,
  patchelf,
  stdenv,
}:

let
  version = "1.5.27";
  build = "6126849739325440";
  sources = {
    "x86_64-linux" = {
      asset = "linux-x64/cli_linux_x64";
      hash = "sha256-cmW5sc5o/OTlsp4SvPuyxnoExnXVsfdpjtbWk+k0ItI=";
    };
    "aarch64-linux" = {
      asset = "linux-arm/cli_linux_arm64";
      hash = "sha256-vUi3xNgTR1IhVA7Q3G4be9xUA/enVC2rCn9CC9RK5U0=";
    };
    "x86_64-darwin" = {
      asset = "darwin-x64/cli_mac_x64";
      hash = "sha256-tvlTSxzzG5ybucNCxhcf7L8xnHie8hroUYMlz68p4/k=";
    };
    "aarch64-darwin" = {
      asset = "darwin-arm/cli_mac_arm64";
      hash = "sha256-kR28LAR82pv3/XDjg/5Nb2ylfQUdFxBKGzV+1wukrBg=";
    };
  };
  source =
    sources.${stdenv.hostPlatform.system}
      or (throw "Unsupported agy platform: ${stdenv.hostPlatform.system}");
in
stdenv.mkDerivation {
  pname = "agy";
  inherit version;

  src = fetchurl {
    url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-${build}/${source.asset}.tar.gz";
    inherit (source) hash;
  };

  sourceRoot = ".";
  dontPatchELF = true;
  dontStrip = true;

  nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [
    patchelf
  ];

  installPhase = ''
    runHook preInstall

    install -Dm755 antigravity "$out/bin/agy"
    ${lib.optionalString stdenv.hostPlatform.isLinux ''
      # Patch PT_INTERP to the Nix dynamic linker so agy runs on NixOS without
      # nix-ld. Note that this only resolves ELF loading: upstream agy's internal
      # exebox pivot_root sandbox must separately mount /nix inside
      # exebox.buildConfigFileTree for sandboxed commands to resolve /nix/store paths.
      patchelf --set-interpreter ${stdenv.cc.bintools.dynamicLinker} "$out/bin/agy"
    ''}

    runHook postInstall
  '';

  meta = {
    description = "Google Antigravity CLI (official release binary)";
    homepage = "https://antigravity.google/docs/cli/reference";
    license = lib.licenses.unfree;
    mainProgram = "agy";
    platforms = builtins.attrNames sources;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
  };
}
