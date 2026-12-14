#!/bin/bash
#PBS -q t1-single
#PBS -l select=1
#PBS -l walltime=02:00:00
#PBS -j oe
#PBS -N qr_pscan
# -----------------------------------------------------------------------------
# Flow-II Type I (EPYC 9965, socket 0): QR with p = 4 8 16 48 96 192 (qr-pscan), 2026-12-16.
# Same scripts as the EPYC 7543 qr-pscan (scripts/hpc/epyc7543/campaigns/2026-12-15_qr-pscan).
# size 1024 2048 4096, nb 64 96 128 192 256, ib = nb/4, 6 kinds, 3 rounds = 1620 runs.
# Expected 30-40 min. 0_check.sh runs first (p 4 and 192); if it reports NG, the main run is skipped.
# ASCII only: the PBS job system does not accept multibyte characters.
#
#   cd ~/Workspace/plasma-bench      (branch feat/qr-pscan-hpc)
#   qsub scripts/hpc/flow/campaigns/2026-12-16_qr-pscan/job.sh
# Variables (qsub -v): ROUNDS (3), THREADS, NB_LIST
# -----------------------------------------------------------------------------
REPO="${REPO:-$HOME/Workspace/plasma-bench}"
S="scripts/hpc/epyc7543/campaigns/2026-12-15_qr-pscan"
THREADS="${THREADS:-4 8 16 48 96 192}"
NB_LIST="${NB_LIST:-64 96 128 192 256}"
ROUNDS="${ROUNDS:-3}"
export MACHINE=flow
cd "${REPO}" || exit 1
hostname; date; git log -1 --oneline
if ! EVSET=auto CLKCTL=auto CHECK_THREADS="4 192" bash "${S}/0_check.sh"; then
    echo "[STOP] 0_check.sh reported NG. The main run was skipped."
    exit 1
fi
C=$(ls -dt results/qr-pscan_check_* | head -1)
# shellcheck source=/dev/null
source "${C}/env.sh"
echo "EVSET=${EVSET} CLKCTL=${CLKCTL} (from ${C}/env.sh)"
read -r -a TL <<< "${THREADS}"
read -r -a NL <<< "${NB_LIST}"
EXPECT=$(( ${#TL[@]} * 3 * ${#NL[@]} * 6 * ROUNDS ))
THREADS="${THREADS}" NB_LIST="${NB_LIST}" ROUNDS="${ROUNDS}" EVSET="${EVSET}" CLKCTL="${CLKCTL}" bash "${S}/1_run.sh"
D=$(ls -dt results/benchmark/*_gomp_qr-pscan_2* | head -1)
python3 "${S}/2_verify.py" "${D}" --expect "${EXPECT}" > "${D}/verify.txt" 2>&1
tail -8 "${D}/verify.txt"
echo "[DONE] ${D}"
date
