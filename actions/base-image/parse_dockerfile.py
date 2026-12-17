#!/usr/bin/env python3
"""Find the base image of a Dockerfile's final stage.

Usage: parse_dockerfile.py DOCKERFILE [NAME=VALUE ...]

The NAME=VALUE pairs are the build args the build passes. Prints JSON:
  {"name": "<image reference or empty for scratch>",
   "apt_upgrade": true|false}

apt_upgrade says whether the final stage (or a stage it builds on) runs
apt-get/apt upgrade, i.e. whether a rebuild picks up pending Debian security
updates. image-freshness only rebuilds for those when it does.
"""
import json
import re
import shlex
import sys

UPGRADE = re.compile(r"\bapt(?:-get)?\b[^;&|]*?\s(?:dist-|full-)?upgrade(?:\s|$)")
VAR = re.compile(r"\$\{(\w+)(?:(:?[-+])([^}]*))?\}|\$(\w+)")


def instructions(text):
    """Yield (keyword, rest) per instruction, joining continuation lines."""
    buf = ""
    for raw in text.splitlines():
        line = raw.rstrip()
        if line.lstrip().startswith("#"):
            continue
        if line.endswith("\\"):
            buf += line[:-1] + " "
            continue
        buf += line
        stripped = buf.strip()
        buf = ""
        if stripped:
            keyword, _, rest = stripped.partition(" ")
            yield keyword.upper(), rest.strip()
    if buf.strip():
        keyword, _, rest = buf.strip().partition(" ")
        yield keyword.upper(), rest.strip()


def expand(value, args):
    def repl(m):
        name = m.group(1) or m.group(4)
        op, word = m.group(2), m.group(3) or ""
        val = args.get(name, "")
        if op in (":-", "-"):
            return val if val else word
        if op in (":+", "+"):
            return word if val else ""
        return val

    return VAR.sub(repl, value)


def parse(text, build_args):
    global_args = {}
    stages = []  # dicts: base, alias, upgrade
    for keyword, rest in instructions(text):
        if keyword == "ARG" and not stages:
            for token in shlex.split(rest):
                name, sep, default = token.partition("=")
                value = build_args.get(name, default if sep else "")
                global_args[name] = value
        elif keyword == "FROM":
            tokens = [t for t in shlex.split(rest) if not t.startswith("--")]
            if not tokens:
                raise ValueError("FROM without image")
            alias = tokens[2].lower() if len(tokens) >= 3 and tokens[1].lower() == "as" else None
            stages.append({"base": expand(tokens[0], global_args), "alias": alias, "upgrade": False})
        elif keyword == "RUN" and stages and UPGRADE.search(rest):
            stages[-1]["upgrade"] = True

    if not stages:
        raise ValueError("no FROM instruction found")

    aliases = {s["alias"]: s for s in stages if s["alias"]}
    stage, upgrade, seen = stages[-1], False, set()
    while True:
        upgrade = upgrade or stage["upgrade"]
        base = stage["base"]
        if base.lower() in aliases and base.lower() not in seen:
            seen.add(base.lower())
            stage = aliases[base.lower()]
            continue
        break

    if "$" in base:
        raise ValueError(f"unresolved variable in base image: {base}")
    return {"name": "" if base == "scratch" else base, "apt_upgrade": upgrade}


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    build_args = {}
    for pair in sys.argv[2:]:
        name, _, value = pair.partition("=")
        build_args[name] = value
    with open(sys.argv[1], encoding="utf-8") as fh:
        print(json.dumps(parse(fh.read(), build_args)))


if __name__ == "__main__":
    main()
