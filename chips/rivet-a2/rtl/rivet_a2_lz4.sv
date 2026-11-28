`timescale 1ns/1ps

module rivet_a2_lz4_window (
    input wire clk, reset, want,
    input wire [17:0] byte_address,
    input wire [3:0] bytes,
    output logic read_en,
    output logic [11:0] read_address,
    input wire [511:0] read_data,
    output wire ready,
    output wire [63:0] word_out
);
    logic [1:0] valid;
    // Two register lines expose the current line and adjacent head together.
    logic [10:0] even_tag, odd_tag;
    logic [511:0] even_line, odd_line;
    logic pending;
    logic [11:0] requested;
    wire [11:0] line = byte_address[17:6];
    wire [11:0] next_line = line + 1'b1;
    wire odd = line[0];
    wire other_needed = {1'b0, byte_address[5:0]} + {3'b0, bytes} > 7'd64;
    wire hit = odd ? valid[1] && odd_tag == line[11:1] :
                     valid[0] && even_tag == line[11:1];
    wire other_hit = odd ? valid[0] && even_tag == next_line[11:1] :
                           valid[1] && odd_tag == next_line[11:1];
    assign ready = hit && (!other_needed || other_hit);

    always_comb begin
        read_en = want && !pending && !ready;
        read_address = hit ? next_line : line;
    end

    wire [2:0] lane = byte_address[5:3];
    wire [2:0] next_lane = lane + 1'b1;
    wire [511:0] current = odd ? odd_line : even_line;
    wire [63:0] adjacent_head = odd ? even_line[63:0] : odd_line[63:0];
    wire [63:0] low_word = current[64*lane +: 64];
    wire [63:0] high_word = lane == 7 ? adjacent_head : current[64*next_lane +: 64];
    assign word_out = 64'({high_word, low_word} >> {byte_address[2:0], 3'b0});

    always_ff @(posedge clk) begin
        if (reset) begin
            valid <= '0;
            pending <= 0;
        end else begin
            pending <= read_en;
            if (read_en)
                requested <= read_address;
            if (pending) begin
                valid[requested[0]] <= 1'b1;
                if (requested[0])
                    {odd_tag, odd_line} <= {requested[11:1], read_data};
                else
                    {even_tag, even_line} <= {requested[11:1], read_data};
            end
        end
    end
endmodule

module rivet_a2_lz4 (
    input wire clk, reset, start, decode,
    input wire [17:0] plain_length, input_length,
    output wire read_a, read_b,
    output wire [11:0] addr_a, addr_b,
    input wire [511:0] data_a, data_b,
    output wire put,
    output wire [11:0] put_address,
    output logic [511:0] put_data,
    output wire done,
    output logic raw, fault,
    output wire [17:0] output_length
);
    import rivet_a2_pkg::*;

    typedef enum logic [4:0] {
        IDLE, C_CLEAR, C_PROBE, C_PRODUCT, C_HASH, C_LOOK, C_REPLACE, C_CANDIDATE,
        C_PREFIX, C_EXTEND, C_EXTEND_Q,
        C_SEQUENCE, C_TOKEN, C_LIT_EXT, C_LITERALS, C_OFFSET, C_MATCH_EXT, C_RESUME,
        D_TOKEN, D_LIT_EXT, D_LIT_CHECK, D_LITERALS, D_AFTER_LIT, D_OFFSET,
        D_MATCH_EXT, D_MATCH_CHECK, D_MATCH_READ, D_MATCH_COPY, FLUSH, FINISH
    } state_t;
    state_t state;
    logic decoding, final_seq, had_match;
    length_t plain_n, input_n, pos, prior, anchor, match_len, lit_len, lit_ptr, left;
    length_t written, last_match_pos;
    logic [15:0] offset;

    wire [LEN_W:0] previous_entry;
    (* preserve, altera_attribute = "-name ADV_NETLIST_OPT_ALLOWED NEVER_ALLOW" *)
    logic [LEN_W:0] candidate_entry;
    logic [11:0] slot;
    logic [31:0] hash_prefix;
    logic [15:0] product_carry;
    logic [15:0] product_hi_a, product_hi_b;
    wire [11:0] product_slot = 12'((product_carry + product_hi_a + product_hi_b) >> 4);
    rivet_a2_ram #(.DEPTH(4096), .DATA_W(LEN_W+1)) positions (
        .clk(clk), .wr(state == C_CLEAR || state == C_REPLACE), .rd(state == C_LOOK),
        .wa(slot), .ra(slot), .d(state == C_CLEAR ? '0 : {1'b1, pos}), .q(previous_entry));
    // Capture the old RAM result on the edge that replaces its slot.
    always_ff @(posedge clk) begin
        if (state == C_REPLACE) candidate_entry <= previous_entry;
    end

    length_t window_a, window_b;
    logic [3:0] size_a, size_b;
    wire hit_a, hit_b;
    wire [63:0] word_a, word_b;
    wire [LEN_W-1:0] extend_left = (plain_n - length_t'(5)) - (pos + match_len);

    function automatic logic [3:0] up_to_eight(input length_t n);
        return n >= 8 ? 4'd8 : n[3:0];
    endfunction

    always_comb begin
        window_a = pos;
        window_b = prior;
        size_a = 0;
        size_b = 0;
        case (state)
            C_PROBE: if (plain_n - pos >= 12) size_a = 4;
            C_PREFIX: begin size_a = 4; size_b = 4; end
            C_EXTEND: begin
                window_a = pos + match_len;
                window_b = prior + match_len;
                size_a = up_to_eight(extend_left);
                size_b = size_a;
            end
            C_LITERALS: begin window_a = lit_ptr; size_a = up_to_eight(left); end
            D_TOKEN, D_LIT_EXT, D_MATCH_EXT: if (pos < input_n) size_a = 1;
            D_LITERALS: size_a = up_to_eight(left);
            D_OFFSET: if (input_n - pos >= 2) size_a = 2;
            default: begin end
        endcase
    end

    rivet_a2_lz4_window a (.clk(clk), .reset(reset || start), .want(size_a != 0),
        .byte_address(window_a), .bytes(size_a), .read_en(read_a), .read_address(addr_a),
        .read_data(data_a), .ready(hit_a), .word_out(word_a));
    rivet_a2_lz4_window b (.clk(clk), .reset(reset || start), .want(size_b != 0),
        .byte_address(window_b), .bytes(size_b), .read_en(read_b), .read_address(addr_b),
        .read_data(data_b), .ready(hit_b), .word_out(word_b));

    wire [7:0] bytes_equal;
    logic [63:0] extend_a, extend_b;
    logic [3:0] extend_size;
    genvar e;
    generate
        for (e = 0; e < 8; e = e + 1) begin : g_compare
            assign bytes_equal[e] = extend_a[8*e +: 8] == extend_b[8*e +: 8];
        end
    endgenerate
    function automatic logic [3:0] prefix_size(input logic [7:0] equal_bytes, input logic [3:0] limit);
        logic [3:0] n;
        casez (equal_bytes)
            8'b???????0: n = 0;
            8'b??????01: n = 1;
            8'b?????011: n = 2;
            8'b????0111: n = 3;
            8'b???01111: n = 4;
            8'b??011111: n = 5;
            8'b?0111111: n = 6;
            8'b01111111: n = 7;
            default: n = 8;
        endcase
        return n > limit ? limit : n;
    endfunction
    wire [3:0] prefix = prefix_size(bytes_equal, extend_size);

    wire [15:0] history_read = written[15:0] - offset;
    logic [2:0] history_lane;
    logic [3:0] history_count;
    wire [63:0] history_data, history_word;
    logic [63:0] emit_word;
    logic [3:0] emit_n;
    wire [LEN_W:0] next_written = {1'b0, written} + {{LEN_W-3{1'b0}}, emit_n};
    wire expands = !decoding && next_written >= {1'b0, plain_n};
    wire emit = emit_n != 0 && !expands;
    genvar bank;
    generate
        for (bank = 0; bank < 8; bank = bank + 1) begin : g_history
            localparam logic [2:0] BANK = 3'(bank);
            wire [2:0] wr_lane = BANK - written[2:0];
            wire [12:0] wr_row, rd_row;
            if (bank == 7) begin : g_no_row_carry
                assign wr_row = written[15:3];
                assign rd_row = history_read[15:3];
            end else begin : g_row_carry
                assign wr_row = written[15:3] + {12'b0, BANK < written[2:0]};
                assign rd_row = history_read[15:3] + {12'b0, BANK < history_read[2:0]};
            end
            wire [2:0] rd_lane = BANK + history_lane;
            rivet_a2_ram #(.DEPTH(8192), .DATA_W(8)) memory (
                .clk(clk), .wr(emit && decoding && {1'b0, wr_lane} < emit_n),
                .rd(state == D_MATCH_READ), .wa(wr_row), .ra(rd_row),
                .d(emit_word[8*wr_lane +: 8]), .q(history_data[8*bank +: 8]));
            assign history_word[8*bank +: 8] = history_data[8*rd_lane +: 8];
        end
    endgenerate

    wire [3:0] lit_nibble = lit_len >= 15 ? 4'hf : lit_len[3:0];
    wire [3:0] match_nibble = final_seq ? 4'b0 :
                              match_len >= 19 ? 4'hf : 4'(match_len - length_t'(4));
    always_comb begin
        emit_n = 0;
        emit_word = 0;
        case (state)
            C_TOKEN: begin emit_n = 1; emit_word[7:0] = {lit_nibble, match_nibble}; end
            C_LIT_EXT, C_MATCH_EXT: begin
                emit_n = 1;
                emit_word[7:0] = left >= 255 ? 8'hff : left[7:0];
            end
            C_LITERALS, D_LITERALS: if (hit_a) begin
                emit_n = size_a;
                emit_word = word_a;
            end
            C_OFFSET: begin emit_n = 2; emit_word[15:0] = offset; end
            D_MATCH_COPY: begin emit_n = history_count; emit_word = history_word; end
            default: begin end
        endcase
    end

    logic [511:0] pack_q;
    logic [63:0] masked_word;
    wire [127:0] shifted = {64'b0, masked_word} << {written[2:0], 3'b0};
    wire [2:0] out_lane = written[5:3];
    wire [2:0] following_lane = out_lane + 1'b1;
    wire cross_lane = {1'b0, written[2:0]} + emit_n >= 8;
    wire full_line = {1'b0, written[5:0]} + {3'b0, emit_n} >= 64;
    always_comb begin
        for (int j = 0; j < 8; j++)
            masked_word[8*j +: 8] = j < emit_n ? emit_word[8*j +: 8] : 8'b0;
        put_data = pack_q;
        if (emit) begin
            put_data[64*out_lane +: 64] = pack_q[64*out_lane +: 64] | shifted[63:0];
            if (cross_lane && !full_line)
                put_data[64*following_lane +: 64] = shifted[127:64];
        end
    end
    assign put = !reset && ((emit && full_line) || (state == FLUSH && written[5:0] != 0));
    assign put_address = written[17:6];
    assign output_length = raw ? plain_n : written;
    assign done = state == FINISH && !reset;

    wire [LEN_W-1:0] distance = pos - candidate_entry[LEN_W-1:0];
    wire [LEN_W:0] extended_left = {1'b0, left} + {{LEN_W-7{1'b0}}, word_a[7:0]};
    wire [LEN_W-1:0] output_left = plain_n - written;
    wire [LEN_W-1:0] input_left = input_n - pos;

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            raw <= 0;
            fault <= 0;
        end else if (state == IDLE && start) begin
            decoding <= decode;
            plain_n <= plain_length;
            input_n <= input_length;
            {pos, anchor, written, slot, pack_q, had_match, last_match_pos} <= '0;
            final_seq <= 0;
            raw <= !decode && plain_length < 12;
            fault <= 0;
            state <= decode ? D_TOKEN : plain_length < 12 ? FINISH : C_CLEAR;
        end else if (emit_n != 0 && expands) begin
            raw <= 1'b1;
            state <= FINISH;
        end else begin
            if (emit) begin
                written <= length_t'(next_written);
                pack_q <= full_line ? {448'b0, shifted[127:64]} : put_data;
            end
            case (state)
                IDLE: begin end
                C_CLEAR: begin
                    slot <= slot + 1'b1;
                    if (&slot) state <= C_PROBE;
                end
                C_PROBE: if (plain_n - pos < 12) begin
                    final_seq <= 1'b1;
                    state <= C_SEQUENCE;
                end else if (hit_a) begin
                    hash_prefix <= word_a[31:0];
                    state <= C_PRODUCT;
                end
                C_PRODUCT: begin
                    product_carry <= 16'((32'(hash_prefix[15:0]) * 32'h79b1) >> 16);
                    product_hi_a <= hash_prefix[31:16] * 16'h79b1;
                    product_hi_b <= hash_prefix[15:0] * 16'h9e37;
                    state <= C_HASH;
                end
                C_HASH: begin
                    slot <= product_slot;
                    state <= C_LOOK;
                end
                C_LOOK: state <= C_REPLACE;
                C_REPLACE: state <= C_CANDIDATE;
                C_CANDIDATE: if (candidate_entry[LEN_W] && distance != 0 && distance <= 65535) begin
                    prior <= candidate_entry[LEN_W-1:0];
                    offset <= distance[15:0];
                    state <= C_PREFIX;
                end else begin
                    pos <= pos + 1'b1;
                    state <= C_PROBE;
                end
                C_PREFIX: if (hit_a && hit_b) begin
                    if (word_a[31:0] == word_b[31:0]) begin
                        match_len <= 4;
                        state <= C_EXTEND;
                    end else begin
                        pos <= pos + 1'b1;
                        state <= C_PROBE;
                    end
                end
                C_EXTEND: if (extend_left == 0) state <= C_SEQUENCE;
                else if (hit_a && hit_b) begin
                    extend_a <= word_a;
                    extend_b <= word_b;
                    extend_size <= size_a;
                    state <= C_EXTEND_Q;
                end
                C_EXTEND_Q: begin
                    match_len <= match_len + length_t'(prefix);
                    state <= prefix != extend_size || extend_left <= 8 ? C_SEQUENCE : C_EXTEND;
                end
                C_SEQUENCE: begin
                    lit_len <= (final_seq ? plain_n : pos) - anchor;
                    lit_ptr <= anchor;
                    state <= C_TOKEN;
                end
                C_TOKEN: begin
                    left <= lit_len >= 15 ? lit_len - length_t'(15) : lit_len;
                    state <= lit_len >= 15 ? C_LIT_EXT : C_LITERALS;
                end
                C_LIT_EXT: if (left >= 255) left <= left - length_t'(255);
                else begin
                    left <= lit_len;
                    state <= C_LITERALS;
                end
                C_LITERALS: if (left == 0) state <= final_seq ? FLUSH : C_OFFSET;
                else if (emit) begin
                    lit_ptr <= lit_ptr + length_t'(emit_n);
                    left <= left - length_t'(emit_n);
                end
                C_OFFSET: begin
                    left <= match_len - length_t'(19);
                    state <= match_len >= 19 ? C_MATCH_EXT : C_RESUME;
                end
                C_MATCH_EXT: if (left >= 255) left <= left - length_t'(255);
                else state <= C_RESUME;
                C_RESUME: begin
                    pos <= pos + match_len;
                    anchor <= pos + match_len;
                    state <= C_PROBE;
                end
                D_TOKEN: if (pos == input_n) begin fault <= 1; state <= FINISH; end
                else if (hit_a) begin
                    pos <= pos + 1'b1;
                    left <= length_t'(word_a[7:4]);
                    match_len <= length_t'(word_a[3:0]) + length_t'(4);
                    state <= word_a[7:4] == 15 ? D_LIT_EXT : D_LIT_CHECK;
                end
                D_LIT_EXT, D_MATCH_EXT: if (pos == input_n) begin fault <= 1; state <= FINISH; end
                else if (hit_a) begin
                    pos <= pos + 1'b1;
                    if (extended_left > {1'b0, output_left}) begin fault <= 1; state <= FINISH; end
                    else begin
                        left <= length_t'(extended_left);
                        if (word_a[7:0] != 255)
                            state <= state == D_LIT_EXT ? D_LIT_CHECK : D_MATCH_CHECK;
                    end
                end
                D_LIT_CHECK: if (left > input_left || left > output_left) begin
                    fault <= 1;
                    state <= FINISH;
                end else begin
                    lit_len <= left;
                    state <= D_LITERALS;
                end
                D_LITERALS: if (left == 0) state <= D_AFTER_LIT;
                else if (emit) begin
                    pos <= pos + length_t'(emit_n);
                    left <= left - length_t'(emit_n);
                end
                D_AFTER_LIT: if (pos != input_n) state <= D_OFFSET;
                else if (written != plain_n ||
                         (had_match && (lit_len < 5 || plain_n - last_match_pos < 12))) begin
                    fault <= 1;
                    state <= FINISH;
                end else state <= FLUSH;
                D_OFFSET: if (input_left < 2) begin fault <= 1; state <= FINISH; end
                else if (hit_a) begin
                    offset <= word_a[15:0];
                    pos <= pos + length_t'(2);
                    left <= match_len;
                    last_match_pos <= written;
                    had_match <= 1'b1;
                    if (word_a[15:0] == 0 || length_t'(word_a[15:0]) > written) begin
                        fault <= 1;
                        state <= FINISH;
                    end else state <= match_len == 19 ? D_MATCH_EXT : D_MATCH_CHECK;
                end
                D_MATCH_CHECK: if (left > output_left) begin fault <= 1; state <= FINISH; end
                else state <= D_MATCH_READ;
                D_MATCH_READ: begin
                    history_lane <= history_read[2:0];
                    history_count <= up_to_eight(left < length_t'(offset) ? left : length_t'(offset));
                    state <= D_MATCH_COPY;
                end
                D_MATCH_COPY: begin
                    left <= left - length_t'(emit_n);
                    state <= left == length_t'(emit_n) ? D_TOKEN : D_MATCH_READ;
                end
                FLUSH: state <= FINISH;
                FINISH: state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end
endmodule
