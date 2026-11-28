`timescale 1ns/1ps

module rivet_a2_dma (
    input wire clk, reset, abort, cancel,
    output wire online,
    input wire start, write_host,
    input wire [63:0] host_address,
    input wire [17:0] length,
    input wire source_valid,
    output wire source_ready,
    input wire [127:0] source_data,
    output wire sink_valid,
    output wire [127:0] sink_data,
    output wire [4:0] sink_bytes,
    output logic done, error,
    output wire dma_cmd_valid, dma_cmd_write,
    input wire dma_cmd_ready,
    output wire [63:0] dma_cmd_addr,
    output wire [25:0] dma_cmd_bytes,
    input wire dma_cpl_valid, dma_cpl_error,
    output wire dma_cpl_ready,
    output wire dma_tx_valid, dma_tx_last,
    input wire dma_tx_ready,
    output wire [127:0] dma_tx_data,
    output wire [15:0] dma_tx_keep,
    input wire dma_rx_valid, dma_rx_last,
    output wire dma_rx_ready,
    input wire [127:0] dma_rx_data,
    input wire [15:0] dma_rx_keep
);
    import rivet_a2_pkg::*;
    typedef enum logic [1:0] {IDLE, PLAN, ISSUE, ACTIVE} state_t;
    state_t state;
    logic poisoned, write_q, saw_completion, saw_end, saw_abort, frame_error;
    logic [63:0] address_q;
    length_t remaining;
    logic [7:0] physical_n, physical_left, logical_left;
    wire [12:0] page_left = 13'd4096 - {1'b0, address_q[11:0]};
    wire [7:0] page_limit = page_left < 128 ? page_left[7:0] : 8'd128;
    wire [7:0] segment_n = remaining < length_t'(page_limit) ? remaining[7:0] : page_limit;
    wire [7:0] segment_wire_n = (segment_n + 8'd3) & 8'hfc;
    wire [4:0] wire_bytes = physical_left >= 16 ? 5'd16 : physical_left[4:0];
    wire [4:0] live_bytes = logical_left >= 16 ? 5'd16 : logical_left[4:0];

    assign online = !reset && !abort && !poisoned;
    assign dma_cmd_valid = state == ISSUE && online && !cancel;
    assign dma_cmd_write = write_q;
    assign dma_cmd_addr = address_q;
    assign dma_cmd_bytes = {18'b0, physical_n};
    assign dma_cpl_ready = 1'b1;
    assign dma_rx_ready = 1'b1;
    wire cmd_taken = dma_cmd_valid && dma_cmd_ready;
    wire command_active = state == ACTIVE || cmd_taken;
    wire rx_taken = command_active && !write_q && dma_rx_valid;
    wire tx_taken = dma_tx_valid && dma_tx_ready;
    wire at_end = physical_left <= 16;
    wire bad_boundary = rx_taken && (saw_end || dma_rx_last != at_end);
    wire bad_keep = rx_taken && dma_rx_keep != keep16(wire_bytes);
    wire end_taken = (rx_taken && (dma_rx_last || at_end)) || (tx_taken && at_end);
    wire cpl_reject = dma_cpl_valid && dma_cpl_error;
    wire retired = cpl_reject || (saw_abort && !abort) ||
                   ((saw_completion || dma_cpl_valid) && (saw_end || end_taken));
    wire failed = frame_error || bad_boundary || bad_keep || abort || saw_abort || cpl_reject;

    assign dma_tx_valid = !reset && !abort && state == ACTIVE && write_q && !saw_end && source_valid;
    assign dma_tx_last = at_end;
    assign dma_tx_keep = keep16(wire_bytes);
    assign dma_tx_data = swap128(mask128_be(swap128(source_data), live_bytes));
    assign source_ready = !reset && !abort && state == ACTIVE && write_q && !saw_end && dma_tx_ready;
    assign sink_valid = rx_taken && !saw_end && !bad_boundary && !bad_keep && !saw_abort && !abort;
    assign sink_data = swap128(mask128_be(swap128(dma_rx_data), live_bytes));
    assign sink_bytes = live_bytes;

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (reset) begin
            state <= IDLE;
            {poisoned, error, write_q, address_q, remaining} <= '0;
        end else begin
            if (bad_boundary)
                poisoned <= 1'b1;
            // These are both retired independently: native completion can
            // precede the final role beat, including on the command cycle.
            if (command_active) begin
                if (dma_cpl_valid) saw_completion <= 1'b1;
                if (abort) saw_abort <= 1'b1;
                if (end_taken) saw_end <= 1'b1;
                if (bad_boundary || bad_keep) frame_error <= 1'b1;
                if ((rx_taken || tx_taken) && !saw_end) begin
                    logical_left <= logical_left - {3'b0, live_bytes};
                    physical_left <= physical_left - {3'b0, wire_bytes};
                end
            end

            case (state)
                IDLE: if (start) begin
                    error <= !online;
                    if (!online || length == 0) done <= 1'b1;
                    else begin
                        write_q <= write_host;
                        address_q <= host_address;
                        remaining <= length;
                        state <= PLAN;
                    end
                end
                PLAN: if (cancel || !online) begin
                    error <= !online;
                    done <= 1'b1;
                    state <= IDLE;
                end else begin
                    {saw_completion, saw_end, saw_abort, frame_error} <= '0;
                    physical_n <= segment_wire_n;
                    physical_left <= segment_wire_n;
                    logical_left <= segment_n;
                    remaining <= remaining - length_t'(segment_n);
                    state <= ISSUE;
                end
                ISSUE: if (cancel || !online) begin
                    done <= 1'b1;
                    error <= !online;
                    state <= IDLE;
                end else if (cmd_taken) state <= ACTIVE;
                ACTIVE: begin end
                default: state <= IDLE;
            endcase
            if (command_active && retired) begin
                if (failed || cancel || remaining == 0) begin
                    done <= 1'b1;
                    error <= failed;
                    state <= IDLE;
                end else begin
                    address_q <= address_q + {56'b0, physical_n};
                    state <= PLAN;
                end
            end
        end
    end
endmodule
