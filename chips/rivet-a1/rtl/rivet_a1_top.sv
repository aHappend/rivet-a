`timescale 1ns/1ps

module rivet_a1_top (
    input  logic         clk,
    input  logic         rst_n,
    input  logic         key_valid,
    output logic         key_ready,
    input  logic [127:0] key_in,
    output logic         key_loaded,
    input  logic         in_valid,
    output logic         in_ready,
    input  logic         in_enc_dec,
    input  logic [127:0] in_block,
    input  logic [7:0]   in_tag_id,
    output logic         out_valid,
    input  logic         out_ready,
    output logic [127:0] out_block,
    output logic [7:0]   out_tag_id,
    output logic         out_enc_dec,
    output logic         busy,
    output logic         err_unloaded_key
);
    import rivet_a1_pkg::*;

    logic expanding, active;
    logic [3:0] expand_round, block_round;
    logic [7:0] rcon, tag;
    logic direction, final_round;
    logic [127:0] previous_key, initial_key, final_key, round_key, block_state;
    logic [127:0] forward_keys [1:10];
    logic [127:0] inverse_keys [1:10];
    wire [127:0] expanded = next_round_key(previous_key, rcon);
    wire load = key_valid && key_ready;
    wire start = in_valid && in_ready;

    assign busy = rst_n && (expanding || active || out_valid);
    assign key_ready = rst_n && !busy;
    assign in_ready = rst_n && key_loaded && !busy && !key_valid;
    assign err_unloaded_key = 1'b0;

    wire [127:0] substituted, shifted;
    genvar c, r;
    generate
        for (c = 0; c < 4; c = c + 1) begin : g_column
            for (r = 0; r < 4; r = r + 1) begin : g_row
                localparam int BYTE = 4*c+r;
                localparam int FORWARD = 4*((c+r)%4)+r;
                localparam int INVERSE = 4*((c+4-r)%4)+r;
                // ShiftRows and SubBytes commute. The byte table sees the unshifted state.
                assign substituted[127-8*BYTE -: 8] = sub_byte(block_state[127-8*BYTE -: 8], direction);
                assign shifted[127-8*BYTE -: 8] = direction ? substituted[127-8*INVERSE -: 8]
                                                           : substituted[127-8*FORWARD -: 8];
            end
        end
    endgenerate
    wire [127:0] mixed = mix_columns(shifted, direction);
    wire [127:0] next_state = (final_round ? shifted : mixed) ^ round_key;

    // Both caches are completely overwritten before key_loaded allows any access.
    // Key selection runs one round ahead of the S-box/MixColumns datapath.
    always_ff @(posedge clk) begin
        if (load) begin
            initial_key <= key_in;
            previous_key <= key_in;
            inverse_keys[10] <= key_in;
        end else if (expanding) begin
            previous_key <= expanded;
            forward_keys[expand_round] <= expanded;
            if (expand_round != 4'd1)
                inverse_keys[4'd11 - expand_round] <= mix_columns(previous_key, 1'b1);
            if (expand_round == 4'd10)
                final_key <= expanded;
        end
        if (start)
            round_key <= in_enc_dec ? inverse_keys[1] : forward_keys[1];
        else if (active && !final_round)
            round_key <= direction ? inverse_keys[block_round + 4'd1] : forward_keys[block_round + 4'd1];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            expanding <= 1'b0;
            expand_round <= 4'd0;
            rcon <= 8'd0;
            key_loaded <= 1'b0;
            active <= 1'b0;
            block_round <= 4'd0;
            final_round <= 1'b0;
            block_state <= '0;
            tag <= '0;
            direction <= 1'b0;
            out_valid <= 1'b0;
            out_block <= '0;
            out_tag_id <= '0;
            out_enc_dec <= 1'b0;
        end else begin
            if (load) begin
                expanding <= 1'b1;
                expand_round <= 4'd1;
                rcon <= 8'h01;
                key_loaded <= 1'b0;
            end else if (expanding) begin
                expand_round <= expand_round + 4'd1;
                rcon <= xtime(rcon);
                if (expand_round == 4'd10) begin
                    expanding <= 1'b0;
                    key_loaded <= 1'b1;
                end
            end

            if (out_valid && out_ready)
                out_valid <= 1'b0;
            if (active) begin
                block_state <= next_state;
                if (final_round) begin
                    active <= 1'b0;
                    out_valid <= 1'b1;
                    out_block <= next_state;
                    out_tag_id <= tag;
                    out_enc_dec <= direction;
                end else begin
                    block_round <= block_round + 4'd1;
                    final_round <= block_round == 4'd9;
                end
            end else if (start) begin
                block_state <= in_block ^ (in_enc_dec ? final_key : initial_key);
                direction <= in_enc_dec;
                tag <= in_tag_id;
                block_round <= 4'd1;
                final_round <= 1'b0;
                active <= 1'b1;
            end
        end
    end
endmodule
