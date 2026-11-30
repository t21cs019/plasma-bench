#!/usr/bin/env bash
# =============================================================================
# 1_move_legacy.sh — 過去の plasmatest（libiomp5）と NoFlush を ~/Library/legacy-iomp/ に移す（数秒）
#
#   ~/Library/plasma     → ~/Library/legacy-iomp/plasma
#   ~/Library/Tune_SSRFB → ~/Library/legacy-iomp/Tune_SSRFB
#   ~/Library/openblas はそのまま（0.3.28、libgomp。gomp の PLASMA が使う）
#   移した後も、過去の plasmatest が 11-25 と同じライブラリを読むことを md5 で確かめる。
#   元に戻すとき：mv ~/Library/legacy-iomp/plasma ~/Library/plasma など（gomp の ~/Library/plasma を先に別名にする）
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
L="${HOME}/Library"
D="${L}/legacy-iomp"

[ -e "${D}" ] && { echo "[ERROR] ${D} がすでにある。止める"; exit 1; }
[ -x "${L}/plasma/bin/plasmatest" ] || { echo "[ERROR] ${L}/plasma/bin/plasmatest が無い。止める"; exit 1; }
got=$(md5sum "${L}/plasma/bin/plasmatest" | cut -d' ' -f1)
[ "${got}" = 7c9eec351fac895269ec44c5fb6a25b6 ] \
    || { echo "[ERROR] plasmatest の md5 が 11-25 と違う（${got}）。止める"; exit 1; }

mkdir -p "${D}"
mv "${L}/plasma" "${D}/plasma"
[ -d "${L}/Tune_SSRFB" ] && mv "${L}/Tune_SSRFB" "${D}/Tune_SSRFB"

{
    echo "legacy-iomp — 2026-11-10〜11-25 の EPYC 7543 の計測で使ったもの（$(date '+%F %T') に移した）"
    echo
    echo "移したもの："
    echo "  plasma/      ← ~/Library/plasma（plasmatest md5 7c9eec35…。RPATH なし。実際に読むのは"
    echo "                 /usr/local/lib の libplasma（PLASMA 25.5.27、MKL・libiomp5）と OpenBLAS 0.3.30.dev）"
    echo "  Tune_SSRFB/  ← ~/Library/Tune_SSRFB（過去の β を測った NoFlush）"
    echo
    echo "なぜ：今後のベンチマークは GCC（libgomp）で作り直した ~/Library/plasma で測る（2026-12-01 に決めた）。"
    echo "      iomp のデータと gomp のデータは混ぜない（tileQR_data では別の構成名にする）。"
    echo
    echo "使い方：PLASMA_TEST=${D}/plasma/bin/plasmatest を指定する。"
    echo "        plasma-bench の campaigns/2026-11-25_omp-wait-ab は legacy_env.sh でこれを使い、md5 で確かめる。"
    echo
    echo "移した時点の ldd："
    ldd "${D}/plasma/bin/plasmatest" | grep -E 'plasma|openblas|mkl|gomp|iomp'
    for f in "${D}"/Tune_SSRFB/*; do echo "$(md5sum "$f")"; ldd "$f" | grep -E 'plasma|openblas|mkl|gomp|iomp'; done
} > "${D}/README.txt"
cat "${D}/README.txt"

echo
echo "# 移した後の確認（過去の plasmatest が 11-25 と同じものを読むか）"
LEGACY_PLASMA_TEST="${D}/plasma/bin/plasmatest"
# shellcheck source=/dev/null
source "${HERE}/../2026-11-25_omp-wait-ab/legacy_env.sh"
echo "[完了] 移した。次は 2_build_gomp.sh"
