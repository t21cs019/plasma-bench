#!/bin/bash
#PBS -q t1-single
#PBS -l select=1
#PBS -l walltime=01:00:00
#PBS -j oe
#PBS -N startup_split
# -----------------------------------------------------------------------------
# Flow-II Type I (EPYC 9965, p = 192): startup-split with and without thread binding.
# 2026-12-07. Same rgshim as the EPYC 7543 startup-split (2026-12-03).
# size 1024, nb 192, ib 48, 6 kinds (bind close/none x warm none/thrmalloc/noshim), 50 rounds = 300 processes.
# Expected 10-20 min. 0_check.sh runs first; if it reports NG, the main run is skipped.
# ASCII only: the PBS job system does not accept multibyte characters.
#
#   cd ~/Workspace/plasma-bench      (branch feat/flow-startup-split)
#   qsub scripts/hpc/flow/campaigns/2026-12-07_startup-split/job.sh
# Variables (qsub -v): ROUNDS (50)
# -----------------------------------------------------------------------------
REPO="${REPO:-$HOME/Workspace/plasma-bench}"
S="scripts/hpc/flow/campaigns/2026-12-07_startup-split"
cd "${REPO}" || exit 1
hostname; date
if ! bash "${S}/0_check.sh"; then
    echo "[STOP] 0_check.sh reported NG. The main run was skipped."
    exit 1
fi
ROUNDS="${ROUNDS:-50}" bash "${S}/1_run.sh"
date
