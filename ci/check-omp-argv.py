#!/usr/bin/env python3
"""Check that the plain OMP wrapper preserves consumer argv."""
import argparse
import subprocess


def run(binary, *args):
    return subprocess.run([binary, *args], text=True, capture_output=True, timeout=30, check=True).stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--omp", required=True)
    parser.add_argument("--session-id", required=True)
    args = parser.parse_args()
    cases = (
        ("--system-prompt", "models"),
        ("--model", "--no-extensions"),
        ("--config", "overlay with spaces.yml"),
        ("--config", ""),
        ("--prewalk", "models", "--json"),
        ("--external-thinking=false", "models", "--json"),
        ("--no-prewalk", "models", "--json"),
        ("--no-judge", "models", "--json"),
        ("--no-spotlight", "models", "--json"),
        ("--offline", "models", "--json"),
        ("bash", "-c", "printf shell-command"),
        ("sh", "-c", "printf shell-command"),
        ("zsh", "-c", "printf shell-command"),
        ("launch", "--system-prompt", "models"),
        ("--", "--no-extensions", "--config", "literal"),
        ("--", "--resume", args.session_id),
        ("--", "update"),
    )
    for expected in cases:
        actual = tuple(run(args.omp, *expected).splitlines())
        assert actual == expected, (expected, actual)


if __name__ == "__main__":
    main()
