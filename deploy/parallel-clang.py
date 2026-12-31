#!/usr/bin/env python3
"""Parallel Clang wrapper for large MoonBit-generated single-file C units.

MoonBit `--target native --release` emits a single multi-hundred-MB C file
(e.g. `moonhub_server.c`) containing tens of thousands of `static` function
definitions. Compiling that file on a single core dominates release builds.

When invoked as `clang -c ... -o <out.o> <large.c>` on a MoonBit-generated file
above `MOONHUB_PARALLEL_CC_MIN_MB` (default 20 MB), this wrapper:
1. Moves declarations/prototypes/externs into a shared precompiled header (PCH).
2. Moves static global initializers into a single `globals.c` unit.
3. Distributes function definitions across `N` LPT-balanced shards (`len**1.5`).
4. Compiles all shards in parallel with the exact incoming `clang` flags.
5. Combines the shard objects into `<out.o>` via `ld -r`.

Any other invocation (linking, small files, non-MoonBit layouts, single-core)
execs `clang` directly with zero behavioral change.
"""
import os
import re
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

CLANG = os.environ.get("MOONHUB_PARALLEL_CC_BIN", "clang")
MIN_BYTES = int(os.environ.get("MOONHUB_PARALLEL_CC_MIN_MB", "20")) * 1024 * 1024
MAX_SHARDS = int(os.environ.get("MOONHUB_PARALLEL_CC_MAX_SHARDS", "6"))


def fallback(argv):
    os.execvp(CLANG, [CLANG] + argv)


def parse_compile_invocation(argv):
    has_c = False
    out_path = None
    c_inputs = []
    base_flags = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "-c":
            has_c = True
        elif arg == "-o" and i + 1 < len(argv):
            out_path = argv[i + 1]
            i += 1
        elif arg.startswith("-o") and len(arg) > 2:
            out_path = arg[2:]
        elif not arg.startswith("-") and arg.endswith(".c"):
            c_inputs.append(arg)
        else:
            base_flags.append(arg)
            if arg in ("-I", "-isystem", "-D", "-U", "-include", "-x", "-target") and i + 1 < len(argv):
                i += 1
                base_flags.append(argv[i])
        i += 1
    if not has_c or not out_path or len(c_inputs) != 1:
        return None
    return c_inputs[0], out_path, base_flags


def split_moonbit_c(src_path):
    with open(src_path, "r", errors="replace") as f:
        lines = f.readlines()
    n = len(lines)
    preamble_end = next((idx for idx, l in enumerate(lines) if l.startswith("struct _M0")), -1)
    if preamble_end < 0:
        return None

    preamble = []
    globals_hdr = []
    globals_def = []
    i = 0
    while i < preamble_end:
        l = lines[i]
        if l.lstrip().startswith("#"):
            preamble.append(l)
            while lines[i].rstrip().endswith("\\") and i + 1 < preamble_end:
                i += 1
                preamble.append(lines[i])
            i += 1
            continue
        if (
            l
            and not l[0].isspace()
            and "(" in l
            and l.rstrip().endswith("{")
            and not l.startswith("static ")
            and not l.startswith("extern ")
        ):
            s = i
            brace = l.count("{") - l.count("}")
            while i + 1 < preamble_end and not (brace == 0 and lines[i] == "}\n"):
                i += 1
                brace += lines[i].count("{") - lines[i].count("}")
            blk = "".join(lines[s : i + 1])
            preamble.append(l.split("{", 1)[0].rstrip() + ";\n")
            globals_def.append(blk)
            i += 1
            continue
        preamble.append(l)
        i += 1

    funcs = []
    anon_id = 0
    in_funcs = False
    i = preamble_end
    while i < n:
        l = lines[i]
        if not l.strip():
            i += 1
            continue
        if l.startswith("#") or l.startswith("//"):
            if not in_funcs:
                preamble.append(l)
            i += 1
            continue
        s = i
        brace = l.count("{") - l.count("}")
        while i + 1 < n and not (brace == 0 and (lines[i].rstrip().endswith(";") or lines[i] == "}\n")):
            i += 1
            brace += lines[i].count("{") - lines[i].count("}")
        blk = "".join(lines[s : i + 1])
        i += 1

        first = blk.lstrip()
        if first.startswith(("struct ", "typedef ", "enum ")):
            if not (first.rstrip().endswith(";") and "=" in first and not first.rstrip().endswith("};")):
                preamble.append(blk)
                continue

        if blk.rstrip().endswith("}"):
            in_funcs = True
            if first.startswith("static "):
                blk = blk.replace("static ", "", 1)
            funcs.append(blk)
            continue

        if first.startswith("static "):
            stripped = first.rstrip()
            if stripped.endswith(");") and "=" not in stripped.split("(", 1)[0]:
                preamble.append(blk.replace("static ", "extern ", 1))
            else:
                body = blk.replace("static ", "", 1)
                if body.lstrip().startswith(("struct {", "struct\n{")):
                    anon_id += 1
                    tag = f"__mb_anon_{anon_id}"
                    body = re.sub(r"^(\s*)struct(\s*)\{", rf"\1struct {tag}\2{{", body, count=1)
                    depth = 0
                    eq_pos = -1
                    for idx, ch in enumerate(body):
                        if ch == "{":
                            depth += 1
                        elif ch == "}":
                            depth -= 1
                        elif ch == "=" and depth == 0:
                            eq_pos = idx
                            break
                    if eq_pos != -1:
                        globals_hdr.append("extern " + body[:eq_pos].rstrip().lstrip() + ";\n")
                        close_b = body.find("}", body.find("{"))
                        globals_def.append(f"struct {tag}" + body[close_b + 1 :])
                    else:
                        globals_hdr.append("extern " + body.lstrip())
                        globals_def.append(body)
                else:
                    depth = 0
                    eq_pos = -1
                    for idx, ch in enumerate(body):
                        if ch in "({[":
                            depth += 1
                        elif ch in ")}]":
                            depth -= 1
                        elif ch == "=" and depth == 0:
                            eq_pos = idx
                            break
                    decl = (body[:eq_pos].rstrip() + ";\n") if eq_pos != -1 else body
                    globals_hdr.append("extern " + decl.lstrip())
                    globals_def.append(body)
        else:
            preamble.append(blk)

    if len(funcs) < 4:
        return None
    return preamble, globals_hdr, globals_def, funcs


def main():
    argv = sys.argv[1:]
    parsed = parse_compile_invocation(argv)
    if parsed is None:
        fallback(argv)
    src_path, out_path, base_flags = parsed
    cpus = int(os.environ.get("MOONHUB_PARALLEL_CC_JOBS", "0")) or (os.cpu_count() or 1)
    shards_n = min(cpus, MAX_SHARDS)
    if shards_n < 2 or not os.path.isfile(src_path) or os.path.getsize(src_path) < MIN_BYTES:
        fallback(argv)

    t0 = time.time()
    src_bytes = os.path.getsize(src_path)
    split = split_moonbit_c(src_path)
    if split is None:
        fallback(argv)
    preamble, globals_hdr, globals_def, funcs = split
    t_split = time.time()

    with tempfile.TemporaryDirectory(prefix="moonhub-pcc-") as tmp:
        hdr_path = os.path.join(tmp, "common.h")
        pch_path = os.path.join(tmp, "common.h.pch")
        with open(hdr_path, "w") as f:
            f.writelines(preamble)
            f.writelines(globals_hdr)

        pch_res = subprocess.run(
            [CLANG] + base_flags + ["-x", "c-header", hdr_path, "-o", pch_path],
            capture_output=True,
            text=True,
        )
        if pch_res.returncode != 0:
            sys.stderr.write(pch_res.stderr)
            sys.exit(pch_res.returncode)
        t_pch = time.time()

        # Balance superlinear optimization cost across shards via LPT on len**1.5.
        bins = [[] for _ in range(shards_n)]
        weights = [0.0] * shards_n
        for fn in sorted(funcs, key=len, reverse=True):
            idx = min(range(shards_n), key=lambda k: weights[k])
            bins[idx].append(fn)
            weights[idx] += len(fn) ** 1.5

        jobs = []
        for k, b in enumerate(bins):
            if not b:
                continue
            sc = os.path.join(tmp, f"shard_{k}.c")
            with open(sc, "w") as f:
                f.writelines(b)
            jobs.append((sc, os.path.join(tmp, f"shard_{k}.o")))

        if globals_def:
            gc = os.path.join(tmp, "globals.c")
            with open(gc, "w") as f:
                f.writelines(globals_def)
            jobs.append((gc, os.path.join(tmp, "globals.o")))

        def compile_unit(pair):
            cfile, ofile = pair
            res = subprocess.run(
                [CLANG] + base_flags + ["-include-pch", pch_path, "-c", cfile, "-o", ofile],
                capture_output=True,
                text=True,
            )
            return res.returncode, res.stderr

        with ThreadPoolExecutor(max_workers=shards_n) as ex:
            results = list(ex.map(compile_unit, jobs))
        for rc, err in results:
            if err:
                sys.stderr.write(err)
            if rc != 0:
                sys.exit(rc)
        t_cc = time.time()

        out_dir = os.path.dirname(os.path.abspath(out_path))
        if out_dir:
            os.makedirs(out_dir, exist_ok=True)
        ld_res = subprocess.run(
            ["ld", "-r", "-o", out_path] + [o for _, o in jobs],
            capture_output=True,
            text=True,
        )
        if ld_res.returncode != 0:
            sys.stderr.write(ld_res.stderr)
            sys.exit(ld_res.returncode)
        t_ld = time.time()
        sys.stderr.write(
            f"[parallel-clang] {os.path.basename(src_path)} ({src_bytes / 1048576:.1f} MB, {len(funcs)} funcs, {shards_n} shards): "
            f"split={t_split - t0:.1f}s pch={t_pch - t_split:.1f}s cc={t_cc - t_pch:.1f}s ld={t_ld - t_cc:.1f}s total={t_ld - t0:.1f}s\n"
        )


if __name__ == "__main__":
    main()
