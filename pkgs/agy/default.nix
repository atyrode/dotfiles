{
  fetchurl,
  lib,
  patchelf,
  stdenv,
}:

let
  version = "1.5.31";
  build = "6688508300099584";
  sources = {
    "x86_64-linux" = {
      asset = "linux-x64/cli_linux_x64";
      hash = "sha256-Wqi371/pxdAIv87rnbatlRn1pL5LMtFXEeWZHpE40HY=";
    };
    "aarch64-linux" = {
      asset = "linux-arm/cli_linux_arm64";
      hash = "sha256-ghqo7TP8SUtT8Xixp3tvuem7tP0/nkHqMvtt7Rm+TQg=";
    };
    "x86_64-darwin" = {
      asset = "darwin-x64/cli_mac_x64";
      hash = "sha256-qU0sTwxZOMn/fccp/w3BnLb7Ka9JwFNPXJnzQKdfabY=";
    };
    "aarch64-darwin" = {
      asset = "darwin-arm/cli_mac_arm64";
      hash = "sha256-NHUtt4zuDoRvIlOF7Z2NXbAhoGwQZ1hji3eP3M3WXVE=";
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
