#!/usr/bin/env python3
"""Source patches that OpenResty needs in restricted (sandboxed) environments.

1. src/os/unix/ngx_darwin_init.c
   nginx reads a few BSD sysctls at startup and aborts if any read fails
   with something other than ENOENT. In a sandbox the read of
   net.inet.tcp.sendspace fails with EPERM, which kills nginx before it
   starts serving. The values are only used for tuning hints, so we log a
   warning and carry on.

Usage: _nginx_patches.py <nginx-source-dir>
"""
import os
import sys

DARWIN_INIT = os.path.join("src", "os", "unix", "ngx_darwin_init.c")

OLD = """        ngx_log_error(NGX_LOG_ALERT, log, err,
                      "sysctlbyname(%s) failed", sysctls[i].name);
        return NGX_ERROR;
    }
"""

NEW = """        /* a restricted environment may forbid reading this sysctl; the value
         * is only used for tuning hints, so warn instead of refusing to run */
        ngx_log_error(NGX_LOG_WARN, log, err,
                      "sysctlbyname(%s) failed", sysctls[i].name);
    }
"""

OLD_NCPU = """    ngx_cacheline_size = ngx_darwin_hw_cachelinesize;
    ngx_ncpu = ngx_darwin_hw_ncpu;
"""

NEW_NCPU = """    ngx_cacheline_size = ngx_darwin_hw_cachelinesize;
    ngx_ncpu = ngx_darwin_hw_ncpu;

    if (ngx_ncpu == 0) {
        ngx_ncpu = 1;
    }
"""


def patch(path, old, new):
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        content = fh.read()
    if new.strip() in content:
        return False
    if old not in content:
        return False
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(content.replace(old, new, 1))
    return True


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        return 2

    src = os.path.abspath(sys.argv[1])
    target = os.path.join(src, DARWIN_INIT)
    if not os.path.isfile(target):
        print("[patch] %s not found, skipping" % DARWIN_INIT)
        return 0

    changed = 0
    if patch(target, OLD, NEW):
        changed += 1
    if patch(target, OLD_NCPU, NEW_NCPU):
        changed += 1

    print("[patch] applied %d darwin init patch(es)" % changed)
    return 0


if __name__ == "__main__":
    sys.exit(main())
