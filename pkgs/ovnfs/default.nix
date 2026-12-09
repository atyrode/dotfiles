{
  buildGoModule,
  fetchFromGitHub,
  lib,
}:

buildGoModule (finalAttrs: {
  pname = "ovnfs";
  version = "0.13.1";

  src = fetchFromGitHub {
    owner = "stencil-hq";
    repo = "ovnfs";
    rev = "v${finalAttrs.version}";
    hash = "sha256-NUrCbzRrm8v/utUrm8Vn5f1JEE7lZyBboo6cokwokJ0=";
  };
  vendorHash = "sha256-WtbC6l/5Y7Nle1eOlNndpG6F/maxNmXvHXNUL9O0FRY=";

  env.CGO_ENABLED = 0;
  subPackages = [ "." ];
  ldflags = [
    "-s"
    "-w"
  ];

  # Unlike `go install …@vX.Y.Z`, building the archive stamps (devel) into
  # Go's build info. Supply the pin for display, not for the self-updater.
  # OVNFS_NO_AUTOSTART=1 makes every client verb fail on a daemon that does not
  # answer instead of spawning a private `ovnfs serve` (pkgs/ovnfs-guard sets it
  # on hosts where a system unit owns the daemon).
  postPatch = ''
    substituteInPlace main.go \
      --replace-fail 'c := &cli{autostart: true}' 'c := &cli{autostart: os.Getenv("OVNFS_NO_AUTOSTART") == ""}' \
      --replace-fail 'Version: "(devel)"' 'Version: "v${finalAttrs.version}"' \
      --replace-fail 'bi.Main.Version != ""' 'bi.Main.Version != "" && bi.Main.Version != "(devel)"'
  '';

  # The upstream integration suite requires live mounts, which Nix sandboxes
  # cannot provide. checks/omp/ovnfs.nix exercises the packaged CLI offline.
  doCheck = false;

  meta = {
    description = "Copy-on-write checkouts for coding agents";
    homepage = "https://github.com/stencil-hq/ovnfs";
    license = lib.licenses.mit;
    mainProgram = "ovnfs";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
})
