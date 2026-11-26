`timescale 1ns/1ps

module rivet_a1_dma (
    input  wire         clk, reset, dma_abort,
    input  wire         line_valid, line_write,
    output wire         line_ready,
    input  wire [57:0]  line_address,
    input  wire [511:0] line_tx_data,
    output logic [511:0] line_rx_data,
    output logic        line_done, line_error,
    output wire         rx_taken, tx_taken,
    output wire         dma_cmd_valid, dma_cmd_write,
    input  wire         dma_cmd_ready,
    output wire [63:0]  dma_cmd_addr,
    output wire [25:0]  dma_cmd_bytes,
    input  wire         dma_cpl_valid, dma_cpl_error,
    output wire         dma_cpl_ready,
    output wire         dma_tx_valid, dma_tx_last,
    input  wire         dma_tx_ready,
    output wire [127:0] dma_tx_data,
    output wire [15:0]  dma_tx_keep,
    input  wire         dma_rx_valid, dma_rx_last,
    output wire         dma_rx_ready,
    input  wire [127:0] dma_rx_data,
    input  wire [15:0]  dma_rx_keep
);
    typedef enum logic [1:0] {IDLE, ISSUE, TRANSFER} state_t;
    state_t state;
    logic write_line, frame_end, frame_error, completion;
    logic [2:0] beat;
    logic [57:0] addr;
    logic [511:0] send_data;

    // A soft reset doesn't reset the shell CDC. Finish a committed line even
    // if the controller no longer wants it. Shell abort discards the epoch;
    // completion still drains while abort is asserted.
    wire live = !reset && !dma_abort;
    assign line_ready = live && state == IDLE;
    assign dma_cmd_valid = live && state == ISSUE;
    assign dma_cmd_write = write_line;
    assign dma_cmd_addr = {addr, 6'b0};
    assign dma_cmd_bytes = 26'd64;
    assign dma_cpl_ready = 1'b1;
    assign dma_rx_ready = 1'b1;
    assign dma_tx_valid = live && state == TRANSFER && write_line && !frame_end;
    assign dma_tx_last = beat == 3'd3;
    assign dma_tx_keep = '1;
    assign dma_tx_data = send_data[128*beat[1:0] +: 128];

    wire cmd_taken = dma_cmd_valid && dma_cmd_ready;
    wire transferring = live && (state == TRANSFER || cmd_taken);
    assign rx_taken = transferring && !write_line && dma_rx_valid;
    assign tx_taken = dma_tx_valid && dma_tx_ready;
    wire end_taken = (rx_taken && dma_rx_last) || (tx_taken && dma_tx_last);
    wire bad_beat = rx_taken && (frame_end || beat >= 3'd4 ||
                                dma_rx_keep != 16'hffff || dma_rx_last != (beat == 3'd3));

    always_ff @(posedge clk) begin
        line_done <= 1'b0;
        if (!live) begin
            state <= IDLE;
            line_error <= 1'b0;
        end else if (line_valid && line_ready) begin
            state <= ISSUE;
            write_line <= line_write;
            addr <= line_address;
            if (line_write)
                send_data <= line_tx_data;
            beat <= '0;
            frame_end <= 1'b0;
            frame_error <= 1'b0;
            completion <= 1'b0;
            line_error <= 1'b0;
        end else if (transferring) begin
            if (cmd_taken)
                state <= TRANSFER;
            if (rx_taken && !frame_end && beat < 3'd4)
                line_rx_data[128*beat[1:0] +: 128] <= dma_rx_data;
            if ((rx_taken || tx_taken) && beat < 3'd4)
                beat <= beat + 3'd1;
            if (end_taken)
                frame_end <= 1'b1;
            if (bad_beat)
                frame_error <= 1'b1;
            if (dma_cpl_valid)
                completion <= 1'b1;
            if ((dma_cpl_valid && dma_cpl_error) ||
                ((completion || dma_cpl_valid) && (frame_end || end_taken))) begin
                state <= IDLE;
                line_done <= 1'b1;
                line_error <= frame_error || bad_beat || (dma_cpl_valid && dma_cpl_error);
            end
        end
    end
endmodule
