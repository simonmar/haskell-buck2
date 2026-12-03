#!/usr/bin/env python3
"""Writes a package's registration (conf) without the fields that name its
libraries, for a package db that lets GHC compile against the package
without loading its code.

Usage: library_less_conf.py CONF OUT
"""

import sys

# Field names are case-insensitive.
LIBRARY_FIELDS = {
    "library-dirs",
    "library-dirs-static",
    "dynamic-library-dirs",
    "hs-libraries",
    "extra-libraries",
    "extra-libraries-static",
    "extra-ghci-libraries",
}


def library_less(conf: str) -> str:
    """`conf` without its library fields. A field starts at the beginning of
    a line, and its value may go on over the lines after it that start with
    whitespace."""
    out = []
    skip = False
    for line in conf.splitlines(keepends=True):
        if line[:1] not in (" ", "\t", "\n", "\r"):
            skip = line.split(":", 1)[0].strip().lower() in LIBRARY_FIELDS
        if not skip:
            out.append(line)
    return "".join(out)


def main() -> None:
    conf, out = sys.argv[1:]
    with open(conf) as f:
        text = f.read()
    with open(out, "w") as f:
        f.write(library_less(text))


if __name__ == "__main__":
    main()
