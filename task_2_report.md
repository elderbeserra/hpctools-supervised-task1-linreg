# Profiling and Optimization Report: Sequential Linear Regression

**Author**: Elder Almeida Beserra

Master HPC UDC/USC 26/27 - HPC Tools

This report covers the profiling and optimization of the sequential linear regression code from Task 1 on the FT3. Following the workflow seen in class, the baseline code was profiled first to find the main bottleneck, updated with a targeted optimization, and then measured again across all three workload configurations and all three compilers: `gcc-10.1.0`, `icc 2021.3.0`, and `icx 2021.3.0`.

## 1. Repository Setup

All changes for Task 2 were made in the same GitHub repository from Task 1 at `https://github.com/elderbeserra/hpctools-supervised-task1-linreg`, on a new branch named `task2-profiling-optimization` created from `main` at commit `2d64f39`.

| Commit | Message | Purpose |
| ----- | ----- | ----- |
| `3bd265d` | Add --solver option to switch between different solvers | Added the `--solver ge|gj` command-line option in linreg.c before optimization. |
| `373b93b` | Slurm script for benchmarking tools | Added the Slurm script used to run the baseline profiling tools on FT3. |
| `351418f` | Optimize compute_XtX and compute_Xty | Reordered the loops in `compute_XtX` and `compute_Xty` to improve memory access and enable vectorization. |
| `5096308` | fixed a small printf bug in linreg.c | Fixed a format string warning and print message in linreg.c. |
| `bc195b2` | adds a benchmark slurm script for task2 | Added the final 3-run averaged Slurm benchmark script, benchmarks_task2.sh. |

## 2. Baseline Profiling on FT3

Before changing any computation, the Task 1 baseline was profiled on FT3 compute nodes using the tools covered in class: compiler optimization reports, Valgrind, gprof, perf, and Intel VTune Profiler.

### 2.1 Finding the Main Hotspot

All three hotspot tools agreed on where the program spent its time when compiled with GCC using `-O3 -march=native`.

| Configuration | Workload Size | compute_XtX_naive Share | gaussian_elimination_solve Share |
| ----- | ----- | ----- | ----- |
| **Config 1** | N = 20000, p = 50 | ~100% in gprof | < 0.1% |
| **Config 2** | N = 50000, p = 300 | 98.8% in gprof, 97.1% in perf, 19.65 s in VTune | < 0.1% |
| **Config 3** | N = 2000, p = 2000 | 92.2% in gprof, 92.1% in perf, 18.99 s in VTune | 7.6% in gprof, 7.1% in perf, 1.40 s in VTune |

In all three configurations, compute_XtX_naive was clearly the main bottleneck, accounting for more than 92% of the total execution time.

### 2.2 Root Cause

The compiler vectorization report from `gcc -fopt-info-vec-all` showed that both compute_XtX_naive and compute_Xty_naive failed to vectorize. In the original `ijk` loop, the inner loop iterates over `k` and reads `X[k * p + i]` and `X[k * p + j]`. Since `X` is stored row by row in memory, advancing `k` jumps by `p` elements on every step instead of reading neighboring elements.

Hardware counters from `perf stat` confirmed how costly these memory jumps were for GCC with `-O3 -march=native`. Config 1 had a 61.40% L1 data cache miss rate with and an IPC of 0.76. Config 2 reached a 91.14% L1 miss rate with, a 13.31% LLC miss rate with and an IPC of 0.61. Config 3 suffered a 98.72% L1 miss rate, an 88.02% LLC miss rate and an IPC of 1.02. By comparison, classic ICC with `-O3 -xHost` only had a 10.87% L1 miss rate and an IPC of 2.96 in Config 2, which explains why ICC was so much faster on the naive baseline in Task 1.

The Intel VTune Performance Snapshot for GCC on Config 2 confirmed two characteristics. First, the code was heavily memory bound at 65.5% with the CPU waiting mainly on L3 cache at 25.6% and DRAM at 38.9%, while retiring only 12.5% of pipeline slots. Second, packed floating-point vectorization was 0.0%, meaning all double precision FP operations ran as scalar instructions and delivered only 0.499 DP GFLOPS.

### 2.3 Note on Valgrind on FT3

Valgrind Memcheck and Cachegrind were also tested on FT3, though neither could finish due to system limitations. Memcheck exited at startup because the system `ld-linux-x86-64.so.2` library on FT3 does not include the `strlen` symbols that Valgrind requires for redirection. Cachegrind stopped with an illegal instruction error, `SIGILL`, because compiling with `-march=native` generated AVX-512 instructions that Valgrind 3.19.0 does not support. Because of this, perf and Intel VTune were used to measure cache behavior and vectorization on FT3.

## 3. Code Optimization

Guided by the profiling results and the matrix-multiplication example from the course slides, the optimization focused on fixing the memory access pattern in compute_XtX and compute_Xty in commit `351418f`.

In the original compute_XtX_naive, the loop order was `i -> j -> k`, which caused strided reads of `X` inside the innermost loop.

```c
// Baseline (ijk)
for (int i = 0; i < p; i++) {
    for (int j = 0; j < p; j++) {
        double sum = 0.0;
        for (int k = 0; k < N; k++) {
            sum += X[k * p + i] * X[k * p + j];
        }
        XtX[i * p + j] = sum;
    }
}

```

This kernel was rewritten in compute_XtX_opt by changing the loop order to `k -> i -> j`.

```c
// Optimized (kij)
void compute_XtX_opt(const double *X, double *XtX, int N, int p) {
  memset(XtX, 0, (size_t)p * p * sizeof(double));
  for (int k = 0; k < N; k++) {
      const double *xk = &X[(size_t)k * p];
      for (int i = 0; i < p; i++) {
          double xki = xk[i];
          double *row = &XtX[(size_t)i * p];
          for (int j = 0; j < p; j++) {
              row[j] += xki * xk[j];
          }
      }
  }
}

```

The same change was applied to compute_Xty_opt, reordering the loops from `i -> k` to `k -> i`.

```c
// Optimized (ki)
void compute_Xty_opt(const double *X, const double *y, double *Xty, int N, int p) {
  memset(Xty, 0, (size_t)p * sizeof(double));
  for (int k = 0; k < N; k++) {
      const double *xk = &X[(size_t)k * p];
      double yk = y[k];
      for (int i = 0; i < p; i++) {
          Xty[i] += xk[i] * yk;
      }
  }
}

```

With `j` as the inner loop in `compute_XtX_opt` and `i` as the inner loop in `compute_Xty_opt`, both `xk[j]` and `row[j]` are read and written sequentially in memory, while `xki` stays constant in a register across the entire inner loop. This improves cache locality and allows the compiler to vectorize the inner loops automatically.

## 4. Profiling Comparison

Re-running the profiling tools on GCC with `-O3 -march=native` after commit `351418f` confirmed that both the cache misses and the lack of vectorization were directly improved.

### 4.1 Compiler Vectorization Report

Before the change, `gcc -fopt-info-vec-all` reported that neither compute_XtX_naive or compute_Xty_naive could be vectorized. After the loop interchange, GCC vectorized both inner loops using 64-byte AVX-512 vectors and 32-byte AVX2 vectors.

### 4.2 Hardware Counters

The table below compares the `perf stat` counters before and after the loop interchange for GCC with `-O3 -march=native`.

| Configuration | Metric | Baseline | Optimized | Change |
| ----- | ----- | ----- | ----- | ----- |
| **Config 1** | IPC | 0.76 | **1.99** | 2.6x higher |
|  | L1-dcache load misses | 93.2M, 61.40% | **362K, 0.50%** | 257x fewer misses |
|  | LLC load misses | 246.5K | **20.5K** | 12x fewer misses |
| **Config 2** | IPC | 0.61 | **1.13** | 1.9x higher |
|  | L1-dcache load misses | 8.90B, 91.14% | **564.9M, 28.02%** | 15.8x fewer misses |
|  | LLC load misses | 652.6M, 13.31% | **541.0K, 47.31%** | 1,206x fewer misses |
| **Config 3** | Total cycles | 58.06B | **14.30B** | 4.1x fewer cycles |
|  | Total instructions | 59.34B | **9.35B** | 6.3x fewer instructions |
|  | L1-dcache load misses | 16.69B, 98.72% | **1.35B, 46.25%** | 12.4x fewer misses |
|  | LLC load misses | 706.5M, 88.02% | **135.9M, 45.23%** | 5.2x fewer misses |

In Config 3, the total instruction count dropped by 6.3x because AVX-512 processes 8 double-precision values in a single instruction instead of 1.

### 4.3 Intel VTune Comparison

The VTune Performance Snapshot on Config 2 for GCC with `-O3 -march=native` shows a clear shift away from DRAM and L3 stalls toward vectorized execution.

| VTune Metric | Baseline | Optimized |
| ----- | ----- | ----- |
| Elapsed Time | 20.065 s | **2.165 s** |
| IPC | 0.627 | **1.273** |
| DP GFLOPS | 0.499 | **4.647** |
| Packed DP FP Vectorization | 0.0% | **54.2%** |
| Memory Bound | 65.5% | **40.7%** |
| L3 Bound | 25.6% | **0.5%** |
| DRAM Bound | 38.9% | **0.3%** |
| L1 Bound | 0.2% | **34.7%** |

DRAM and L3 bottlenecks were almost completely removed. The remaining memory stall moved to the L1 cache at 34.7%, because `XtX` takes around 720 KB in Config 2 and 32 MB in Config 3, both of which is larger than the 48 KB L1 data cache.

In the VTune Hotspots report for Config 3, compute_XtX_opt dropped from 18.99 s down to 3.85 s. Since the matrix multiplication became much faster, gaussian_elimination_solve at 1.14 s increased from 7.1% to 22.2% of total CPU time.

## 5. Final Benchmarking Results on FT3

The final benchmarks were run through Slurm using benchmarks_task2.sh on FT3. Every configuration was executed 3 times and averaged, using the best optimization flags for each compiler: `-O3` and `-Ofast` with `-march=native` for GCC, and `-O3` and `-Ofast` with `-xHost` for ICC and ICX.

### 5.1 Numerical Verification

All optimized runs matched the Task 1 accuracy across every compiler and flag:

| Configuration | Workload Size | Max | RMS | Status |
| ----- | ----- | ----- | ----- | ----- |
| **Config 1** | 20000 X 50 | 0.000163 | 0.000061 | PASSED |
| **Config 2** | 50000 X 300 | 0.000157 | 0.000046 | PASSED |
| **Config 3** | 2000 X 2000 | 0.605765 | 0.179134 | PASSED |

### 5.2 Execution Time Comparison

#### GCC 10.1.0

| Configuration | Flags | Task 1 Baseline | Task 2 Optimized | Speedup |
| ----- | ----- | ----- | ----- | ----- |
| **Config 1** | `-O3 -march=native` | 0.237044 s | 0.015151 s | **15.65x** |
|  | `-Ofast -march=native` | 0.237188 s | **0.014615 s** | **16.23x** |
| **Config 2** | `-O3 -march=native` | 22.091942 s | 1.742250 s | **12.68x** |
|  | `-Ofast -march=native` | 22.479349 s | **1.690443 s** | **13.30x** |
| **Config 3** | `-O3 -march=native` | 18.154341 s | 9.467925 s | **1.92x** |
|  | `-Ofast -march=native` | 60.799186 s | **8.327798 s** | **7.30x** |

#### Intel ICX 2021.3.0

| Configuration | Flags | Task 1 Baseline | Task 2 Optimized | Speedup |
| ----- | ----- | ----- | ----- | ----- |
| **Config 1** | `-O3 -xHost` | 0.073796 s | 0.011330 s | **6.51x** |
|  | `-Ofast -xHost` | 0.073940 s | **0.009040 s** | **8.18x** |
| **Config 2** | `-O3 -xHost` | 5.750325 s | 0.918275 s | **6.26x** |
|  | `-Ofast -xHost` | 5.765517 s | **0.798679 s** | **7.22x** |
| **Config 3** | `-O3 -xHost` | 11.585232 s | **5.156665 s** | **2.25x** |
|  | `-Ofast -xHost` | 11.595440 s | 5.161134 s | **2.25x** |

#### Intel ICC 2021.3.0

| Configuration | Flags | Task 1 Baseline | Task 2 Optimized | Speedup |
| ----- | ----- | ----- | ----- | ----- |
| **Config 1** | `-O3 -xHost` | **0.004218 s** | 0.013099 s | 0.32x |
|  | `-Ofast -xHost` | 0.004256 s | 0.013725 s | 0.31x |
| **Config 2** | `-O3 -xHost` | 0.255398 s | 1.049394 s | 0.24x |
|  | `-Ofast -xHost` | **0.255344 s** | 1.063978 s | 0.24x |
| **Config 3** | `-O3 -xHost` | 2.131822 s | 10.598729 s | 0.20x |
|  | `-Ofast -xHost` | **2.120798 s** | 10.248197 s | 0.21x |

### 5.3 Discussion of Results

Reordering the loops to `kij` and `ki` produced strong speedups on both GCC and ICX by improving cache access and enabling AVX-512 vectorization. GCC improved by up to 16.23x in Config 1 and 13.30x in Config 2, and it also eliminated the `-Ofast` slowdown seen on Config 3 in Task 1, dropping from 60.80 s to 8.33 s. ICX became the fastest compiler on the optimized code, reaching up to 8.18x speedup over its Task 1 baseline.

Alternatively, classic ICC ran slower after the loop. On the original `ijk` code, ICC recognized the matrix multiplication and probably replaced it internally with its own cache blocked implementation. When the loop was rewritten in `kij` order using local row pointers, ICC no longer triggered that automatic pattern replacement and instead executed the unblocked loop, where repeated reads and writes to `XtX` could cause cache pressure, especially if we consider the 32 MB matrix in Config 3.

As shown by VTune, the main remaining bottleneck after loop interchange is L1 and L2 cache reuse on `XtX`. Possible next steps for further optimization would be adding cache blocking so tiles of `XtX` fit inside L1 cache, considering the symmetry of XtX to compute only half the matrix.
