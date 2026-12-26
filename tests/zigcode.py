#!/usr/bin/env python3
"""Zig source as the lint rules read it: a comment neither breaks a rule nor satisfies one. The lines keep
their numbers. Usage: zigcode.py [FILE...]   prints the code of the files, or of its input"""
import re
import sys

TEXT = r'''\\\\[^\n]*|"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*\''''


def code(text, strings=True):
    """text without its comments and the blanks before them; strings=False leaves "" of each string and character"""
    return re.sub(r"(%s)|[ \t]*//[^\n]*" % TEXT, lambda m: "" if m[1] is None else m[1] if strings else '""', text)


if __name__ == "__main__":
    for text in [open(f, encoding="utf-8").read() for f in sys.argv[1:]] or [sys.stdin.read()]:
        sys.stdout.write(code(text))
