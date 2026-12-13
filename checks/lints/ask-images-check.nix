# The ask-images-check skill's command: it stops the images Tern drops silently
# and the ones not worth sending, for every supported format. Runs against real
# images generated here; see ask-images-check-test.bash for the contract.
{ pkgs }:

pkgs.runCommand "check-ask-images-check"
  {
    nativeBuildInputs = [
      pkgs.file
      pkgs.imagemagick
    ];
  }
  ''
    mkdir "$TMPDIR/work"
    bash ${./ask-images-check-test.bash} \
      ${../../modules/home/agents/skills/ask-images-check/check.sh} "$TMPDIR/work"
    mkdir "$out"
  ''
