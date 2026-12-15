"""iOS port: changes to the recompiled game's C that only the iOS build compiles.

The game's C (tools/recomp.py, in <tree>/build) is shared with the tree's other builds, so it is
not changed in place: build_mac.py (SSBU_IOS) compiles a patched copy, <out>/ios_patched/<module>/
<file>, of each file a patch here names, made again whenever the source or this file changes.

Each patch is a guest function and text replacements inside its body, each of which must match
exactly once there: a regenerated tree whose function no longer looks so stops the build rather
than compiling something else.

  alias pools (main 0x71037c9a20, at start-up: static constructors of main)
    The game reserves 62 GiB of the alias region (nn::os::AllocateAddressRegion) and splits it:
    [base, base + 60 GiB) for its memory pools - of which about 3 GiB are used, from the bottom -
    and [base + 60 GiB, + 0x7F200000) for another. An iPhone app without the extended-virtual-
    addressing entitlement cannot reserve that much address space (runtime/ios/ios_layout.h), so
    on iOS it reserves 10 GiB: 8 GiB, then the second part as large as before. On failure the
    game aborts (svcBreak) in this function."""
import hashlib
import os
import re

POOL_A = 0x200000000          # 8 GiB (60 GiB on the console)
POOL_TOTAL = 0x280000000      # POOL_A + 2 GiB (62 GiB on the console)

PATCHES = [
    ("main", "f_71037c9a20", [
        ("x_1 = 0ull | 0xF80000000ull;", f"x_1 = 0ull | {POOL_TOTAL:#x}ull;   /* (iOS port: tools/mac/ios_patches.py) */"),
        ("x_19 = x_8 + x_11;", f"x_19 = x_8 + {POOL_A:#x}ull;"),
        ("x_21 = x_8 + x_9;", f"x_21 = x_8 + {POOL_A:#x}ull + 0x7F200000ull;"),
        ("x_9 = 0ull | 0xF80000000ull;", f"x_9 = 0ull | {POOL_TOTAL:#x}ull;"),
    ]),
]

HERE = os.path.abspath(__file__)


def _function_span(text, fn):
    m = re.search(r"^[^\s].*\b%s\(Cpu \*c\) \{$" % re.escape(fn), text, re.M)
    if not m:
        return None
    end = text.find("\n}\n", m.end())
    return (m.start(), end + 3) if end >= 0 else None


def _index(src_dir, module, out):
    """Which file of the module holds each patched function (cached by the files' sizes and times)."""
    wanted = [fn for mod, fn, _ in PATCHES if mod == module]
    if not wanted:
        return {}
    cache = os.path.join(out, "ios_patched", module, "index.txt")
    stamp = {}
    for n in sorted(os.listdir(src_dir)):
        if n.startswith("g") and n.endswith(".c") and not n.startswith("._"):
            st = os.stat(os.path.join(src_dir, n))
            stamp[n] = f"{st.st_size}:{int(st.st_mtime)}"
    key = hashlib.sha1(repr(sorted(stamp.items())).encode()).hexdigest()
    if os.path.exists(cache):
        lines = open(cache).read().split("\n")
        if lines and lines[0] == key:
            found = dict(l.split("\t") for l in lines[1:] if "\t" in l)
            if all(fn in found for fn in wanted):
                return found
    found = {}
    for n in stamp:
        with open(os.path.join(src_dir, n), encoding="utf-8", errors="surrogateescape") as f:
            text = f.read()
        for fn in wanted:
            if fn not in found and re.search(r"^[^\s].*\b%s\(Cpu \*c\) \{$" % re.escape(fn), text, re.M):
                found[fn] = n
    missing = [fn for fn in wanted if fn not in found]
    if missing:
        raise SystemExit(f"ios_patches: {module} has no function {', '.join(missing)}: the game's C changed - see tools/mac/ios_patches.py")
    os.makedirs(os.path.dirname(cache), exist_ok=True)
    with open(cache, "w") as f:
        f.write(key + "\n" + "".join(f"{fn}\t{n}\n" for fn, n in found.items()))
    return found


def source(module, src_dir, fname, out):
    """The file to compile for <src_dir>/<fname>: a patched copy if a patch names it, else itself."""
    src = os.path.join(src_dir, fname)
    files = _index(src_dir, module, out)
    fns = [fn for fn, n in files.items() if n == fname]
    if not fns:
        return src
    with open(src, encoding="utf-8", errors="surrogateescape") as f:
        text = f.read()
    for mod, fn, edits in PATCHES:
        if mod != module or fn not in fns:
            continue
        span = _function_span(text, fn)
        if not span:
            raise SystemExit(f"ios_patches: cannot find the body of {fn} in {src}")
        body = text[span[0]:span[1]]
        for old, new in edits:
            if body.count(old) != 1:
                raise SystemExit(f"ios_patches: {fn} ({src}) has {body.count(old)} of {old!r}, not 1: the game's C changed")
            body = body.replace(old, new)
        text = text[:span[0]] + body + text[span[1]:]
    dst = os.path.join(out, "ios_patched", module, fname)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    old = None
    if os.path.exists(dst):
        with open(dst, encoding="utf-8", errors="surrogateescape") as f:
            old = f.read()
    if old != text:
        with open(dst, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
            f.write(text)
    return dst
