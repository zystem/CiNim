# shellcheck shell=bash
# The builder of ClusterFuzzLite runs this file with `bash -eux $SRC/build.sh`, so it is a shell file whatever we want; it calls one program, the work is in build.py (Python).
cd -- "${SRC:?SRC is not set}/CiNim" || exit 1
exec python3 .clusterfuzzlite/build.py
