#!/usr/bin/env bash
# =============================================================================
# legacy_env.sh — omp-wait-ab を「過去の plasmatest（libiomp5）」で流すための設定（2026-12-01 に追加）
#
#   hpc_setup の直後に source する。単体では実行しない。
#
#   なぜ要るか：2026-12-01 から、EPYC 7543 の ~/Library/plasma は GCC（libgomp）で作り直したものになり、
#   11-10〜11-25 の計測で使った plasmatest（libiomp5、/usr/local/lib の libplasma を読む）は
#   ~/Library/legacy-iomp/plasma/ に移した（campaigns/2026-12-01_kernel-bench）。
#   この計測は 11-24 の libgomp-ab と同じ条件（過去の plasmatest、/usr/local/lib の libplasma・OpenBLAS 0.3.30.dev）
#   で流す決まりなので、PLASMA_TEST を過去のものに向け、読み込むライブラリが 11-25 の preflight と同じかを md5 で確かめる。
#   違ったら止める（計測しない）。
#
#   上書き：LEGACY_PLASMA_TEST=/path/to/plasmatest
# =============================================================================

if [ -n "${LEGACY_PLASMA_TEST:-}" ]; then
    PLASMA_TEST="${LEGACY_PLASMA_TEST}"
elif [ -x "${HOME}/Library/legacy-iomp/plasma/bin/plasmatest" ]; then
    PLASMA_TEST="${HOME}/Library/legacy-iomp/plasma/bin/plasmatest"
else
    PLASMA_TEST="${HOME}/Library/plasma/bin/plasmatest"       # まだ移していないとき
fi
export PLASMA_TEST

# 11-25 の preflight（tileQR_data analysis/2026-11-24_epyc-libgomp/data/preflight_libgomp-ab_20261125_004933/log.txt）の md5
legacy_md5_check() {
    local name=$1 path=$2 want=$3 got
    if [ -z "${path}" ] || [ ! -e "${path}" ]; then
        echo "[ERROR] legacy_env: ${name} が見つからない（${path:-空}）"; return 1
    fi
    got=$(md5sum "$(readlink -f "${path}")" | cut -d' ' -f1)
    if [ "${got}" != "${want}" ]; then
        echo "[ERROR] legacy_env: ${name} の md5 が 11-25 と違う：${path} ${got}（期待 ${want}）"; return 1
    fi
    echo "[ok] legacy_env: ${name} ${path} md5 ${got}"
}

_ldd=$(ldd "${PLASMA_TEST}")
legacy_md5_check plasmatest "${PLASMA_TEST}" 7c9eec351fac895269ec44c5fb6a25b6 \
 && legacy_md5_check libplasma "$(awk '/libplasma\.so/ {print $3; exit}' <<< "${_ldd}")" c017ee30ece425e95743ca55054d5478 \
 && legacy_md5_check libplasma_core_blas "$(awk '/libplasma_core_blas/ {print $3; exit}' <<< "${_ldd}")" ebe6627248a815856eebe7f170070040 \
 && legacy_md5_check libopenblas "$(awk '/libopenblas/ {print $3; exit}' <<< "${_ldd}")" 2ae44dc67ce2160906dcdecae227ab59 \
 || { echo "[ERROR] 過去の plasmatest の条件と違うので止める。ユーザーに伝える"; exit 1; }
unset _ldd
