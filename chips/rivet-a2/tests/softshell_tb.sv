`timescale 1ns/1ps

module softshell_tb;
    `include "role_driver.svh"

    bit pcie_clk, pcie_rst = 1;
    always #6.5 pcie_clk = !pcie_clk;
    wire rd_req, wr_req, rx_afull;
    wire [63:0] rd_addr, wr_addr;
    wire [25:0] rd_bytes, wr_bytes;
    bit rd_ack, wr_ack, rx_push, tx_pop, wr_done;
    bit [255:0] rx_data;
    wire [255:0] tx_data;

    SoftShell shell (
        .clk_100(clk), .rst_100(rst),
        .aslregA_read_in(reg_read), .aslregA_write_in(reg_write), .aslregA_addr_in(reg_addr),
        .aslregA_wrdata_in(reg_wdata), .aslregA_rddata_out(reg_rdata), .aslregA_rdvalid_out(reg_rvalid),
        .ammA_clk(ddr_clk), .ammA_rst(ddr_rst), .ammA_ready_in(amm_ready),
        .ammA_read_out(amm_read), .ammA_write_out(amm_write), .ammA_address_out(amm_address),
        .ammA_readdata_in(amm_readdata), .ammA_writedata_out(amm_writedata),
        .ammA_burstcount_out(amm_burstcount), .ammA_byteenable_out(amm_byteenable),
        .ammA_readdatavalid_in(amm_readdatavalid),
        .pcieA_clk(pcie_clk), .pcieA_rst(pcie_rst),
        .pcieA_rdreq_out(rd_req), .pcieA_rdack_in(rd_ack), .pcieA_rdaddr_out(rd_addr),
        .pcieA_rdbytes_out(rd_bytes), .pcieA_rddata_in(rx_data), .pcieA_rddata_wren_in(rx_push),
        .pcieA_rddata_afull_out(rx_afull),
        .pcieA_wrreq_out(wr_req), .pcieA_wrack_in(wr_ack), .pcieA_wraddr_out(wr_addr),
        .pcieA_wrbytes_out(wr_bytes), .pcieA_wrdata_out(tx_data), .pcieA_wrdata_rden_in(tx_pop),
        .pcieA_wrdone_in(wr_done)
    );

    localparam int HOST = 'hfe0, DMA_DEST = 'he0000, COUNT = 259;
    int abort_completions, tx_halves, rx_halves, tx_last, rx_last;
    always @(posedge clk) if (!rst) begin
        if (shell.role_abort && shell.cpl_valid) begin
            abort_completions <= abort_completions + 1;
            if (!shell.cpl_ready) $fatal(1, "[DMA_ABORT] completion blocked by abort");
        end
        if (shell.tx_valid && shell.tx_ready) begin
            tx_halves <= tx_halves + 1;
            if (shell.tx_last) tx_last <= tx_last + 1;
        end
        if (shell.rx_valid && shell.rx_ready) begin
            rx_halves <= rx_halves + 1;
            if (shell.rx_last) rx_last <= rx_last + 1;
        end
    end

    function automatic byte unsigned pattern(int i);
        return 8'(i * 13 + 167);
    endfunction

    task automatic native_wait(bit writing, int address, int bytes);
        @(negedge pcie_clk);
        for (int t = 0; t < 1000 && !(writing ? wr_req : rd_req); t++) @(negedge pcie_clk);
        repeat (3) begin
            if (!(writing ? wr_req : rd_req) || (writing ? wr_addr : rd_addr) !== 64'(address) ||
                    (writing ? wr_bytes : rd_bytes) !== 26'(bytes))
                $fatal(1, "[DMA_GEOMETRY] write=%0d addr=%h/%h expected=%h bytes=%d/%d expected=%d",
                        writing, rd_addr, wr_addr, address, rd_bytes, wr_bytes, bytes);
            @(negedge pcie_clk);
        end
    endtask

    task automatic native_rx(int start, int bytes);
        rd_ack = 1;
        @(negedge pcie_clk);
        rd_ack = 0;
        for (int offset = 0; offset < bytes; offset += 32) begin
            for (int b = 0; b < 32; b++)
                rx_data[8*b +: 8] = offset + b < bytes && start + offset + b < COUNT
                                     ? pattern(start + offset + b) : 8'hd6;
            @(negedge pcie_clk);
            for (int t = 0; t < 1000 && rx_afull; t++) @(negedge pcie_clk);
            if (rx_afull) $fatal(1, "[DMA_RX] no FIFO space for admitted frame");
            rx_push = 1;
            @(negedge pcie_clk);
            rx_push = 0;
        end
    endtask

    task automatic native_tx(int start, int bytes, bit early_done);
        bit [7:0] want;
        wr_ack = 1;
        @(negedge pcie_clk);
        wr_ack = 0;
        for (int offset = 0; offset < bytes; offset += 32) begin
            repeat (3) @(negedge pcie_clk);
            for (int b = 0; b < 32; b++) begin
                want = offset + b < bytes && start + offset + b < COUNT ? pattern(start + offset + b) : 0;
                if (tx_data[8*b +: 8] !== want)
                    $fatal(1, "[DMA_TX] byte=%0d expected=%02h actual=%02h",
                            start + offset + b, want, tx_data[8*b +: 8]);
            end
            tx_pop = 1;
            wr_done = early_done && offset + 32 >= bytes;
            @(negedge pcie_clk);
            tx_pop = 0;
            wr_done = 0;
        end
        if (!early_done) begin
            repeat (5) @(negedge pcie_clk);
            wr_done = 1;
            @(negedge pcie_clk);
            wr_done = 0;
        end
    endtask

    task automatic dma_start(bit writing, int n, bit short_capacity = 0);
        putreg(3, 1);
        putreg(14, 64'(HOST));
        if (writing) putreg(8, 64'(DMA_DEST));
        else putreg(9, 64'(DMA_DEST));
        putreg(11, 64'(short_capacity ? n : (n + 3) & ~3));
        putreg(10, 64'(n));
        putreg(2, writing ? 7 : 6);
    endtask

    task automatic dma_readback();
        logic [63:0] word;
        bit [7:0] want;
        putreg(3, 0);
        putreg(8, 64'(DMA_DEST));
        putreg(10, 64'(COUNT + 1));
        putreg(2, 7);
        check_result("dma_ddr_readback", "DMA_RX", 'h2, COUNT + 1, 0, 0, (COUNT + 64)/64, 1);
        for (int offset = 0; offset <= COUNT; offset += 8) begin
            putreg(15, 64'(offset / 8));
            getreg(16, word);
            for (int b = 0; b < 8; b++) begin
                want = offset + b < COUNT ? pattern(offset + b) : offset + b == COUNT ? 8'ha7 : 0;
                if (word[8*b +: 8] !== want)
                    $fatal(1, "[DMA_RX] DDR byte=%0d expected=%02h actual=%02h",
                        offset+b, want, word[8*b +: 8]);
            end
        end
        retire();
    endtask

    task automatic extra_checks();
        logic [63:0] status, value;
        int previous_writes, previous_reads;
        int offsets[3] = '{0, 32, 160};
        int segments[3] = '{32, 128, 100};
        @(negedge pcie_clk);
        pcie_rst = 0;
        idle_ready(1);

        // Establish a real transport tail sentinel before the two independent DMA transfers.
        putreg(3, 0);
        putreg(9, 64'(DMA_DEST));
        putreg(10, 64'(COUNT + 1));
        putreg(11, 64'(COUNT + 1));
        for (int i = 0; i <= COUNT/8; i++) begin
            putreg(15, 64'(i));
            putreg(16, 64'ha7a7a7a7a7a7a7a7);
        end
        putreg(2, 6);
        check_result("dma_seed", "DMA_RX", 'h2, COUNT + 1, 0, (COUNT + 64)/64, 0, 1);
        retire();

        dma_start(0, COUNT, 1);
        check_result("dma_short_capacity", "DMA_GEOMETRY", 'h102, 0, 0, 0, 0, 1);
        if (rd_req || wr_req) $fatal(1, "[DMA_GEOMETRY] invalid descriptor reached the native bus");
        retire();
        dma_start(0, COUNT);
        foreach (segments[i]) begin
            native_wait(0, HOST + offsets[i], segments[i]);
            native_rx(offsets[i], segments[i]);
        end
        check_result("dma_put", "DMA_RX", 'h2, COUNT, 0, (COUNT + 63)/64, 0, 1);
        retire();
        dma_readback();
        dma_start(1, COUNT);
        foreach (segments[i]) begin
            native_wait(1, HOST + offsets[i], segments[i]);
            native_tx(offsets[i], segments[i], i == 2);
        end
        check_result("dma_get", "DMA_TX", 'h2, COUNT, 0, 0, (COUNT + 63)/64, 1);
        retire();
        if (tx_halves != 17 || rx_halves != 17 || tx_last != 3 || rx_last != 3)
            $fatal(1, "[DMA_STREAM] role 128-bit beat/frame counts differ");

        previous_writes = native_writes;
        dma_start(0, 32);
        native_wait(0, HOST, 32);
        putreg(9, 'h1234);
        getreg(22, value);
        if (value != 2) $fatal(1, "[CSR_BUSY] descriptor write not rejected");
        getreg(9, value);
        if (value != 64'(DMA_DEST)) $fatal(1, "[CSR_BUSY] active descriptor overwritten");
        putreg(2, 5);
        getreg(1, status);
        if ((status & 7) != 1) $fatal(1, "[DMA_CANCEL] cancelled transaction retired before drain");
        @(negedge pcie_clk);
        native_rx(0, 32);
        check_result("dma_cancel_drained", "DMA_CANCEL", 'h802, 0, 0, 0, 0, 1);
        if (native_writes != previous_writes) $fatal(1, "[DMA_CANCEL] cancelled DMA modified DDR");
        retire();

        dma_start(0, 32);
        native_wait(0, HOST, 32);
        wr_done = 1; // An out-of-phase native completion raises abort and a failed completion.
        @(negedge pcie_clk);
        wr_done = 0;
        check_result("dma_native_fault", "DMA_ABORT", 'h602, 0, 0, 0, 0, 1);
        if (abort_completions != 1 || native_writes != previous_writes)
            $fatal(1, "[DMA_ABORT] abort/completion race was not observed safely");
        retire();
        @(negedge pcie_clk);
        pcie_rst = 1;
        repeat (8) @(negedge pcie_clk);
        pcie_rst = 0;
        idle_ready(1);
        dma_start(0, 32);
        native_wait(0, HOST, 32);
        native_rx(0, 32);
        check_result("dma_restarted", "DMA_RESET", 'h2, 32, 0, 1, 0, 1);
        retire();
        dma_readback();

        putreg(8, 64'(DMA_DEST));
        putreg(10, 64'(COUNT + 1));
        return_hold = 1;
        previous_reads = native_reads;
        putreg(2, 7);
        for (int t = 0; t < 1000 && native_reads == previous_reads; t++) @(negedge clk);
        if (native_reads == previous_reads) $fatal(1, "[DDR_RESET] no accepted request to drain");
        rst = 1;
        repeat (10) @(negedge clk);
        rst = 0;
        repeat (16) @(negedge clk);
        getreg(1, status);
        if ((status & 14) != 0) $fatal(1, "[DDR_RESET] old status/key or fresh DDR ownership exposed");
        return_hold = 0;
        idle_ready(1);
        dma_readback();
        $display("RIVET_PROTOCOL dma_segments=3 rx_halves=17 tx_halves=17 abort_completions=%0d ddr_reset_drain=1",
                 abort_completions);
    endtask
endmodule
