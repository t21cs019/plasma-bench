#!/bin/bash
#PBS -q lx
#PBS -b 1
#PBS -l elapstim_req=2:00:00
#PBS -l cpunum_job=128
#PBS -N qr_pscan
#PBS -jo
# -----------------------------------------------------------------------------
# AOBA-B (EPYC 7702 x 2, NPS4, socket 0): QR with p = 4 8 16 32 64 (qr-pscan), 2026-12-16.
# Same scripts as the EPYC 7543 qr-pscan (scripts/hpc/epyc7543/campaigns/2026-12-15_qr-pscan).
# size 1024 2048 4096, nb 32 64 96 128 192, ib = nb/4, 6 kinds, 3 rounds = 1350 runs.
# Expected 20-30 min. 0_check.sh runs first (p 4 and 64); if it reports NG, the main run is skipped.
# ASCII only, as in scripts/hpc/aoba/job_bind_ab.sh.
#
#   cd ~/Workspace/plasma-bench      (branch feat/qr-pscan-hpc)
#   qsub scripts/hpc/aoba/campaigns/2026-12-16_qr-pscan/job.sh
# Variables (qsub -v): ROUNDS (3), THREADS, NB_LIST
# -----------------------------------------------------------------------------
# perf: the compute nodes have no perf (some do); use the login node's /usr/bin/perf copied to ~/bin,
# plus libtraceevent.so.1 copied to ~/lib (checked 2026-11-30; used for the 12-01 perf run on par042).
export PATH="$HOME/bin:$PATH"
export LD_LIBRARY_PATH="$HOME/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
REPO="${REPO:-$HOME/Workspace/plasma-bench}"
S="scripts/hpc/epyc7543/campaigns/2026-12-15_qr-pscan"
THREADS="${THREADS:-4 8 16 32 64}"
NB_LIST="${NB_LIST:-32 64 96 128 192}"
ROUNDS="${ROUNDS:-3}"
export MACHINE=aoba
cd "${REPO}" || exit 1
hostname; date; git log -1 --oneline
if ! EVSET=auto CLKCTL=auto CHECK_THREADS="4 64" bash "${S}/0_check.sh"; then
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
