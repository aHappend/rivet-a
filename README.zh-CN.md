<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg">
    <img src="brand/logo.svg" width="420" alt="Vulcan">
  </picture>
  <h1>Rivet-A · 认证对称密码学（AES-128-GCM）硬件安全芯片家族</h1>
  <p><strong>可综合 100 MHz+ AES-128-GCM 计数器加密与伽罗瓦域 GHASH 认证标签引擎 · Intel Arria 10 GX 全壳时序收敛与物理上板验证</strong></p>
  <p>
    <img src="https://img.shields.io/badge/目标器件-Intel_Arria_10_GX_(10AX115N3F40E2SG)-0f766e?style=flat-square" alt="FPGA">
    <img src="https://img.shields.io/badge/全壳时序签核-四温度角_100_MHz%2B_闭合-0f766e?style=flat-square" alt="STA">
    <img src="https://img.shields.io/badge/物理板卡_HIL-PCIe_Gen3x8_%2B_DDR4_实测通过-1d4ed8?style=flat-square" alt="HIL">
    <img src="https://img.shields.io/badge/异构对标-同口径_EPYC_CPU_与_V100_GPU-334155?style=flat-square" alt="Benchmarks">
    <img src="https://img.shields.io/badge/开源协议-MIT-64748b?style=flat-square" alt="License">
  </p>
  <p>
    <a href="https://github.com/aHappend/vulcan-showcase"><strong>Vulcan 总览</strong></a> · <a href="https://github.com/aHappend/bellows-l">Bellows-L (LZ4)</a> · <a href="https://github.com/aHappend/billet-t">Billet-T (FFT)</a> · <a href="https://github.com/aHappend/billet-f">Billet-F (FIR)</a> · <a href="https://github.com/aHappend/crucible-g">Crucible-G (3D)</a> · <a href="https://github.com/aHappend/furnace-x">Furnace-X (DMA/CRC)</a> · <a href="https://github.com/aHappend/hammer-v">Hammer-V (RISC-V)</a> · <a href="https://github.com/aHappend/rivet-a">Rivet-A (AES-GCM)</a> · <a href="https://github.com/aHappend/rivet-h">Rivet-H (SHA-256)</a> · <a href="https://github.com/aHappend/swage-s">Swage-S (ISP)</a> · <a href="https://github.com/aHappend/sable">SABLE</a> · <a href="README.md"><strong>English</strong></a>
  </p>
</div>

---

**Rivet-A** 是 Rivet 硬件安全家族的认证加密产品线，集成流水化 AES-128 CTR 分组加密轮、`GF(2^128)` 有限域 GHASH 认证标签计算、附加认证数据（AAD）成帧控制及全壳 DDR4 DMA（`RIVET-A1`）。

## Vulcan 3.0 全壳物理上板签核总表

`chips/` 目录下的所有芯片均在 **完整 Intel Arria 10 GX PCIe Gen3x8 + DDR4-2133 平台外壳**（`10AX115N3F40E2SG`，Quartus Prime Standard `17.1.0`）内完成布局布线与四温度电压角静态时序闭合，并通过真实物理板卡上板闭环测试（`board_hil`）以及同机 `AMD EPYC 7662` CPU 与 `NVIDIA Tesla V100` GPU 同口径基准测试。

| 代际 | 芯片代号 | 微架构与工程验证范围 | 全壳四角静态时序（STA） | 含外壳整芯片资源占用 | 物理板卡上板（HIL） | 公开工程交付物 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Gen-1 (v3.0)** | [**RIVET-A1**](chips/rivet-a1/README.zh-CN.md) | 流式 AES-128-GCM 认证加密引擎 · 密钥扩展、CTR 密钥流生成、GF(2^128) GHASH 认证与 DDR4 DMA | **`131.25 MHz`**（`WNS +2.381 ns`）<br><sub>PCIe `268.60` · DDR4 `288.43 MHz`</sub> | `45,528 ALMs (11%)`<br><sub>`1 DSPs` · `174 M20K`</sub> | **实测通过**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/rivet-a1/REPORT.pdf) · [RTL](chips/rivet-a1/rtl/) |

## 工程签核报告图文预览

### RIVET-A1 · Vulcan 3.0 工程签核报告图文预览（[`chips/rivet-a1/REPORT.pdf`](chips/rivet-a1/REPORT.pdf)）
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/rivet-a1/REPORT.pdf"><img src="chips/rivet-a1/report_preview/page-1.png" width="100%" alt="RIVET-A1 第 1 页"></a><br><sub><strong>第 1 页 · 芯片定位与微架构总览</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-a1/REPORT.pdf"><img src="chips/rivet-a1/report_preview/page-2.png" width="100%" alt="RIVET-A1 第 2 页"></a><br><sub><strong>第 2 页 · 数据通路设计与验证矩阵</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-a1/REPORT.pdf"><img src="chips/rivet-a1/report_preview/page-3.png" width="100%" alt="RIVET-A1 第 3 页"></a><br><sub><strong>第 3 页 · 全壳时序、上板实测与基准对比</strong></sub></td>
  </tr>
</table>

## 仓库目录结构

```text
rivet-a/
├── README.zh-CN.md         # 正式简体中文技术文档
├── README.md               # 正式英文技术文档
├── brand/                  # 深浅色自适应矢量品牌标识
├── chips/
│   └── rivet-a1/          # RIVET-A1 (RTL, tests, STA/HIL receipts, REPORT.pdf)
├── archive-v2/             # Deduplicated pre-3.0 historical design snapshots
└── LICENSE                 # MIT 开源许可证
```

## 早期版本归档（`archive-v2/`）

尚未合入 3.0 真板主线的早期探索代际（[`rivet-a2`](archive-v2/rivet-a2/), [`rivet-a3`](archive-v2/rivet-a3/)）已统一归整至 [`archive-v2/`](archive-v2/README.zh-CN.md) 独立目录，并与上方 100% 真板上板签核的 `chips/` 主展目录严格区分。
