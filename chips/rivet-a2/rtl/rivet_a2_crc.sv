`timescale 1ns/1ps

module rivet_a2_crc (
    input wire clk, reset, start,
    input wire in_valid,
    output wire in_ready,
    input wire [511:0] in_data,
    input wire [6:0] in_bytes,
    input wire in_last,
    output logic done,
    output logic [31:0] crc
);
    import rivet_a2_pkg::*;

    // Two entries decouple Avalon response handling from the linear CRC pipeline.
    logic [519:0] skid [0:1];
    logic head, tail, active, last_seen;
    logic [1:0] used;
    wire consume = used != 0;
    wire take = in_ready && in_valid;
    assign in_ready = active && !last_seen && (used != 2 || consume);

    always_ff @(posedge clk) begin
        if (take)
            skid[tail] <= {in_last, in_bytes, in_data};
    end

    wire [511:0] skid_data = skid[head][511:0];
    wire [6:0] skid_bytes = skid[head][518:512];
    wire skid_last = skid[head][519];
    logic [511:0] masked;
    logic v0, v1, v2, last0, last1, last2;
    logic [6:0] pad0, pad1, pad2, undo_pad;
    logic [31:0] groups [0:7];
    logic [31:0] contribution, rem_q, undo_q;
    logic [31:0] half_lo, half_hi;
    logic [2:0] undo_step;
    logic undo_active;

    // Generate each transform once, sharing each polynomial step across all output bits.
    function automatic logic [2047:0] group_masks(input int group_index);
        logic [31:0] basis;
        basis = crc_zero(32'h1, 512 - group_index*64 - 63);
        for (int i = 63; i >= 0; i--) begin
            for (int b = 0; b < 32; b++)
                group_masks[64*b + i] = basis[b];
            basis = crc_zero(basis, 1);
        end
    endfunction

    function automatic logic [1023:0] state_masks(input int bytes, input bit inverse);
        logic [31:0] basis;
        // A forward step shifts a unit vector down; an inverse step shifts it up.
        basis = inverse ? crc_unzero(32'h1, 8*bytes) : crc_zero(32'h80000000, 8*bytes);
        for (int i = 0; i < 32; i++) begin
            for (int b = 0; b < 32; b++)
                state_masks[32*b + (inverse ? i : 31-i)] = basis[b];
            basis = inverse ? crc_unzero(basis, 1) : crc_zero(basis, 1);
        end
    endfunction

    localparam logic [1023:0] ADVANCE = state_masks(64, 1'b0);
    wire [31:0] advanced;
    wire [31:0] unpadded [0:6];
    genvar g, b, u;
    generate
        for (g = 0; g < 8; g = g + 1) begin : g_groups
            localparam logic [2047:0] MASKS = group_masks(g);
            wire [31:0] group_crc;
            for (b = 0; b < 32; b = b + 1) begin : g_bits
                localparam logic [63:0] MASK = MASKS[64*b +: 64];
                assign group_crc[b] = ^(MASK & masked[64*g +: 64]);
            end
            always_ff @(posedge clk) begin
                if (v0)
                    groups[g] <= group_crc;
            end
        end
        for (b = 0; b < 32; b = b + 1) begin : g_state
            assign advanced[b] = ^(ADVANCE[32*b +: 32] & rem_q);
        end
        for (u = 0; u < 7; u = u + 1) begin : g_inverse
            localparam logic [1023:0] UNDO = state_masks(1 << u, 1'b1);
            for (b = 0; b < 32; b = b + 1) begin : g_bits
                assign unpadded[u][b] = ^(UNDO[32*b +: 32] & undo_q);
            end
        end
    endgenerate
    wire [31:0] folded = advanced ^ contribution;
    wire [31:0] undo_next = undo_pad[0] ? unpadded[undo_step] : undo_q;

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (reset || start) begin
            head <= 0;
            tail <= 0;
            used <= 0;
            active <= start && !reset;
            last_seen <= 0;
            {v0, v1, v2} <= '0;
            rem_q <= '1;
            undo_active <= 0;
            crc <= 0;
        end else begin
            if (take) begin
                tail <= !tail;
                last_seen <= in_last;
            end
            used <= used + {1'b0, take} - {1'b0, consume};
            if (consume) begin
                head <= !head;
                masked <= mask512_le(skid_data, skid_bytes);
                pad0 <= 7'd64 - skid_bytes;
                last0 <= skid_last;
            end
            {v2, v1, v0} <= {v1, v0, consume};
            if (v0) begin
                pad1 <= pad0;
                last1 <= last0;
            end
            if (v1) begin
                half_lo <= groups[0] ^ groups[1] ^ groups[2] ^ groups[3];
                half_hi <= groups[4] ^ groups[5] ^ groups[6] ^ groups[7];
                pad2 <= pad1;
                last2 <= last1;
            end
            // Fold one word per cycle, with no feedback across the wide data transform.
            if (v2) begin
                contribution <= half_lo ^ half_hi;
            end
            if (fold_valid) begin
                rem_q <= folded;
                if (fold_last) begin
                    if (fold_pad == 0) begin
                        crc <= ~folded;
                        done <= 1'b1;
                        active <= 1'b0;
                    end else begin
                        undo_active <= 1'b1;
                        undo_step <= 0;
                        undo_pad <= fold_pad;
                        undo_q <= folded;
                    end
                end
            end
            if (undo_active) begin
                undo_q <= undo_next;
                undo_pad <= {1'b0, undo_pad[6:1]};
                undo_step <= undo_step + 1'b1;
                if (undo_step == 6) begin
                    crc <= ~undo_next;
                    undo_active <= 1'b0;
                    active <= 1'b0;
                    done <= 1'b1;
                end
            end
        end
    end

    logic fold_valid, fold_last;
    logic [6:0] fold_pad;
    always_ff @(posedge clk) begin
        fold_valid <= !reset && !start && v2;
        if (v2) begin
            fold_last <= last2;
            fold_pad <= pad2;
        end
    end
endmodule
