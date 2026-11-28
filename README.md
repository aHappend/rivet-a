<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg">
    <img src="brand/logo.svg" width="420" alt="Vulcan">
  </picture>
  <h1>Rivet-A · FIPS AES-GCM Authenticated Encryption & Inline Storage Security Silicon</h1>
  <p><strong>Synthesizable 100 MHz+ Streaming AES-128-GCM & Chained LZ4 + AES-GCM Pipelines · Intel Arria 10 GX HIL</strong></p>
  <p>
    <img src="https://img.shields.io/badge/Target_FPGA-Intel_Arria_10_GX_(10AX115N3F40E2SG)-0f766e?style=flat-square" alt="FPGA">
    <img src="https://img.shields.io/badge/Full--Shell_STA-4--Corner_100_MHz%2B_Closed-0f766e?style=flat-square" alt="STA">
    <img src="https://img.shields.io/badge/Physical_Board_HIL-PCIe_Gen3x8_%2B_DDR4-1d4ed8?style=flat-square" alt="HIL">
    <img src="https://img.shields.io/badge/Benchmarks-Matched_EPYC_CPU_%26_V100_GPU-334155?style=flat-square" alt="Benchmarks">
    <img src="https://img.shields.io/badge/License-MIT-64748b?style=flat-square" alt="License">
  </p>
  <p>
    <a href="https://github.com/aHappend/vulcan-showcase"><strong>Vulcan Showcase</strong></a> · <a href="https://github.com/aHappend/anvil-q">Anvil-Q (LLM)</a> · <a href="https://github.com/aHappend/anvil-e">Anvil-E (Embed)</a> · <a href="https://github.com/aHappend/anvil-en">Anvil-EN (Gemma)</a> · <a href="https://github.com/aHappend/anvil-d">Anvil-D (MLA/MoE)</a> · <a href="https://github.com/aHappend/anvil-qn">Anvil-QN (Qwen3)</a> · <a href="https://github.com/aHappend/bellows-l">Bellows-L</a> · <a href="https://github.com/aHappend/bellows-n">Bellows-N</a> · <a href="https://github.com/aHappend/billet-f">Billet-F</a> · <a href="https://github.com/aHappend/billet-t">Billet-T</a> · <a href="https://github.com/aHappend/crucible-g">Crucible-G</a> · <a href="https://github.com/aHappend/furnace-x">Furnace-X</a> · <a href="https://github.com/aHappend/hammer-v">Hammer-V</a> · <a href="https://github.com/aHappend/rivet-a">Rivet-A</a> · <a href="https://github.com/aHappend/rivet-h">Rivet-H</a> · <a href="https://github.com/aHappend/swage-s">Swage-S</a> · <a href="https://github.com/aHappend/sable">SABLE</a> · <a href="README.zh-CN.md"><strong>简体中文</strong></a>
  </p>
</div>

---

**Rivet-A** delivers high-assurance authenticated encryption (`RIVET-A1`) and inline lossless-compress-then-encrypt storage security (`RIVET-A2`) inside the full PCIe Gen3x8 + DDR4-2133 Arria 10 GX platform shell.

## Vulcan 3.0 Full-Shell Silicon Signoff Matrix

All chips in `chips/` are synthesized, placed, routed, and timing-closed inside the **complete Intel Arria 10 GX PCIe Gen3x8 + DDR4-2133 platform shell** (`10AX115N3F40E2SG`, Quartus Prime Standard `17.1.0`) and executed bit-exact on physical board hardware (`board_hil`) alongside matched `AMD EPYC 7662` CPU and `NVIDIA Tesla V100` GPU baselines.

| Generation | Chip | Architecture & Verification Scope | Full-Shell 4-Corner STA | Whole-Shell Utilization (`10AX115`) | Physical Board HIL | Deliverables |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Gen-1 (v3.0)** | [**RIVET-A1**](chips/rivet-a1/README.md) | Streaming AES-128-GCM authenticated cipher · Key-schedule expansion, CTR keystream engine, GF(2^128) GHASH & DDR4 DMA | **`131.25 MHz`** (`WNS +2.381 ns`)<br><sub>PCIe `268.60` · DDR4 `288.43 MHz`</sub> | `45,502 ALMs (11 %)`<br><sub>`1 DSPs` · `174 M20K`</sub> | **PASSED**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/rivet-a1/REPORT.pdf) · [RTL](chips/rivet-a1/rtl/) · [Evidence](chips/rivet-a1/evidence/) |
| **Gen-2 (v3.0)** | [**RIVET-A2**](chips/rivet-a2/README.md) | Inline compress-then-encrypt storage security pipeline · Chained LZ4 lossless compression + AES-128-GCM authenticated encryption engine | **`103.20 MHz`** (`WNS +0.310 ns`)<br><sub>PCIe `259.27` · DDR4 `285.23 MHz`</sub> | `56,144 ALMs (13 %)`<br><sub>`4 DSPs` · `690 M20K`</sub> | **PASSED**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/rivet-a2/REPORT.pdf) · [RTL](chips/rivet-a2/rtl/) · [Evidence](chips/rivet-a2/evidence/) |

## Engineering Report Visual Preview

### RIVET-A1 · Vulcan 3.0 Engineering Report Preview ([`chips/rivet-a1/REPORT.pdf`](chips/rivet-a1/REPORT.pdf))
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/rivet-a1/REPORT.pdf"><img src="chips/rivet-a1/report_preview/page-1.png" width="100%" alt="RIVET-A1 Page 1"></a><br><sub><strong>Page 1 · Executive Summary &amp; Architecture</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-a1/REPORT.pdf"><img src="chips/rivet-a1/report_preview/page-2.png" width="100%" alt="RIVET-A1 Page 2"></a><br><sub><strong>Page 2 · Microarchitecture &amp; Verification</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-a1/REPORT.pdf"><img src="chips/rivet-a1/report_preview/page-3.png" width="100%" alt="RIVET-A1 Page 3"></a><br><sub><strong>Page 3 · Full-Shell STA, HIL &amp; Benchmarks</strong></sub></td>
  </tr>
</table>

### RIVET-A2 · Vulcan 3.0 Engineering Report Preview ([`chips/rivet-a2/REPORT.pdf`](chips/rivet-a2/REPORT.pdf))
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/rivet-a2/REPORT.pdf"><img src="chips/rivet-a2/report_preview/page-1.png" width="100%" alt="RIVET-A2 Page 1"></a><br><sub><strong>Page 1 · Executive Summary &amp; Architecture</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-a2/REPORT.pdf"><img src="chips/rivet-a2/report_preview/page-2.png" width="100%" alt="RIVET-A2 Page 2"></a><br><sub><strong>Page 2 · Microarchitecture &amp; Verification</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-a2/REPORT.pdf"><img src="chips/rivet-a2/report_preview/page-3.png" width="100%" alt="RIVET-A2 Page 3"></a><br><sub><strong>Page 3 · Full-Shell STA, HIL &amp; Benchmarks</strong></sub></td>
  </tr>
</table>

## Repository Structure

```text
rivet-a/
├── README.md               # Formal English documentation
├── README.zh-CN.md         # Formal Simplified Chinese documentation
├── brand/                  # Light/dark vector identity assets
├── chips/
│   ├── rivet-a1/             # RIVET-A1 (RTL, tests, STA/HIL receipts, REPORT.pdf)
│   ├── rivet-a2/             # RIVET-A2 (RTL, tests, STA/HIL receipts, REPORT.pdf)
├── archive-v2/             # Pre-3.0 historical design snapshots
└── LICENSE                 # MIT License
```

---
<p align="center"><sub>Author: <strong>Sufeng Guo</strong> · <a href="https://github.com/aHappend/vulcan-showcase">Vulcan Silicon Showcase</a> · <a href="LICENSE">MIT License</a></sub></p>
