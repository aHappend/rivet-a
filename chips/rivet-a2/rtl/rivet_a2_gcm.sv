`timescale 1ns/1ps

module rivet_a2_aes (
    input wire clk, reset, load_key,
    input wire [127:0] key,
    output logic key_ready,
    input wire start,
    input wire [127:0] block_in,
    output logic done,
    output logic [127:0] block_out
);
    import rivet_a2_pkg::*;

    logic expanding, active, sub_valid;
    logic [3:0] expansion, round;
    logic [7:0] rcon;
    logic [127:0] first_key, previous_key, round_key, x, sub;
    wire [127:0] next_key = aes_next_key(previous_key, rcon);
    wire [127:0] keys [1:10];
    genvar k;
    generate
        for (k = 1; k <= 10; k = k + 1) begin : g_keys
            logic [127:0] saved;
            always_ff @(posedge clk)
                if (reset) saved <= '0;
                else if (expanding && expansion == 4'(k)) saved <= next_key;
            assign keys[k] = saved;
        end
    endgenerate
    wire [127:0] round_result = (round == 10 ? sub : aes_mix(sub)) ^ round_key;

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (reset) begin
            {expanding, active, sub_valid, key_ready} <= '0;
            {first_key, previous_key, round_key, x, sub, block_out} <= '0;
            {expansion, round, rcon} <= '0;
        end else if (load_key) begin
            expanding <= 1'b1;
            key_ready <= 1'b0;
            expansion <= 1;
            rcon <= 1;
            first_key <= key;
            previous_key <= key;
        end else if (expanding) begin
            previous_key <= next_key;
            expansion <= expansion + 1'b1;
            rcon <= aes_xtime(rcon);
            if (expansion == 10) begin
                expanding <= 1'b0;
                key_ready <= 1'b1;
            end
        end else if (active) begin
            sub_valid <= !sub_valid;
            if (!sub_valid) begin
                sub <= aes_sub_shift(x);
                round_key <= keys[round];
            end else if (round == 10) begin
                block_out <= round_result;
                done <= 1'b1;
                active <= 1'b0;
            end else begin
                x <= round_result;
                round <= round + 1'b1;
            end
        end else if (start && key_ready) begin
            x <= block_in ^ first_key;
            round <= 1;
            active <= 1'b1;
        end
    end
endmodule

// SP 800-38D network byte order. Opening emits private blocks to the caller's
// quarantine store; only the final tag decision permits publication.
module rivet_a2_gcm_stream (
    input wire clk, reset,
    input wire start, open,
    output wire ready,
    input wire [127:0] key, received_tag,
    input wire [95:0] iv,
    input wire [17:0] aad_len, data_len,
    input wire in_valid,
    output wire in_ready, in_aad,
    input wire [127:0] in_data,
    output wire out_valid,
    input wire out_ready,
    output logic [127:0] out_data,
    output logic [4:0] out_bytes,
    output wire done,
    output logic [127:0] tag,
    output logic auth_fault
);
    import rivet_a2_pkg::*;
    typedef enum logic [3:0] {
        IDLE, KEY_WAIT, H_START, H_WAIT, J_START, J_WAIT, INPUT_BLOCK,
        CTR_START, CTR_WAIT, HASH, EMIT, LENGTHS, COMPARE, FINISH
    } state_t;
    typedef enum logic [1:0] {HASH_AAD, HASH_DATA, HASH_LENGTHS} hash_kind_t;
    state_t state;
    hash_kind_t hash_kind;
    logic opening;
    logic [95:0] iv_q;
    logic [31:0] counter;
    length_t aad_left, data_left, total_aad, total_data;
    logic [127:0] h, s, tag_mask, expected, block_q;
    logic [127:0] hash_x, hash_z;
    logic [127:0] hash_v;
    logic [2:0] hash_cycle;
    wire [15:0] products [0:127];
    wire [127:0] z_next;

    function automatic logic [127:0] gf_shift(input logic [127:0] value, input int count);
        logic [127:0] shifted;
        shifted = value;
        for (int n = 0; n < count; n++)
            shifted = (shifted >> 1) ^ (128'he1000000000000000000000000000000 & {128{shifted[0]}});
        return shifted;
    endfunction

    genvar i, b;
    generate
        for (i = 0; i < 16; i = i + 1) begin : g_gf_steps
            wire [127:0] term = gf_shift(hash_v, i) & {128{hash_x[127-i]}};
            for (b = 0; b < 128; b = b + 1) begin : g_gf_bits
                assign products[b][i] = term[b];
            end
        end
        for (b = 0; b < 128; b = b + 1) begin : g_gf_reduce
            assign z_next[b] = hash_z[b] ^ (^products[b]);
        end
    endgenerate

    wire key_ready, aes_done;
    wire [127:0] aes_out;
    wire [127:0] aes_in = state == H_START ? 128'b0 :
                         {iv_q, state == J_START ? 32'd1 : counter};
    wire aes_start = state == H_START || state == J_START || state == CTR_START;
    rivet_a2_aes aes (.clk(clk), .reset(reset), .load_key(start && ready), .key(key),
        .key_ready(key_ready), .start(aes_start), .block_in(aes_in),
        .done(aes_done), .block_out(aes_out));

    assign ready = state == IDLE && !reset;
    assign in_aad = aad_left != 0;
    assign in_ready = state == INPUT_BLOCK && !reset;
    assign out_valid = state == EMIT && !reset;
    assign done = state == FINISH && !reset;
    wire [4:0] input_bytes = in_aad ? (aad_left >= 16 ? 5'd16 : aad_left[4:0]) :
                                                    (data_left >= 16 ? 5'd16 : data_left[4:0]);
    wire [127:0] input_block = mask128_be(in_data, input_bytes);
    wire [127:0] crypt_block = mask128_be(block_q ^ aes_out, out_bytes);

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            {opening, iv_q, counter, aad_left, data_left, total_aad, total_data} <= '0;
            {h, s, tag_mask, expected, block_q, out_data, out_bytes, tag, auth_fault} <= '0;
            {hash_x, hash_z, hash_v, hash_cycle} <= '0;
            hash_kind <= HASH_AAD;
        end else begin
            case (state)
                IDLE: if (start) begin
                    opening <= open;
                    iv_q <= iv;
                    counter <= 2;
                    aad_left <= aad_len;
                    data_left <= data_len;
                    total_aad <= aad_len;
                    total_data <= data_len;
                    expected <= received_tag;
                    s <= 0;
                    auth_fault <= 0;
                    tag <= 0;
                    state <= KEY_WAIT;
                end
                KEY_WAIT: if (key_ready) state <= H_START;
                H_START: state <= H_WAIT;
                H_WAIT: if (aes_done) begin
                    h <= aes_out;
                    state <= J_START;
                end
                J_START: state <= J_WAIT;
                J_WAIT: if (aes_done) begin
                    tag_mask <= aes_out;
                    state <= aad_left != 0 || data_left != 0 ? INPUT_BLOCK : LENGTHS;
                end
                INPUT_BLOCK: if (in_valid) begin
                    if (in_aad) begin
                        aad_left <= aad_left - length_t'(input_bytes);
                        state <= HASH;
                    end else begin
                        block_q <= input_block;
                        out_bytes <= input_bytes;
                        data_left <= data_left - length_t'(input_bytes);
                        state <= CTR_START;
                    end
                end
                CTR_START: begin
                    state <= CTR_WAIT;
                    counter <= counter + 1'b1;
                end
                CTR_WAIT: if (aes_done) begin
                    out_data <= crypt_block;
                    state <= HASH;
                end
                HASH: begin
                    hash_x <= {hash_x[111:0], 16'b0};
                    hash_v <= gf_shift(hash_v, 16);
                    hash_z <= z_next;
                    hash_cycle <= hash_cycle + 1'b1;
                    if (hash_cycle == 7) begin
                        s <= z_next;
                        case (hash_kind)
                            HASH_AAD: state <= aad_left != 0 || data_left != 0 ? INPUT_BLOCK : LENGTHS;
                            HASH_DATA: state <= EMIT;
                            default: state <= COMPARE;
                        endcase
                    end
                end
                EMIT: if (out_ready) state <= data_left != 0 ? INPUT_BLOCK : LENGTHS;
                LENGTHS: state <= HASH;
                COMPARE: begin
                    auth_fault <= opening && (|(s ^ tag_mask ^ expected));
                    tag <= opening ? 128'b0 : s ^ tag_mask;
                    state <= FINISH;
                end
                FINISH: state <= IDLE;
                default: state <= IDLE;
            endcase

            if (state == INPUT_BLOCK && in_valid && in_aad) begin
                hash_x <= s ^ input_block;
                hash_kind <= HASH_AAD;
                hash_v <= h;
                hash_z <= 0;
                hash_cycle <= 0;
            end else if (state == CTR_WAIT && aes_done) begin
                hash_x <= s ^ (opening ? block_q : crypt_block);
                hash_kind <= HASH_DATA;
                hash_v <= h;
                hash_z <= 0;
                hash_cycle <= 0;
            end else if (state == LENGTHS) begin
                hash_x <= s ^ {43'b0, total_aad, 3'b0, 43'b0, total_data, 3'b0};
                hash_kind <= HASH_LENGTHS;
                hash_v <= h;
                hash_z <= 0;
                hash_cycle <= 0;
            end
        end
    end
endmodule

// Standalone one-AAD-block / one-payload-block port for primitive consumers.
module rivet_a2_gcm (
    input wire clk, reset,
    input wire in_valid,
    output wire in_ready,
    input wire open,
    input wire [127:0] key, aad, data, received_tag,
    input wire [95:0] iv,
    input wire [4:0] aad_len, data_len,
    output logic out_valid,
    input wire out_ready,
    output logic [127:0] out_data, tag,
    output logic [4:0] data_length,
    output logic auth_fault
);
    logic active;
    logic [127:0] aad_q, data_q, private_data;
    logic [4:0] private_length;
    wire ready, feed, aad_phase, put, done, fault;
    wire [127:0] result_data, result_tag;
    wire [4:0] result_bytes;
    assign in_ready = ready && !active && !out_valid;
    wire start = in_ready && in_valid;
    rivet_a2_gcm_stream core (.clk(clk), .reset(reset), .start(start), .open(open),
        .ready(ready), .key(key), .iv(iv), .received_tag(received_tag),
        .aad_len({13'b0, aad_len}), .data_len({13'b0, data_len}),
        .in_valid(active && feed), .in_ready(feed), .in_aad(aad_phase),
        .in_data(aad_phase ? aad_q : data_q), .out_valid(put), .out_ready(1'b1),
        .out_data(result_data), .out_bytes(result_bytes), .done(done), .tag(result_tag),
        .auth_fault(fault));

    always_ff @(posedge clk) begin
        if (reset) begin
            {active, out_valid, aad_q, data_q, private_data, private_length} <= '0;
            {out_data, tag, data_length, auth_fault} <= '0;
        end else begin
            if (out_valid && out_ready)
                out_valid <= 1'b0;
            if (start) begin
                active <= 1'b1;
                aad_q <= aad;
                data_q <= data;
                private_data <= 0;
                private_length <= 0;
            end
            if (put) begin
                private_data <= result_data;
                private_length <= result_bytes;
            end
            if (done) begin
                active <= 1'b0;
                out_valid <= 1'b1;
                auth_fault <= fault;
                tag <= result_tag;
                out_data <= fault ? 128'b0 : private_data;
                data_length <= fault ? 5'b0 : private_length;
            end
        end
    end
endmodule
