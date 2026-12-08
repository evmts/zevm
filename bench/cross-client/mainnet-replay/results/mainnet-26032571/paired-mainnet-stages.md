# What slowed ZEVM on Ethereum mainnet

Across 112 measured mainnet blocks, ZEVM spent **19.68 seconds processing ordered transactions**, **14.91 seconds computing state roots** and **4.92 seconds staging blocks**. Together these accounted for 96.4% of the timed Engine stages. The state-root stage used 3.33 seconds of CPU on its calling thread. Its remaining wall time can include work on other threads, I/O and scheduling delays.

![ZEVM Engine stage wall versus calling-thread CPU, and three same-thread storage stalls split into column flush, level-0 backpressure and other work.](../../../../../docs/public/diagrams/replay/paired-mainnet-stages.png)

The three largest ZEVM latency gaps in the stock trials recurred at the same heights in the diagnostic run. At **26,032,612, 26,032,643 and 26,032,675**, the Engine thread spent 1.46–1.48 seconds in synchronous storage maintenance. Each interval included **1.00 second waiting for level-0 table pressure to fall**, 417–438 ms flushing columns and about 38 ms truncating the write-ahead log. The writer checks the largest level-0 table count across columns, sleeping 20 ms up to 50 times when it finds at least 24 tables. These traces measure elapsed backpressure and leave the triggering column unresolved.

Nethermind’s diagnostic build spent **16.93 seconds waiting for payload validation**. Its parallel sender recovery overlapped that wait for 1.39 seconds. Its block processor counted 3.31 seconds of state hashing. ZEVM and Nethermind place their state timers at different boundaries, so the figures do not isolate the effect of either state implementation.

Both diagnostic builds replayed heights **26,032,587–26,032,698** after 16 warmup blocks, with six distinct physical cores and 48 GiB per client. Every measured height and block hash matched the stock trials. The JSON gives the source archive and executable SHA-256 digests, input hashes, stage counters and same-thread storage records. [Verified data](paired-mainnet-stages.json) · [Vector PDF](paired-mainnet-stages.pdf) · [Renderer](render_paired_mainnet_stages.py)

To regenerate the PNG and PDF from this directory, run Python 3 with Matplotlib installed.

```sh
python3 render_paired_mainnet_stages.py
```
