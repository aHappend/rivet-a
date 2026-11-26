`timescale 1ns/1ps

module vulcan_role (
    input  wire         clk, reset,
    input  wire         reg_read, reg_write,
    input  wire [17:0]  reg_addr,
    input  wire [63:0]  reg_wdata,
    output logic [63:0] reg_rdata,
    output logic        reg_rvalid,
    output wire [31:0]  role_id, role_version, role_status,

    input  wire         ddr_clk, ddr_reset, amm_ready,
    output wire         amm_read, amm_write,
    output wire [25:0]  amm_address,
    input  wire [511:0] amm_readdata,
    output wire [511:0] amm_writedata,
    output wire [6:0]   amm_burstcount,
    output wire [63:0]  amm_byteenable,
    input  wire         amm_readdatavalid,

    output wire         dma_cmd_valid, dma_cmd_write,
    input  wire         dma_cmd_ready,
    output wire [63:0]  dma_cmd_addr,
    output wire [25:0]  dma_cmd_bytes,
    input  wire         dma_cpl_valid, dma_cpl_error,
    output wire         dma_cpl_ready,
    input  wire         dma_abort,
    output wire         dma_tx_valid, dma_tx_last,
    input  wire         dma_tx_ready,
    output wire [127:0] dma_tx_data,
    output wire [15:0]  dma_tx_keep,
    input  wire         dma_rx_valid, dma_rx_last,
    output wire         dma_rx_ready,
    input  wire [127:0] dma_rx_data,
    input  wire [15:0]  dma_rx_keep
);
    localparam logic [63:0] MAGIC = 64'h5249_5645_545f_4131;
    localparam logic [31:0] ROLE_ID = 32'h0002_5241, ROLE_VERSION = 32'h0002_0000;
    localparam logic [7:0] INVALID_COMMAND = 1, BUSY_ERROR = 2, NO_KEY = 3,
        BAD_DESCRIPTOR = 4, DMA_PROTOCOL = 5, RESULT_HELD = 6, TRANSPORT_RESET = 7,
        TRANSPORT_TIMEOUT = 8, HOST_VISIBILITY_UNQUALIFIED = 9;
    localparam logic [63:0] LOAD_KEY = 1, DIRECT = 2, RETIRE = 4, BULK = 8, CLEAR = 16, SOFT_RESET = 32;

    typedef enum logic [4:0] {
        IDLE, KEY_ISSUE, KEY_WAIT, DIRECT_ISSUE, DIRECT_WAIT, BULK_ENDS, BULK_RANGE,
        FETCH, FETCH_WAIT, SOURCE, SOURCE_WAIT, BLOCK_ISSUE, BLOCK_WAIT,
        DEST, DEST_WAIT, SEND, SEND_WAIT
    } state_t;
    state_t state, last_state;

    logic [63:0] block_count, host_source, host_dest, ddr_source, ddr_dest, direction_reg, tag_reg;
    logic [127:0] key_reg, direct_input, aes_command_data, latest_result;
    logic direction, result_valid, done_sticky, command_pending, cancel_core;
    logic [7:0] tag, error_code;
    logic [8:0] result_metadata;
    logic [31:0] blocks, ddr_reads, ddr_writes, dma_reads, dma_writes;
    logic [63:0] cycles, elapsed;

    logic [20:0] remaining;
    logic [18:0] padded_lines;
    logic [57:0] host_read_cursor, host_write_cursor;
    logic [24:0] source_cursor, dest_cursor;
    logic [58:0] host_read_end, host_write_end;
    logic [25:0] source_end, dest_end;
    logic [1:0] lane;
    logic [511:0] input_line, output_line;

    wire ddr_online, ddr_bus_ready, ddr_line_ready, ddr_line_done, ddr_write_observed;
    wire [511:0] ddr_line_data;
    wire dma_line_ready, dma_line_done, dma_line_error, dma_rx_taken, dma_tx_taken;
    wire [511:0] dma_line_data;
    logic was_ddr_online, was_dma_online;
    logic [26:0] phase_wait;
    wire transport_phase = state == FETCH || state == FETCH_WAIT || state == SOURCE ||
                           state == SOURCE_WAIT || state == DEST || state == DEST_WAIT ||
                           state == SEND || state == SEND_WAIT;
    wire native_loss = (was_ddr_online && !ddr_online) || (was_dma_online && dma_abort);
    wire timeout = transport_phase && phase_wait == 27'd99_999_999;
    wire command_write = reg_write && reg_addr == 18'd3;
    wire soft_reset = command_write && reg_wdata == SOFT_RESET;
    wire abort_work = soft_reset || native_loss || timeout;
    wire live = !reset && !abort_work;
    wire busy = state != IDLE;
    wire bulk_ready = !reset && !native_loss && dma_line_ready && ddr_line_ready;

    wire aes_key_ready, aes_key_loaded, aes_in_ready, aes_out_valid;
    wire [127:0] aes_out_block;
    wire [7:0] aes_out_tag;
    wire aes_out_direction;
    wire aes_key_valid = live && state == KEY_ISSUE;
    wire aes_in_valid = live && (state == DIRECT_ISSUE || state == BLOCK_ISSUE);
    wire aes_out_ready = live && (state == DIRECT_WAIT || state == BLOCK_WAIT);
    wire key_loaded = aes_key_loaded && state != KEY_ISSUE;
    wire command_ready = live && !busy && !result_valid && aes_key_ready;

    function automatic logic [127:0] reverse_bytes(input logic [127:0] data);
        for (int i = 0; i < 16; i++)
            reverse_bytes[127-8*i -: 8] = data[8*i +: 8];
    endfunction

    rivet_a1_top aes (
        .clk(clk), .rst_n(!reset && !cancel_core),
        .key_valid(aes_key_valid), .key_ready(aes_key_ready), .key_in(aes_command_data),
        .key_loaded(aes_key_loaded), .in_valid(aes_in_valid), .in_ready(aes_in_ready), .in_enc_dec(direction),
        .in_block(state == BLOCK_ISSUE ? reverse_bytes(input_line[128*lane +: 128]) : aes_command_data),
        .in_tag_id(tag), .out_valid(aes_out_valid), .out_ready(aes_out_ready), .out_block(aes_out_block),
        .out_tag_id(aes_out_tag), .out_enc_dec(aes_out_direction), .busy(), .err_unloaded_key()
    );

    wire ddr_dest_phase = state == DEST;
    rivet_a1_ddr ddr_bridge (
        .clk(clk), .ddr_clk(ddr_clk), .ddr_reset(ddr_reset),
        .request_valid(live && (state == SOURCE || state == DEST)), .request_ready(ddr_line_ready),
        .request_line(ddr_dest_phase ? dest_cursor : source_cursor),
        .request_data(ddr_dest_phase ? output_line : input_line),
        .response_valid(ddr_line_done), .response_capture(ddr_line_data),
        .online(ddr_online), .command_ready(ddr_bus_ready), .write_observed(ddr_write_observed),
        .amm_ready(amm_ready), .amm_readdatavalid(amm_readdatavalid), .amm_readdata(amm_readdata),
        .amm_read(amm_read), .amm_write(amm_write), .amm_address(amm_address),
        .amm_writedata(amm_writedata), .amm_burstcount(amm_burstcount), .amm_byteenable(amm_byteenable)
    );

    wire send = state == SEND;
    rivet_a1_dma dma_line (
        .clk(clk), .reset(reset), .dma_abort(dma_abort),
        .line_valid(live && (state == FETCH || send)), .line_write(send), .line_ready(dma_line_ready),
        .line_address(send ? host_write_cursor : host_read_cursor), .line_tx_data(output_line),
        .line_rx_data(dma_line_data), .line_done(dma_line_done), .line_error(dma_line_error),
        .rx_taken(dma_rx_taken), .tx_taken(dma_tx_taken),
        .dma_cmd_valid(dma_cmd_valid), .dma_cmd_write(dma_cmd_write), .dma_cmd_ready(dma_cmd_ready),
        .dma_cmd_addr(dma_cmd_addr), .dma_cmd_bytes(dma_cmd_bytes),
        .dma_cpl_valid(dma_cpl_valid), .dma_cpl_error(dma_cpl_error), .dma_cpl_ready(dma_cpl_ready),
        .dma_tx_valid(dma_tx_valid), .dma_tx_last(dma_tx_last), .dma_tx_ready(dma_tx_ready),
        .dma_tx_data(dma_tx_data), .dma_tx_keep(dma_tx_keep),
        .dma_rx_valid(dma_rx_valid), .dma_rx_last(dma_rx_last), .dma_rx_ready(dma_rx_ready),
        .dma_rx_data(dma_rx_data), .dma_rx_keep(dma_rx_keep)
    );

    wire shadow_address = reg_addr >= 18'd4 && reg_addr <= 18'd14;
    wire format_ok = direction_reg[63:1] == '0 && tag_reg[63:8] == '0;
    wire geometry_ok = block_count != 64'd0 && block_count <= 64'd1048576 &&
                       {host_source[5:0], host_dest[5:0], ddr_source[5:0], ddr_dest[5:0]} == '0 &&
                       {ddr_source[63:31], ddr_dest[63:31]} == '0;
    wire ranges_ok = !host_read_end[58] && !host_write_end[58] &&
                     source_end <= 26'h2000000 && dest_end <= 26'h2000000 &&
                     ({1'b0, host_read_cursor} >= host_write_end || {1'b0, host_write_cursor} >= host_read_end) &&
                     ({1'b0, source_cursor} >= dest_end || {1'b0, dest_cursor} >= source_end);

    logic [7:0] csr_error;
    always_comb begin
        csr_error = 8'd0;
        if (reg_write) begin
            if (command_write) begin
                case (reg_wdata)
                    CLEAR, SOFT_RESET: csr_error = 8'd0;
                    RETIRE: begin
                        if (busy) csr_error = BUSY_ERROR;
                        else if (!result_valid) csr_error = INVALID_COMMAND;
                    end
                    LOAD_KEY, DIRECT, BULK: begin
                        if (busy) csr_error = BUSY_ERROR;
                        else if (result_valid) csr_error = RESULT_HELD;
                        else if (!aes_key_ready) csr_error = BUSY_ERROR;
                        else if (reg_wdata != LOAD_KEY && !key_loaded) csr_error = NO_KEY;
                        else if (reg_wdata != LOAD_KEY && !format_ok) csr_error = BAD_DESCRIPTOR;
                        else if (reg_wdata == BULK && !geometry_ok) csr_error = BAD_DESCRIPTOR;
                        else if (reg_wdata == BULK && !bulk_ready) csr_error = TRANSPORT_RESET;
                    end
                    default: csr_error = INVALID_COMMAND;
                endcase
            end else if (!shadow_address)
                csr_error = INVALID_COMMAND;
            else if (busy)
                csr_error = BUSY_ERROR;
        end
    end

    assign role_id = ROLE_ID;
    assign role_version = ROLE_VERSION;
    assign role_status = {23'b0, command_ready, ddr_bus_ready, bulk_ready, (error_code != 8'd0),
                          done_sticky, result_valid, busy, key_loaded, command_pending};

    always_ff @(posedge clk) begin
        was_ddr_online <= !reset && ddr_online;
        was_dma_online <= !reset && !dma_abort;
        cancel_core <= !reset && abort_work;
        last_state <= reset ? IDLE : state;
        if (!live || !transport_phase || state != last_state)
            phase_wait <= '0;
        else
            phase_wait <= phase_wait + 27'd1;
    end

    always_ff @(posedge clk) begin
        if (reset || soft_reset) begin
            block_count <= '0;
            host_source <= '0;
            host_dest <= '0;
            ddr_source <= '0;
            ddr_dest <= '0;
            direction_reg <= '0;
            key_reg <= '0;
            direct_input <= '0;
            tag_reg <= '0;
        end else if (live && reg_write && !busy) begin
            case (reg_addr)
                18'd4:  block_count <= reg_wdata;
                18'd5:  host_source <= reg_wdata;
                18'd6:  host_dest <= reg_wdata;
                18'd7:  ddr_source <= reg_wdata;
                18'd8:  ddr_dest <= reg_wdata;
                18'd9:  direction_reg <= reg_wdata;
                18'd10: key_reg[63:0] <= reg_wdata;
                18'd11: key_reg[127:64] <= reg_wdata;
                18'd12: direct_input[63:0] <= reg_wdata;
                18'd13: direct_input[127:64] <= reg_wdata;
                18'd14: tag_reg <= reg_wdata;
                default: ;
            endcase
        end
    end

    wire key_or_direct = reg_wdata == LOAD_KEY || reg_wdata == DIRECT;
    wire accept_command = live && command_write && csr_error == 8'd0;
    wire start_measurement = (accept_command && key_or_direct) || (state == BULK_RANGE && ranges_ok);
    always_ff @(posedge clk) begin
        if (!live) begin
            state <= IDLE;
            result_valid <= 1'b0;
            latest_result <= '0;
            result_metadata <= '0;
            done_sticky <= 1'b0;
            error_code <= (reset || soft_reset) ? 8'd0 : native_loss ? TRANSPORT_RESET : TRANSPORT_TIMEOUT;
            command_pending <= 1'b0;
            elapsed <= '0;
            cycles <= '0;
            blocks <= '0;
            ddr_reads <= '0;
            ddr_writes <= '0;
            dma_reads <= '0;
            dma_writes <= '0;
        end else begin
            if (accept_command && reg_wdata == CLEAR) begin
                done_sticky <= 1'b0;
                error_code <= '0;
            end else if (csr_error != 8'd0) begin
                error_code <= csr_error;
            end

            if (start_measurement) begin
                done_sticky <= 1'b0;
                cycles <= '0;
                blocks <= '0;
                ddr_reads <= '0;
                ddr_writes <= '0;
                dma_reads <= '0;
                dma_writes <= '0;
            end
            if (busy)
                elapsed <= elapsed + 64'd1;
            if (state == FETCH_WAIT && dma_rx_taken)
                dma_reads <= dma_reads + 32'd1;
            if (state == SEND_WAIT && dma_tx_taken)
                dma_writes <= dma_writes + 32'd1;
            if ((state == SOURCE_WAIT || state == DEST_WAIT) && ddr_write_observed)
                ddr_writes <= ddr_writes + 32'd1;

            case (state)
                IDLE: if (accept_command) begin
                    case (reg_wdata)
                        RETIRE: begin
                            result_valid <= 1'b0;
                            latest_result <= '0;
                            result_metadata <= '0;
                        end
                        LOAD_KEY, DIRECT: begin
                            aes_command_data <= reg_wdata == LOAD_KEY ? key_reg : direct_input;
                            direction <= direction_reg[0];
                            tag <= tag_reg[7:0];
                            command_pending <= 1'b1;
                            state <= reg_wdata == LOAD_KEY ? KEY_ISSUE : DIRECT_ISSUE;
                        end
                        BULK: begin
                            remaining <= block_count[20:0];
                            padded_lines <= block_count[20:2] + {18'b0, |block_count[1:0]};
                            host_read_cursor <= host_source[63:6];
                            host_write_cursor <= host_dest[63:6];
                            source_cursor <= ddr_source[30:6];
                            dest_cursor <= ddr_dest[30:6];
                            direction <= direction_reg[0];
                            tag <= tag_reg[7:0];
                            command_pending <= 1'b1;
                            elapsed <= '0;
                            state <= BULK_ENDS;
                        end
                        default: ;
                    endcase
                end
                KEY_ISSUE: if (aes_key_ready) begin
                    elapsed <= '0;
                    command_pending <= 1'b0;
                    state <= KEY_WAIT;
                end
                KEY_WAIT: if (aes_key_loaded) begin
                    cycles <= elapsed;
                    state <= IDLE;
                end
                DIRECT_ISSUE: if (aes_in_ready) begin
                    elapsed <= '0;
                    command_pending <= 1'b0;
                    state <= DIRECT_WAIT;
                end
                DIRECT_WAIT: if (aes_out_valid) begin
                    latest_result <= aes_out_block;
                    result_metadata <= {aes_out_direction, aes_out_tag};
                    result_valid <= 1'b1;
                    done_sticky <= 1'b1;
                    blocks <= 32'd1;
                    cycles <= elapsed;
                    state <= IDLE;
                end
                BULK_ENDS: begin
                    host_read_end  <= {1'b0, host_read_cursor} + {40'b0, padded_lines};
                    host_write_end <= {1'b0, host_write_cursor} + {40'b0, padded_lines};
                    source_end <= {1'b0, source_cursor} + {7'b0, padded_lines};
                    dest_end   <= {1'b0, dest_cursor} + {7'b0, padded_lines};
                    state <= BULK_RANGE;
                end
                BULK_RANGE: begin
                    command_pending <= 1'b0;
                    if (ranges_ok)
                        state <= FETCH;
                    else begin
                        error_code <= BAD_DESCRIPTOR;
                        state <= IDLE;
                    end
                end
                FETCH: if (dma_line_ready)
                    state <= FETCH_WAIT;
                FETCH_WAIT: if (dma_line_done) begin
                    if (dma_line_error) begin
                        error_code <= DMA_PROTOCOL;
                        cycles <= elapsed + 64'd1;
                        state <= IDLE;
                    end else begin
                        input_line <= dma_line_data;
                        state <= SOURCE;
                    end
                end
                SOURCE: if (ddr_line_ready)
                    state <= SOURCE_WAIT;
                SOURCE_WAIT: if (ddr_line_done) begin
                    input_line <= ddr_line_data;
                    output_line <= '0;
                    lane <= '0;
                    ddr_reads <= ddr_reads + 32'd1;
                    state <= BLOCK_ISSUE;
                end
                BLOCK_ISSUE: if (aes_in_ready)
                    state <= BLOCK_WAIT;
                BLOCK_WAIT: if (aes_out_valid) begin
                    output_line[128*lane +: 128] <= reverse_bytes(aes_out_block);
                    latest_result <= aes_out_block;
                    result_metadata <= {aes_out_direction, aes_out_tag};
                    blocks <= blocks + 32'd1;
                    remaining <= remaining - 21'd1;
                    lane <= lane + 2'd1;
                    tag <= tag + 8'd1;
                    state <= (remaining == 21'd1 || lane == 2'd3) ? DEST : BLOCK_ISSUE;
                end
                DEST: if (ddr_line_ready)
                    state <= DEST_WAIT;
                DEST_WAIT: if (ddr_line_done) begin
                    output_line <= ddr_line_data;
                    ddr_reads <= ddr_reads + 32'd1;
                    state <= SEND;
                end
                SEND: if (dma_line_ready)
                    state <= SEND_WAIT;
                SEND_WAIT: if (dma_line_done) begin
                    if (dma_line_error || remaining == 21'd0) begin
                        // Local PCIe transmission completion does not certify host visibility.
                        error_code <= dma_line_error ? DMA_PROTOCOL : HOST_VISIBILITY_UNQUALIFIED;
                        cycles <= elapsed + 64'd1;
                        state <= IDLE;
                    end else begin
                        host_read_cursor <= host_read_cursor + 58'd1;
                        host_write_cursor <= host_write_cursor + 58'd1;
                        source_cursor <= source_cursor + 25'd1;
                        dest_cursor <= dest_cursor + 25'd1;
                        state <= FETCH;
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        reg_rvalid <= !reset && reg_read;
        reg_rdata <= '0;
        if (!reset && reg_read) begin
            case (reg_addr)
                18'd0:     reg_rdata <= MAGIC;
                18'd1:     reg_rdata <= {ROLE_VERSION, ROLE_ID};
                18'd2:     reg_rdata <= {32'b0, role_status};
                18'd4:     reg_rdata <= block_count;
                18'd5:     reg_rdata <= host_source;
                18'd6:     reg_rdata <= host_dest;
                18'd7:     reg_rdata <= ddr_source;
                18'd8:     reg_rdata <= ddr_dest;
                18'd9:     reg_rdata <= direction_reg;
                18'd10:    reg_rdata <= key_reg[63:0];
                18'd11:    reg_rdata <= key_reg[127:64];
                18'd12:    reg_rdata <= direct_input[63:0];
                18'd13:    reg_rdata <= direct_input[127:64];
                18'd14:    reg_rdata <= tag_reg;
                18'd16:    reg_rdata <= latest_result[63:0];
                18'd17:    reg_rdata <= latest_result[127:64];
                18'd18:    reg_rdata <= {54'b0, result_valid, result_metadata};
                18'd19:    reg_rdata <= {32'b0, blocks};
                18'd20:    reg_rdata <= {ddr_writes, ddr_reads};
                18'd21:    reg_rdata <= {dma_writes, dma_reads};
                18'd22:    reg_rdata <= cycles;
                18'd23:    reg_rdata <= {56'b0, error_code};
                18'd63,
                18'h20000: reg_rdata <= 64'h8926_fc9c_4e62_56d9;
                18'h20001: reg_rdata <= 64'd65536;
                18'h20002: reg_rdata <= 64'd64;
                18'h20003: reg_rdata <= 64'd128;
                default: ;
            endcase
        end
    end
endmodule
