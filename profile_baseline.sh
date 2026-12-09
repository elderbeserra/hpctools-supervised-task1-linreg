#!/bin/bash
#SBATCH -J lr_prof_base
#SBATCH -o profile_baseline_%j.out
#SBATCH -e profile_baseline_%j.err
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=1
#SBATCH --time=01:00:00
#SBATCH --mem=2G

set -euo pipefail

cd "${SLURM_SUBMIT_DIR:-$(dirname "${BASH_SOURCE[0]}")}"

PROF_DIR="profiling/baseline"
mkdir -p "$PROF_DIR"

CFLAGS_COMMON=(-std=c11 -D_POSIX_C_SOURCE=200809L)

CONFIGS=(
    "20000 50"
    "50000 300"
    "2000 2000"
)

load_cesga_base() {
    module --force purge
    module load cesga/2020
}

# ==============================================================================
# 1. Compiler Optimization & Vectorization Reports (GCC, ICC, ICX)
# ==============================================================================
echo "========================================================================"
echo "Compiler Vectorization Reports"
echo "========================================================================"

load_cesga_base
echo "--- GCC 10.1.0 (-O3 -march=native) ---"
gcc -O3 -march=native -g "${CFLAGS_COMMON[@]}" -fopt-info-vec-all \
    linreg.c gaussian.c rng.c -o "$PROF_DIR/linreg_gcc_O3" -lm \
    2> "$PROF_DIR/vec_report_gcc_O3.txt"

echo "--- GCC 10.1.0 (-Ofast -march=native) ---"
gcc -Ofast -march=native -g "${CFLAGS_COMMON[@]}" -fopt-info-vec-all \
    linreg.c gaussian.c rng.c -o "$PROF_DIR/linreg_gcc_Ofast" -lm \
    2> "$PROF_DIR/vec_report_gcc_Ofast.txt"

module load intel
echo "--- Intel ICC (-O3 -xHost) ---"
icc -O3 -xHost -g "${CFLAGS_COMMON[@]}" -qopt-report=3 -qopt-report-phase=vec \
    -c linreg.c -o "$PROF_DIR/linreg_icc.o"
icc -O3 -xHost -g "${CFLAGS_COMMON[@]}" -qopt-report=3 -qopt-report-phase=vec \
    -c gaussian.c -o "$PROF_DIR/gaussian_icc.o"
icc -O3 -xHost -g "${CFLAGS_COMMON[@]}" \
    -c rng.c -o "$PROF_DIR/rng_icc.o"
icc -O3 -xHost -g -o "$PROF_DIR/linreg_icc_O3" \
    "$PROF_DIR/linreg_icc.o" "$PROF_DIR/gaussian_icc.o" "$PROF_DIR/rng_icc.o" -lm
mv -f linreg.optrpt "$PROF_DIR/linreg_icc_O3.optrpt" 2>/dev/null || true
mv -f gaussian.optrpt "$PROF_DIR/gaussian_icc_O3.optrpt" 2>/dev/null || true

echo "--- Intel ICX (-O3 -xHost) ---"
icx -O3 -xHost -g "${CFLAGS_COMMON[@]}" \
    -Rpass=loop-vectorize -Rpass-missed=loop-vectorize -Rpass-analysis=loop-vectorize \
    linreg.c gaussian.c rng.c -o "$PROF_DIR/linreg_icx_O3" -lm \
    2> "$PROF_DIR/vec_report_icx_O3.txt"

# ==============================================================================
# 2. Valgrind
# ==============================================================================
echo "========================================================================"
echo "Valgrind"
echo "========================================================================"
load_cesga_base
module load valgrind 2>/dev/null || true

if command -v valgrind >/dev/null 2>&1; then
    gcc -O1 -g "${CFLAGS_COMMON[@]}" linreg.c gaussian.c rng.c -o "$PROF_DIR/linreg_gcc_O1" -lm

    echo "--- Memcheck (Config 1: 20000 50) ---"
    valgrind --leak-check=yes "$PROF_DIR/linreg_gcc_O1" 20000 50 \
        2> "$PROF_DIR/memcheck_cfg1.txt" || true

    echo "--- Cachegrind GCC -O3 (Config 1: 20000 50) ---"
    valgrind --tool=cachegrind --branch-sim=yes \
        --cachegrind-out-file="$PROF_DIR/cachegrind_gcc_cfg1.out" \
        "$PROF_DIR/linreg_gcc_O3" 20000 50 \
        2> "$PROF_DIR/cachegrind_gcc_cfg1_summary.txt" || true
    cg_annotate --auto=yes "$PROF_DIR/cachegrind_gcc_cfg1.out" \
        > "$PROF_DIR/cg_annotate_gcc_cfg1.txt" || true
else
    echo "valgrind not found; skipping Valgrind section."
fi

# ==============================================================================
# 3. GPROF
# ==============================================================================
echo "========================================================================"
echo "GPROF Profiling (GCC -pg -O3 -march=native)"
echo "========================================================================"
load_cesga_base
gcc -O3 -march=native -g -pg "${CFLAGS_COMMON[@]}" \
    linreg.c gaussian.c rng.c -o "$PROF_DIR/linreg_gcc_gprof" -lm

for cfg in "${CONFIGS[@]}"; do
    read -r N p <<< "$cfg"
    echo "--- GPROF Config N=$N p=$p ---"
    rm -f gmon.out
    "$PROF_DIR/linreg_gcc_gprof" "$N" "$p"
    gprof -b "$PROF_DIR/linreg_gcc_gprof" gmon.out \
        > "$PROF_DIR/gprof_gcc_${N}_${p}.txt"
done
rm -f gmon.out

# ==============================================================================
# 4. perf stat
# ==============================================================================
echo "========================================================================"
echo "perf Profiling"
echo "========================================================================"

if command -v perf >/dev/null 2>&1; then
    for bin_label in "gcc:$PROF_DIR/linreg_gcc_O3" "icc:$PROF_DIR/linreg_icc_O3" "icx:$PROF_DIR/linreg_icx_O3"; do
        label="${bin_label%%:*}"
        bin="${bin_label#*:}"

        for cfg in "${CONFIGS[@]}"; do
            read -r N p <<< "$cfg"
            echo "--- perf stat ($label, N=$N, p=$p) ---"

            # cycles, instructions, branches, L1, LLC
            perf stat -e cycles,instructions,branches,branch-misses,L1-dcache-loads,L1-dcache-load-misses,LLC-loads,LLC-load-misses,task-clock \
                "$bin" "$N" "$p" 2> "$PROF_DIR/perf_basic_${label}_${N}_${p}.txt" || true

            # scalar vs 256-bit vs 512-bit DP
            perf stat -e cycles,instructions,fp_arith_inst_retired.scalar_double,fp_arith_inst_retired.256b_packed_double,fp_arith_inst_retired.512b_packed_double \
                "$bin" "$N" "$p" 2> "$PROF_DIR/perf_fp_${label}_${N}_${p}.txt" || true
        done
    done

    # Sampling hotspots with perf record / report
    for cfg in "50000 300" "2000 2000"; do
        read -r N p <<< "$cfg"
        perf record -o "$PROF_DIR/perf_gcc_${N}_${p}.data" \
            "$PROF_DIR/linreg_gcc_O3" "$N" "$p" || true
        perf report --stdio -i "$PROF_DIR/perf_gcc_${N}_${p}.data" \
            > "$PROF_DIR/perf_report_gcc_${N}_${p}.txt" || true
    done
else
    echo "perf not found; skipping perf section."
fi

echo "profiling complete. Outputs saved in $PROF_DIR"