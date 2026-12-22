# Apple GPU spike

Work after step 26, outside the numbered roadmap in
[`ROADMAP.md`](../ROADMAP.md) (decided 2026-12-22): steps up to 26 give
scratchdb its first viable state, and a topic gets a step number only
when the owner takes it into that table. Decisions and open questions
of this topic live here; references to steps are to `ROADMAP.md`.
Until 2026-12-22 this was step 28.

## What

Does a GPU pay off on Apple Silicon, where CPU and GPU share one memory? The same scan, filter and aggregate over the same data, run with step 15's parallel CPU execution (NEON SIMD) and with a Metal kernel on an M-series Mac. Metal is part of macOS (no third-party code) and wraps existing page-aligned memory as a GPU buffer without copying (`newBufferWithBytesNoCopy`; 16 KB pages on macOS arm64), and the GPU can use more of the chip's memory bandwidth than the CPU cores alone. A GPU gets whole morsels or plan fragments, never 2,048-row batches (dispatch overhead). If Metal clearly wins (about 2× or more on typical queries), an execution-provider extension point follows (an extension runs a whole plan fragment, as Sirius does on DuckDB through cuDF), with Metal as its first backend before CUDA; otherwise GPU execution is dropped for now. Discrete GPUs (AWS g6/p5) pay a PCIe copy first, and DuckDB, ClickHouse and Polars run no SQL on Metal (from documentation)

## Depends on

- Nothing for the spike itself: it compares against step 15's parallel CPU execution.
- If Metal wins, the execution-provider point that follows depends on [extensions](extensions.md).
