#!/usr/bin/env python3
"""Extract the packaging recipe from Himmelblau's generated Dockerfile.

Upstream builds its Fedora RPMs in containers rendered by
scripts/gen_dockerfiles.py. This prints the build dependencies (`deps`) or the
build-and-package command (`build`) of such a Dockerfile, so DINO builds the
RPMs exactly like upstream does. Any step this script doesn't know about makes
it fail, so upstream packaging changes get reviewed instead of silently skipped.
"""

import json
import re
import sys

CONTINUATION = re.compile(r"\\[ \t]*\n")
DNF_INSTALL = re.compile(r"\bdnf -y install (.+?)(?:&&|$)")
IGNORED = {"FROM", "VOLUME", "WORKDIR"}


def fail(message):
    sys.exit(f"upstream-recipe: {message}")


def instructions(text):
    for line in CONTINUATION.sub("", text).splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            keyword, _, args = line.partition(" ")
            yield keyword.upper(), args.strip()


def parse(text):
    deps, build = None, None
    for keyword, args in instructions(text):
        if keyword in IGNORED:
            continue
        if keyword == "ARG" and args.startswith("CARGO_PATCH_ARG="):
            continue
        if keyword == "ENV" and args.startswith("PATH=") and ".cargo/bin" in args:
            continue
        if keyword == "RUN":
            command = re.sub(r"^(--\S+\s+)+", "", args)
            if "sh.rustup.rs" in command and "cargo-generate-rpm" in command:
                # DINO installs the toolchain and cargo-generate-rpm itself.
                continue
            match = DNF_INSTALL.search(command)
            if match and deps is None:
                deps = match.group(1).split()
                continue
        if keyword == "CMD" and build is None:
            cmd = json.loads(args)
            if cmd[:2] != ["/bin/sh", "-c"] or len(cmd) != 3:
                fail(f"unexpected CMD: {args}")
            build = cmd[2]
            continue
        fail(f"unknown upstream build step, review it: {keyword} {args}")
    if not deps or not build:
        fail("no build dependencies or build command found")
    return deps, build


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("deps", "build"):
        sys.exit(f"usage: {sys.argv[0]} deps|build <Dockerfile>")
    with open(sys.argv[2], encoding="utf-8") as f:
        deps, build = parse(f.read())
    print("\n".join(deps) if sys.argv[1] == "deps" else build)


if __name__ == "__main__":
    main()
