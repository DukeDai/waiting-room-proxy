#!/usr/bin/env python3
"""Make the nginx/OpenResty build scripts run under zsh.

Why: some sandboxes forbid bash from creating the temporary file it needs for
here-documents, which breaks every "cat << END" in nginx's auto/ scripts.
zsh keeps here-documents in memory, so we switch the build to zsh and restore
POSIX semantics with "emulate -L sh" plus "sh_word_split".

Usage: _shell_compat.py <wrapper-output-path> <source-dir> [source-dir ...]
"""
import os
import sys

# zsh keeps here-documents in memory, so the build works where bash is not
# allowed to create its here-document temp file. "modules" is a read-only
# zsh special variable and nginx's auto/modules assigns to it, so it has to
# be released first.
HEADER = """#!/bin/zsh
emulate -L sh
setopt sh_word_split
unset modules 2>/dev/null
"""

WRAPPER = """#!/bin/zsh
emulate -L sh
setopt sh_word_split
unset modules 2>/dev/null
if [ "$1" = "-c" ]; then
    shift
    eval "$1"
else
    source "$1"
fi
"""


def patch_file(path, wrapper_path):
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        content = fh.read()

    original = content

    # 1. shebang: /bin/sh -> zsh with POSIX emulation
    if content.startswith("#!/bin/sh"):
        content = HEADER + content[len("#!/bin/sh"):]
    elif content.startswith("#!/bin/zsh"):
        # already patched: refresh the header so changes take effect
        lines = content.split("\n")
        i = 0
        while i < len(lines) and (
            lines[i].startswith("#!")
            or lines[i].startswith("emulate ")
            or lines[i].startswith("setopt ")
            or lines[i].startswith("unset modules")
        ):
            i += 1
        content = HEADER + "\n".join(lines[i:])

    # 2. nginx hardcodes the shell used to run the auto/ helpers
    for old in ("NGX_AUTO=/bin/sh", "NGX_AUTORUN=/bin/sh"):
        if old in content:
            content = content.replace(old, old.replace("/bin/sh", wrapper_path))

    # 3. the perl wrapper runs the real nginx configure with "sh"; the inner
    #    configure carries its own zsh header, so call zsh directly
    content = content.replace('"sh ./configure', '"zsh ./configure')

    if content != original:
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(content)
        return True
    return False


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2

    wrapper_path = os.path.abspath(sys.argv[1])
    dirs = [os.path.abspath(d) for d in sys.argv[2:]]

    os.makedirs(os.path.dirname(wrapper_path), exist_ok=True)
    with open(wrapper_path, "w", encoding="utf-8") as fh:
        fh.write(WRAPPER)
    os.chmod(wrapper_path, 0o755)

    patched = []
    for src in dirs:
        candidates = [os.path.join(src, "configure")]
        auto_dir = os.path.join(src, "auto")
        for root, _dirs, files in os.walk(auto_dir):
            for name in files:
                candidates.append(os.path.join(root, name))

        for path in candidates:
            if not os.path.isfile(path):
                continue
            try:
                if patch_file(path, wrapper_path):
                    patched.append(path)
            except OSError:
                pass

    print("[compat] patched %d script(s) for zsh" % len(patched))
    return 0


if __name__ == "__main__":
    sys.exit(main())
