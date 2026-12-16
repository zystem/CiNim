#!/usr/bin/env python3
"""Builds the fuzz targets of tests/fuzz/targets.nim for ClusterFuzzLite (the builder runs it from build.sh).

ClusterFuzzLite wants one program for each target in $OUT and, next to it, `<target>_seed_corpus.zip`. The harness (tests/fuzz/harness.nim) is one program that takes its target
from its own name when FUZZ_TARGET is not set, so it is built once and copied to the name of each target. The seeds are those of the targets themselves (tests/fuzz/mkcorpus.nim) and the
inputs that were once a find (tests/fuzz/regressions/<target>/). The flags are the builder's: CC, CXX, CFLAGS, CXXFLAGS and LIB_FUZZING_ENGINE (libFuzzer) with the sanitizer of SANITIZER.
Nothing is switched off here: the leaks are looked for too (the runner's default)."""
import os
import pathlib
import shutil
import subprocess
import sys
import zipfile


def need(name: str) -> str:
    value = os.environ.get(name, "")
    if not value:
        sys.exit(f"build.py: {name} is not set (it is the builder of ClusterFuzzLite that sets it)")
    return value


def run(args: list[str], **kw) -> None:
    print("+", " ".join(args), flush=True)
    subprocess.run(args, check=True, **kw)


def main() -> None:
    root = pathlib.Path.cwd()
    if not (root / "cinim.nimble").is_file():
        sys.exit(f"build.py: {root} is not the root of the repository (no cinim.nimble)")
    out = pathlib.Path(need("OUT"))
    work = pathlib.Path(need("WORK"))
    cc, cxx = need("CC"), need("CXX")
    cflags, cxxflags, engine = need("CFLAGS"), need("CXXFLAGS"), need("LIB_FUZZING_ENGINE")
    sanitizer = need("SANITIZER")
    if sanitizer not in ("address", "undefined"):
        # memory needs everything instrumented, the C library and OpenSSL too; coverage is not a fuzzing run
        sys.exit(f"build.py: the sanitizer {sanitizer} is not supported for the Nim targets (address and undefined are)")

    # the Nim types of the messages (build/nimproto/protos.nim), made by the repository's own tool
    run(["tools/proto/nim_flatten.sh", "build/nimproto"])

    harness = work / "harness"
    run(["nim", "c", "--hints:off", "--warnings:off", "-p:src", "--cc:clang", f"--clang.exe:{cc}", f"--clang.linkerexe:{cxx}",
         "-d:release", "-d:useMalloc", "-d:noSignalHandler", "--noMain:on", "--stackTrace:off",
         f"--passC:{cflags}", f"--passL:{cxxflags} {engine}", f"--nimcache:{work}/nimcache-harness", f"-o:{harness}", "tests/fuzz/harness.nim"])

    # the seeds are written by a plain program (no sanitizer): it only makes files
    mkcorpus = work / "mkcorpus"
    run(["nim", "c", "--hints:off", "--warnings:off", "-p:src", "--cc:clang", f"--clang.exe:{cc}", f"--clang.linkerexe:{cc}",
         f"--nimcache:{work}/nimcache-corpus", f"-o:{mkcorpus}", "tests/fuzz/mkcorpus.nim"])
    corpus = work / "corpus"
    shutil.rmtree(corpus, ignore_errors=True)
    names = subprocess.run([str(mkcorpus), str(corpus)], check=True, capture_output=True, text=True).stdout.split()
    if not names:
        sys.exit("build.py: mkcorpus named no target")

    out.mkdir(parents=True, exist_ok=True)
    for name in names:
        shutil.copy2(harness, out / name)
        with zipfile.ZipFile(out / f"{name}_seed_corpus.zip", "w", zipfile.ZIP_DEFLATED) as z:
            for prefix, d in (("seed", corpus / name), ("regression", root / "tests" / "fuzz" / "regressions" / name)):
                if d.is_dir():
                    for f in sorted(d.iterdir()):
                        if f.is_file():
                            z.write(f, f"{prefix}-{f.name}")
    print(f"build.py: {len(names)} targets in {out}")


if __name__ == "__main__":
    main()
