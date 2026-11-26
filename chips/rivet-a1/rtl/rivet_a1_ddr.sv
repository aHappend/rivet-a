`timescale 1ns/1ps

module rivet_a1_ddr (
    input  wire         clk, ddr_clk, ddr_reset,
    input  wire         request_valid,
    output wire         request_ready,
    input  wire [24:0]  request_line,
    input  wire [511:0] request_data,
    output logic        response_valid,
    output logic [511:0] response_capture /* synthesis preserve */,
    output wire         online, command_ready, write_observed,
    input  wire         amm_ready, amm_readdatavalid,
    input  wire [511:0] amm_readdata,
    output wire         amm_read, amm_write,
    output wire [25:0]  amm_address,
    output wire [511:0] amm_writedata,
    output wire [6:0]   amm_burstcount,
    output wire [63:0]  amm_byteenable
);
    // Only the DDR interface reset may discard a native transaction. A Role
    // cancellation leaves this bridge running and drops its eventual response.
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [2:0] role_release = '1, native_release = '1;
    always_ff @(posedge clk or posedge ddr_reset)
        if (ddr_reset) role_release <= '1;
        else           role_release <= {role_release[1:0], 1'b0};
    always_ff @(posedge ddr_clk or posedge ddr_reset)
        if (ddr_reset) native_release <= '1;
        else           native_release <= {native_release[1:0], 1'b0};
    wire role_hold = role_release[2];
    wire native_hold = native_release[2];

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic request_meta, request_sync, response_meta, response_sync,
          write_meta, write_sync, online_meta, online_sync, ready_meta, ready_sync
          /* synthesis preserve dont_replicate */;
    logic request_epoch, response_epoch, write_epoch, pending, write_reported;
    logic [536:0] request_hold /* synthesis preserve */;
    logic [536:0] request_capture /* synthesis preserve */;
    logic [511:0] response_hold /* synthesis preserve */;

    assign online = !role_hold && online_sync;
    assign command_ready = online && ready_sync;
    assign request_ready = online && !pending && write_sync == request_epoch;
    assign write_observed = online && pending && !write_reported &&
                            (write_sync == request_epoch || response_sync == request_epoch);

    always_ff @(posedge clk) begin
        if (role_hold) begin
            response_meta <= 1'b0;
            response_sync <= 1'b0;
            write_meta <= 1'b0;
            write_sync <= 1'b0;
            online_meta <= 1'b0;
            online_sync <= 1'b0;
            ready_meta <= 1'b0;
            ready_sync <= 1'b0;
            request_epoch <= 1'b0;
            pending <= 1'b0;
            write_reported <= 1'b0;
            response_valid <= 1'b0;
        end else begin
            response_meta <= response_epoch;
            response_sync <= response_meta;
            write_meta <= write_epoch;
            write_sync <= write_meta;
            online_meta <= !native_hold;
            online_sync <= online_meta;
            ready_meta <= amm_ready;
            ready_sync <= ready_meta;
            response_valid <= pending && response_sync == request_epoch;
            if (request_valid && request_ready) begin
                request_epoch <= !request_epoch;
                pending <= 1'b1;
                write_reported <= 1'b0;
            end else begin
                if (write_observed)
                    write_reported <= 1'b1;
                if (pending && response_sync == request_epoch)
                    pending <= 1'b0;
            end
        end
    end
    always_ff @(posedge clk) begin
        if (request_valid && request_ready)
            request_hold <= {request_line, request_data};
        if (!role_hold && pending && response_sync == request_epoch)
            response_capture <= response_hold;
    end

    typedef enum logic [1:0] {IDLE, WRITE_LINE, READ_LINE, READ_DATA} native_state_t;
    native_state_t state;
    wire start = !native_hold && state == IDLE && request_sync != response_epoch;
    wire read_return = amm_readdatavalid && (state == READ_DATA || (amm_read && amm_ready));
    assign amm_write = !native_hold && state == WRITE_LINE;
    assign amm_read = !native_hold && state == READ_LINE;
    assign amm_address = {1'b0, request_capture[536:512]};
    assign amm_writedata = request_capture[511:0];
    assign amm_burstcount = 7'd1;
    assign amm_byteenable = '1;

    always_ff @(posedge ddr_clk) begin
        if (native_hold) begin
            request_meta <= 1'b0;
            request_sync <= 1'b0;
            response_epoch <= 1'b0;
            write_epoch <= 1'b0;
            state <= IDLE;
        end else begin
            request_meta <= request_epoch;
            request_sync <= request_meta;
            if (read_return) begin
                response_epoch <= request_sync;
                state <= IDLE;
            end else begin
                case (state)
                    IDLE:       if (start) state <= WRITE_LINE;
                    WRITE_LINE: if (amm_ready) begin
                        write_epoch <= request_sync;
                        state <= READ_LINE;
                    end
                    READ_LINE:  if (amm_ready) state <= READ_DATA;
                    default:    state <= READ_DATA;
                endcase
            end
        end
    end
    always_ff @(posedge ddr_clk) begin
        if (start)
            request_capture <= request_hold;
        if (!native_hold && read_return)
            response_hold <= amm_readdata;
    end
endmodule
