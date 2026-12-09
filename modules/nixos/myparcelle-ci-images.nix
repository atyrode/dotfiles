# Public images shared by the CI hosts and the optional WSL merge queue capacity.
{
  runnerImage = "ghcr.io/tyrode-dev/myparcelle-ci-runner@sha256:64fcb31a1d2cf0dc856ba37db5e9f6dd95f6796d4507600137ccc047e6d7f7d7";
  dindImage = "docker:28.5.2-dind@sha256:2a232a42256f70d78e3cc5d2b5d6b3276710a0de0596c145f627ecfae90282ac";

  # WSL warm set (modules/nixos/myparcelle-ci-wsl-slots.sh § Warm set): what a
  # fresh job engine would otherwise pull for every job. Each reference is
  # `repository:tag@digest`; the tag is the name a job asks for, the digest (of
  # the multi-platform index) is what the host fetches and verifies. A job that
  # asks for another tag simply downloads it. Refresh: `ci/update-pins.sh warm`.
  serviceImages = [
    # scripts/ci/postgres.ts (typecheck, previous-release continuity).
    "docker.io/library/postgres:17-alpine@sha256:f9cf3e1f0066f0eb0c48707d864f0ac5941e9ff454a072077d97a4d278d07d73"
    # deploy/keycloak/test-keycloak.compose.yaml (mail catcher of the sign-in lane).
    "docker.io/axllent/mailpit:v1.31.1@sha256:98b916bd3c8d61f7633a52d3ea2f58d00620cb01ca57ab59edde68c347a95365"
    # The builder `docker buildx create` boots for the sign-in test image.
    "docker.io/moby/buildkit:buildx-stable-1@sha256:baf6138eb8c37644800c7c913fba051e840ebb9ba13eaf92d92ef9a1712d0b4c"
  ];

  # The image myParcelle publishes from main with the Bun package cache of its
  # lockfile and the Bun binary of .bun-version (deploy/ci-runner-image/warm);
  # The package is PRIVATE: the host pulls it with a read-only registry
  # credential (docs/hosts.md § Warm set credential). myParcelle main run
  # 46636960470 (tag src-a018a2a726b765e5); the digest is the one that run's push step printed.
  warmImage = "ghcr.io/tyrode-dev/myparcelle-ci-warm@sha256:794a8596b9b925c40b116dc5c8d5bcc7d462c290806c2d776906fcfa4062845c";

  # The repository of a pinned reference as myparcelle-ci-wsl-images.py
  # `reference` normalizes it: no tag, no digest, `library/` and `docker.io/`
  # added to Docker Hub names. The skopeo policy admits exactly these.
  repositoryOf =
    lib: reference:
    let
      name = builtins.head (lib.splitString "@" reference);
      parts = lib.splitString "/" name;
      last = lib.last parts;
      untagged = lib.concatStringsSep "/" (
        lib.init parts ++ [ (builtins.head (lib.splitString ":" last)) ]
      );
      withLibrary = if lib.hasInfix "/" untagged then untagged else "library/${untagged}";
      first = builtins.head (lib.splitString "/" withLibrary);
    in
    if lib.hasInfix "." first || lib.hasInfix ":" first || first == "localhost" then
      withLibrary
    else
      "docker.io/${withLibrary}";
}
