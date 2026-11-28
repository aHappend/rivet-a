`timescale 1ns/1ps

module rivet_a2_reset_bridge (
    input wire clk, reset,
    output wire hold
);
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [2:0] release_sync /* synthesis preserve dont_replicate */;
    always_ff @(posedge clk or posedge reset)
        if (reset) release_sync <= '1;
        else release_sync <= {release_sync[1:0], 1'b0};
    assign hold = release_sync[2];
endmodule

module rivet_a2_ddr (
    input wire clk, reset,
    output wire online,
    input wire start, write_burst,
    output wire ready,
    input wire [25:0] line_address,
    input wire [4:0] line_count,
    input wire tx_valid,
    output wire tx_ready,
    input wire [511:0] tx_data,
    input wire [63:0] tx_mask,
    output wire rx_valid,
    input wire rx_ready,
    output logic [511:0] rx_data,
    output logic done,
    input wire ddr_clk, ddr_reset, amm_ready,
    output wire amm_read, amm_write,
    output wire [25:0] amm_address,
    input wire [511:0] amm_readdata,
    output wire [511:0] amm_writedata,
    output wire [6:0] amm_burstcount,
    output wire [63:0] amm_byteenable,
    input wire amm_readdatavalid
);
    import rivet_a2_pkg::*;
    wire flush = reset || ddr_reset;
    wire role_hold, mailbox_hold, bus_hold;
    rivet_a2_reset_bridge role_release (clk, flush, role_hold);
    rivet_a2_reset_bridge mailbox_release (ddr_clk, flush, mailbox_hold);
    rivet_a2_reset_bridge bus_release (ddr_clk, ddr_reset, bus_hold);

    (* ramstyle = "M20K, no_rw_check" *) logic [31:0] cmd_ram [0:1];
    (* ramstyle = "M20K, no_rw_check" *) logic [575:0] tx_ram [0:BURST_LINES-1];
    (* ramstyle = "M20K, no_rw_check" *) logic [511:0] rx_ram [0:BURST_LINES-1];
    logic request /* synthesis preserve dont_replicate */;
    logic ack /* synthesis preserve dont_replicate */;
    logic native_online /* synthesis preserve dont_replicate */;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] req_sync /* synthesis preserve dont_replicate */;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] ack_sync /* synthesis preserve dont_replicate */;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] online_sync /* synthesis preserve dont_replicate */;
    typedef enum logic [2:0] {R_IDLE, R_FILL, R_PUBLISH, R_WAIT, R_READ} role_state_t;
    typedef enum logic [2:0] {N_IDLE, N_CMD, N_WLOAD, N_WRITE, N_READ, N_RETURN} native_state_t;
    role_state_t role_state;
    native_state_t native_state;
    logic role_write, rx_full;
    logic [4:0] role_count, role_index;

    assign online = !role_hold && online_sync[1];
    assign ready = online && role_state == R_IDLE;
    assign tx_ready = online && role_state == R_FILL;
    assign rx_valid = online && role_state == R_READ && rx_full;
    wire cmd_put = start && ready;
    wire tx_put = tx_valid && tx_ready;
    wire rx_take = rx_valid && rx_ready;
    wire rx_get = online && role_state == R_READ && role_index < role_count && (!rx_full || rx_take);

    // The slot cannot be reused until ack, then (for reads) until all saved
    // beats drain. The entire native read burst always fits before it issues.
    always_ff @(posedge clk) begin
        if (cmd_put)
            cmd_ram[!request] <= {write_burst, line_address, line_count};
        if (tx_put)
            tx_ram[role_index[3:0]] <= {tx_mask, tx_data};
        if (rx_get)
            rx_data <= rx_ram[role_index[3:0]];
    end

    always_ff @(posedge clk or posedge role_hold) begin
        if (role_hold) begin
            {ack_sync, online_sync, request, rx_full, done} <= '0;
            role_state <= R_IDLE;
            {role_count, role_index, role_write} <= '0;
        end else begin
            ack_sync <= {ack_sync[0], ack};
            online_sync <= {online_sync[0], native_online};
            done <= 1'b0;
            case (role_state)
                R_IDLE: if (cmd_put) begin
                    role_write <= write_burst;
                    role_count <= line_count;
                    role_index <= 0;
                    role_state <= write_burst ? R_FILL : R_PUBLISH;
                end
                R_FILL: if (tx_put) begin
                    role_index <= role_index + 1'b1;
                    if (role_index + 5'd1 == role_count) role_state <= R_PUBLISH;
                end
                R_PUBLISH: begin
                    request <= !request;
                    role_state <= R_WAIT;
                end
                R_WAIT: if (ack_sync[1] == request) begin
                    role_index <= 0;
                    if (role_write) begin
                        role_state <= R_IDLE;
                        done <= 1'b1;
                    end else role_state <= R_READ;
                end
                R_READ: begin
                    if (rx_get) begin
                        role_index <= role_index + 1'b1;
                        rx_full <= 1'b1;
                    end else if (rx_take) begin
                        rx_full <= 1'b0;
                        done <= 1'b1;
                        role_state <= R_IDLE;
                    end
                end
                default: role_state <= R_IDLE;
            endcase
        end
    end

    logic ticket;
    logic [31:0] native_cmd;
    logic [575:0] native_tx;
    logic [4:0] native_index;
    wire [4:0] native_count = native_cmd[4:0];
    wire [4:0] next_index = native_index + 1'b1;
    wire last = next_index == native_count;
    wire take_cmd = native_online && native_state == N_IDLE && req_sync[1] != ack;
    wire take_write = amm_write && amm_ready;
    wire take_read = amm_read && amm_ready;
    wire save_read = amm_readdatavalid && (native_state == N_RETURN || take_read) && !bus_hold;
    wire retire = (take_write || save_read) && last;
    assign amm_write = native_state == N_WRITE && !bus_hold;
    assign amm_read = native_state == N_READ && !bus_hold;
    assign amm_address = native_cmd[30:5];
    assign amm_burstcount = {2'b0, native_count};
    assign amm_writedata = native_tx[511:0];
    assign amm_byteenable = amm_read ? 64'hffffffffffffffff : native_tx[575:512];

    always_ff @(posedge ddr_clk) begin
        if (take_cmd)
            native_cmd <= cmd_ram[req_sync[1]];
        if (native_state == N_WLOAD || (take_write && !last))
            native_tx <= tx_ram[native_state == N_WLOAD ? 4'b0 : next_index[3:0]];
        if (save_read)
            rx_ram[native_index[3:0]] <= amm_readdata;
    end

    always_ff @(posedge ddr_clk or posedge mailbox_hold) begin
        if (mailbox_hold) begin
            {req_sync, ack, native_online} <= '0;
        end else begin
            req_sync <= {req_sync[0], request};
            if (!bus_hold && native_state == N_IDLE)
                native_online <= 1'b1;
            if (retire && native_online)
                ack <= ticket;
        end
    end

    // Role reset discards the mailbox epoch, not an Avalon request already
    // presented to the controller. Retain the native state through that drain.
    always_ff @(posedge ddr_clk) begin
        if (bus_hold) begin
            native_state <= N_IDLE;
            {native_index, ticket} <= '0;
        end else begin
            if (take_write || save_read)
                native_index <= next_index;
            case (native_state)
                N_IDLE: if (take_cmd) begin
                    ticket <= req_sync[1];
                    native_index <= 0;
                    native_state <= N_CMD;
                end
                N_CMD: native_state <= native_cmd[31] ? N_WLOAD : N_READ;
                N_WLOAD: native_state <= N_WRITE;
                N_WRITE: if (retire) native_state <= N_IDLE;
                N_READ: if (take_read) native_state <= retire ? N_IDLE : N_RETURN;
                N_RETURN: if (retire) native_state <= N_IDLE;
                default: native_state <= N_IDLE;
            endcase
        end
    end
endmodule
