`timescale 1ns/1ps

module behavior_tb;
    `include "role_driver.svh"

    vulcan_role dut (
        .clk(clk), .reset(rst), .reg_read(reg_read), .reg_write(reg_write),
        .reg_addr(reg_addr), .reg_wdata(reg_wdata), .reg_rdata(reg_rdata), .reg_rvalid(reg_rvalid),
        .ddr_clk(ddr_clk), .ddr_reset(ddr_rst), .amm_ready(amm_ready),
        .amm_read(amm_read), .amm_write(amm_write), .amm_address(amm_address),
        .amm_readdata(amm_readdata), .amm_writedata(amm_writedata), .amm_burstcount(amm_burstcount),
        .amm_byteenable(amm_byteenable), .amm_readdatavalid(amm_readdatavalid),
        .dma_cmd_ready(1'b0), .dma_cpl_valid(1'b0), .dma_cpl_error(1'b0), .dma_abort(1'b0),
        .dma_tx_ready(1'b0), .dma_rx_valid(1'b0), .dma_rx_last(1'b0), .dma_rx_data('0), .dma_rx_keep('0)
    );

    bit g_in, g_open, g_ready_out;
    wire g_ready_in, g_out, g_fault;
    bit [127:0] g_key, g_aad, g_data, g_received;
    bit [95:0] g_iv;
    bit [4:0] g_an, g_n;
    wire [127:0] g_result, g_tag;
    wire [4:0] g_length;
    rivet_a2_gcm gcm (
        .clk(clk), .reset(rst), .in_valid(g_in), .in_ready(g_ready_in), .open(g_open),
        .key(g_key), .iv(g_iv), .aad_len(g_an), .aad(g_aad), .data_len(g_n), .data(g_data),
        .received_tag(g_received), .out_valid(g_out), .out_ready(g_ready_out),
        .out_data(g_result), .data_length(g_length), .tag(g_tag), .auth_fault(g_fault)
    );

    bit c_start, c_valid, c_last;
    bit [511:0] c_data;
    bit [6:0] c_bytes;
    wire c_ready, c_done;
    wire [31:0] c_crc;
    rivet_a2_crc crc (
        .clk(clk), .reset(rst), .start(c_start), .in_valid(c_valid), .in_ready(c_ready),
        .in_data(c_data), .in_bytes(c_bytes), .in_last(c_last), .done(c_done), .crc(c_crc)
    );

    task automatic extra_checks();
        int fd, parsed, rows;
        string line, id;
        logic [127:0] want_data, want_tag;
        logic [4:0] want_length;
        bit want_fault;
        int crc_rows, beats, tail;
        logic [31:0] want_crc;
        fd = $fopen("gcm.txt", "r");
        if (!fd || $fscanf(fd, "%d\n", rows) != 1 || rows < 4)
            $fatal(1, "[GCM_INPUT] missing fixture");
        for (int i = 0; i < rows; i++) begin
            @(negedge clk);
            if (!$fgets(line, fd)) $fatal(1, "[GCM_INPUT] truncated row %0d", i);
            parsed = $sscanf(line, "%s %h %h %h %h %h %h %h %h %h %h %h %h",
                id, g_open, g_key, g_iv, g_an, g_aad, g_n, g_data, g_received,
                want_data, want_length, want_tag, want_fault);
            if (parsed != 13 || !g_ready_in) $fatal(1, "[GCM_INPUT] %s fields=%0d", id, parsed);
            g_in = 1;
            @(negedge clk);
            g_in = 0;
            for (int t = 0; t < 512 && !g_out; t++) @(negedge clk);
            repeat (4) begin
                if (!g_out || {g_result,g_length,g_tag,g_fault} !== {want_data,want_length,want_tag,want_fault})
                    $fatal(1, "[GCM_ORACLE] %s data=%032h length=%0d tag=%032h auth=%0d",
                            id,g_result,g_length,g_tag,g_fault);
                @(negedge clk);
            end
            $display("RIVET_GCM %s %032h %0d %032h %0d", id, g_result,g_length,g_tag,g_fault);
            g_ready_out = 1;
            @(negedge clk);
            g_ready_out = 0;
            if (g_out) $fatal(1, "[GCM_STALL] output did not retire");
        end
        $fclose(fd);

        fd = $fopen("crc.txt", "r");
        if (!fd || $fscanf(fd, "%d\n", crc_rows) != 1 || crc_rows != 64)
            $fatal(1, "[CRC_INPUT] missing contiguous CRC beat fixture");
        for (int row = 0; row < crc_rows; row++) begin
            if (!$fgets(line, fd) || $sscanf(line, "%d %d %h", beats, tail, want_crc) != 3)
                $fatal(1, "[CRC_INPUT] malformed header %0d", row);
            @(negedge clk);
            c_start = 1;
            @(negedge clk);
            c_start = 0;
            for (int i = 0; i < beats; i++) begin
                if (!$fgets(line, fd) || $sscanf(line, "%h", c_data) != 1)
                    $fatal(1, "[CRC_INPUT] malformed beat %0d/%0d", row, i);
                c_valid = 1;
                c_last = i == beats-1;
                c_bytes = c_last ? 7'(tail) : 7'd64;
                if (!c_ready) $fatal(1, "[CRC_II] gap in unstalled skid acceptance at beat %0d", i);
                @(negedge clk);
            end
            c_valid = 0;
            for (int t = 0; t < 32 && !c_done; t++) @(negedge clk);
            if (!c_done || c_crc !== want_crc)
                $fatal(1, "[CRC_ORACLE] tail=%0d expected=%08h actual=%08h", tail, want_crc, c_crc);
            $display("RIVET_CRC %0d %0d %08h", tail, beats, c_crc);
        end
        $fclose(fd);
    endtask
endmodule
