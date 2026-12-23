# shellcheck shell=bash
# What an agent commits as: the agents' GitHub App's bot, unsigned (the
# operator's signing key is his), crediting the operator through the global
# commit-msg hook (modules/home/git/commit-msg). omp's wrapper reads this for
# its process tree; the agents' git reads it again because omp's eval kernels
# keep no GIT_* variable. Only what is unset: a test may name its own committer.
export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-tyrode-dev-agents[bot]}"
export GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-366742266+tyrode-dev-agents[bot]@users.noreply.github.com}"
export GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-tyrode-dev-agents[bot]}"
export GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-366742266+tyrode-dev-agents[bot]@users.noreply.github.com}"
export ATYRODE_GIT_COAUTHOR="${ATYRODE_GIT_COAUTHOR:-Alex Tyrode <20166883+atyrode@users.noreply.github.com>}"

signing=0
while ((signing < ${GIT_CONFIG_COUNT:-0})); do
  key=GIT_CONFIG_KEY_$signing
  [[ ${!key:-} == commit.gpgsign ]] && break
  signing=$((signing + 1))
done
if ((signing == ${GIT_CONFIG_COUNT:-0})); then
  export "GIT_CONFIG_KEY_$signing=commit.gpgsign" "GIT_CONFIG_VALUE_$signing=false" GIT_CONFIG_COUNT=$((signing + 1))
fi
unset signing key
