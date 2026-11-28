`timescale 1ns/1ps

module rivet_a2_ram #(
    parameter int DEPTH = rivet_a2_pkg::STORE_LINES,
    parameter int DATA_W = 512,
    parameter int ADDR_W = $clog2(DEPTH),
    parameter MIXED_PORT_RDW = "DONT_CARE"
) (
    input wire clk, wr, rd,
    input wire [ADDR_W-1:0] wa, ra,
    input wire [DATA_W-1:0] d,
    output logic [DATA_W-1:0] q
);
`ifdef ALTERA_RESERVED_QIS
    // Both ports use clock0; Quartus 17.1 rejects a tied-off clock1.
    altsyncram #(
        .operation_mode("DUAL_PORT"),
        .intended_device_family("Arria 10"),
        .ram_block_type("M20K"),
        .width_a(DATA_W), .widthad_a(ADDR_W), .numwords_a(DEPTH),
        .width_b(DATA_W), .widthad_b(ADDR_W), .numwords_b(DEPTH),
        .address_reg_b("CLOCK0"), .rdcontrol_reg_b("CLOCK0"),
        .outdata_reg_b("UNREGISTERED"),
        .clock_enable_input_a("BYPASS"), .clock_enable_input_b("BYPASS"),
        .read_during_write_mode_mixed_ports(MIXED_PORT_RDW),
        .power_up_uninitialized("TRUE")
    ) m20k (
        .clock0(clk),
        .address_a(wa), .data_a(d), .wren_a(wr),
        .address_b(ra), .rden_b(rd), .q_b(q)
    );
`else
    logic [DATA_W-1:0] words [0:DEPTH-1];
    always_ff @(posedge clk) begin
        if (wr) words[wa] <= d;
        if (rd) q <= words[ra];
    end
`endif
endmodule

module rivet_a2_staging (
    input wire clk, scrub, wr, rd,
    input wire [11:0] wa, ra,
    input wire [7:0] enables,
    input wire [15:0] epoch,
    input wire [511:0] d,
    output wire [511:0] q,
    output wire [7:0] present
);
    import rivet_a2_pkg::*;
    genvar b;
    generate
        for (b = 0; b < 8; b = b + 1) begin : g_stage
            wire [79:0] entry;
            // A word and its epoch must use the same lane write enable.
            rivet_a2_ram #(.DEPTH(STORE_LINES), .DATA_W(80), .MIXED_PORT_RDW("OLD_DATA")) storage (
                .clk(clk), .wr(scrub || (wr && enables[b])), .rd(rd), .wa(wa), .ra(ra),
                .d(scrub ? 80'b0 : {epoch, d[64*b +: 64]}), .q(entry));
            assign q[64*b +: 64] = entry[63:0];
            assign present[b] = entry[79:64] == epoch;
        end
    endgenerate
endmodule

module vulcan_role #(
    parameter logic [31:0] JOB_TIMEOUT = 32'd67108864
) (
    input wire clk, reset,
    input wire reg_read, reg_write,
    input wire [17:0] reg_addr,
    input wire [63:0] reg_wdata,
    output wire [63:0] reg_rdata,
    output logic reg_rvalid,
    output wire [31:0] role_id, role_version, role_status,
    input wire ddr_clk, ddr_reset, amm_ready,
    output wire amm_read, amm_write,
    output wire [25:0] amm_address,
    input wire [511:0] amm_readdata,
    output wire [511:0] amm_writedata,
    output wire [6:0] amm_burstcount,
    output wire [63:0] amm_byteenable,
    input wire amm_readdatavalid,
    output wire dma_cmd_valid, dma_cmd_write,
    input wire dma_cmd_ready,
    output wire [63:0] dma_cmd_addr,
    output wire [25:0] dma_cmd_bytes,
    input wire dma_cpl_valid, dma_cpl_error,
    output wire dma_cpl_ready,
    input wire dma_abort,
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

    localparam logic [2:0] LOAD_KEY = 1, SEAL = 2, UNSEAL = 3, RETIRE = 4,
                           CANCEL_ZEROIZE = 5, PUT_DDR = 6, GET_DDR = 7;
    localparam logic [63:0] MAGIC = 64'h52495645545f4132;
    typedef enum logic [5:0] {
        IDLE, VALIDATE, RANGES, LAUNCH, MOVE_SETUP, MOVE_START, MOVE_READ, MOVE_WRITE,
        STAGE_SCAN, DMA_START, DMA_RUN, SEAL_CRC_WAIT, CODEC_START, CODEC_RUN, SEAL_HEADER,
        OPEN_HEADER_RD, OPEN_HEADER_Q, OPEN_VALIDATE, OPEN_TAG_RD, OPEN_TAG_Q,
        OPEN_TAG_HI_RD, OPEN_TAG_HI_Q, OPEN_TAG_JOIN, GCM_START, GCM_RUN,
        SEAL_TAG_PREP, SEAL_TAG_LOW, SEAL_TAG_HIGH, CRC_SCAN_SETUP, CRC_SCAN,
        CRC_WAIT, JOB_OK
    } state_t;
    typedef enum logic [2:0] {PLAIN_BUF, CODED_BUF, RECORD_BUF, AAD_BUF, STAGE_BUF} buffer_t;
    state_t state, move_after;
    buffer_t move_buf;

    logic [2:0] job;
    logic dma_mode, key_valid, completion;
    logic [127:0] key_shadow, active_key;
    logic [95:0] nonce_shadow, record_nonce;
    logic [63:0] src_addr, dst_addr, byte_count, dst_capacity, aad_addr, aad_count, host_addr;
    logic [31:0] src_end, dst_end, aad_end;
    length_t plain_n, coded_n, result_n;
    logic raw_q;
    logic [31:0] header_crc, result_crc, cycles, read_beats, write_beats;
    logic [7:0] csr_rejection;
    result_t result, stop_reason;
    logic [511:0] header;

    logic [14:0] stage_index;
    logic stage_selected, stage_init, get_valid;
    logic [15:0] stage_epoch;
    line_t scrub_line;
    length_t get_length;
    wire stage_limit_valid = get_valid || byte_count <= 64'(MAX_RECORD);
    wire [17:0] stage_limit = get_valid ? get_length : byte_count[17:0];
    wire [17:0] stage_offset = {stage_index, 3'b0};
    wire stage_access = !stage_init && stage_selected && stage_limit_valid && stage_offset < stage_limit;
    wire [14:0] stage_word_count = 15'((stage_limit + 18'd7) >> 3);
    wire [17:0] stage_word_left = stage_limit - stage_offset;
    wire [3:0] stage_word_bytes = stage_word_left >= 8 ? 4'd8 : {1'b0, stage_word_left[2:0]};

    wire running = state != IDLE;
    wire command = !reset && reg_write && reg_addr == 2;
    wire cancel_cmd = command && reg_wdata == 64'(CANCEL_ZEROIZE);
    wire ddr_online, ddr_ready, ddr_done, dma_online, host_done, host_error;
    wire in_ddr = state == MOVE_READ || state == MOVE_WRITE;
    wire expiry = running && cycles >= JOB_TIMEOUT;
    wire lost_ddr = (in_ddr || state == MOVE_START) && !ddr_online;
    wire stopping = cancel_cmd || stop_reason != OK || expiry || lost_ddr;
    result_t stop_code;
    always_comb begin
        if (cancel_cmd) stop_code = CANCELLED;
        else if (stop_reason != OK) stop_code = stop_reason;
        else if (lost_ddr) stop_code = TRANSPORT;
        else stop_code = TIMEOUT;
    end
    wire draining = (in_ddr && ddr_online && !ddr_done) || (state == DMA_RUN && !host_done);
    wire write_mmio = !reset && reg_write && reg_addr == 16 && !running && !completion && stage_access;
    wire read_mmio = !reset && reg_read && reg_addr == 16 && !running && stage_access;

    assign role_id = 32'h52564132;
    assign role_version = 32'h00020001;
    assign role_status = {16'b0, result, result == LZ4, result == CRC, result == AUTH,
                          dma_online, ddr_online, key_valid, completion, running || stage_init};

    function automatic logic valid_span(input logic [63:0] base, n, input logic [31:0] last);
        return base < 64'h80000000 && base[5:0] == 0 && n <= 64'h80000000 &&
               last <= 32'h80000000 && last >= base[31:0];
    endfunction

    function automatic logic overlaps(
        input logic [31:0] first_a, end_a, first_b, end_b
    );
        return first_a < end_a && first_b < end_b && first_a < end_b && first_b < end_a;
    endfunction

    function automatic logic [4:0] lines_in_burst(input length_t n);
        return n > length_t'(64*BURST_LINES) ? 5'(BURST_LINES) :
               5'((n + length_t'(63)) >> 6);
    endfunction

    function automatic logic [7:0] words_present(input logic [6:0] n);
        return 8'hff >> (4'd8 - 4'(({1'b0, n} + 8'd7) >> 3));
    endfunction

    wire [17:0] host_bytes = (byte_count[17:0] + 18'd3) & 18'h3fffc;
    wire host_carry = 1'((19'(host_addr[17:0]) + 19'(host_bytes)) >> 18);
    wire host_bad = host_addr[4:0] != 0 || ((&host_addr[63:18]) && host_carry) ||
                    64'(host_bytes) > dst_capacity;

    logic mem_rd, mem_wr;
    buffer_t mem_rd_buf, mem_wr_buf;
    line_t mem_ra, mem_wa;
    logic [511:0] mem_d;
    logic [7:0] mem_mask;
    wire [511:0] plain_q, plain_b_q, coded_q, record_q, aad_q, stage_q;
    wire [7:0] stage_present;
    wire codec_read_a, codec_read_b;
    wire [11:0] codec_addr_a, codec_addr_b;
    wire plain_wr = mem_wr && mem_wr_buf == PLAIN_BUF;
    rivet_a2_ram #(.DEPTH(MAX_PLAIN/64)) plain_mem (
        clk, plain_wr, mem_rd && mem_rd_buf == PLAIN_BUF, mem_wa[10:0], mem_ra[10:0], mem_d, plain_q);
    rivet_a2_ram #(.DEPTH(MAX_PLAIN/64)) plain_match_mem (
        clk, plain_wr, codec_read_b && !codec_addr_b[11], mem_wa[10:0], codec_addr_b[10:0], mem_d, plain_b_q);
    rivet_a2_ram #(.DEPTH((MAX_CODED+63)/64)) coded_mem (
        clk, mem_wr && mem_wr_buf == CODED_BUF, mem_rd && mem_rd_buf == CODED_BUF,
        mem_wa, mem_ra, mem_d, coded_q);
    rivet_a2_ram #(.DEPTH(STORE_LINES)) record_mem (
        clk, mem_wr && mem_wr_buf == RECORD_BUF, mem_rd && mem_rd_buf == RECORD_BUF,
        mem_wa, mem_ra, mem_d, record_q);
    rivet_a2_ram #(.DEPTH(16)) aad_mem (
        clk, mem_wr && mem_wr_buf == AAD_BUF, mem_rd && mem_rd_buf == AAD_BUF,
        mem_wa[3:0], mem_ra[3:0], mem_d, aad_q);
    rivet_a2_staging stage_mem (
        clk, stage_init, mem_wr && mem_wr_buf == STAGE_BUF,
        mem_rd && mem_rd_buf == STAGE_BUF, stage_init ? scrub_line : mem_wa,
        mem_ra, mem_mask, stage_epoch, mem_d, stage_q, stage_present);

    buffer_t mem_read_sel;
    always_ff @(posedge clk) begin
        if (mem_rd) mem_read_sel <= mem_rd_buf;
    end
    logic [511:0] read_line;
    always_comb begin
        case (mem_read_sel)
            PLAIN_BUF: read_line = plain_q;
            CODED_BUF: read_line = coded_q;
            RECORD_BUF: read_line = record_q;
            AAD_BUF: read_line = aad_q;
            default: read_line = stage_q;
        endcase
    end

    logic [25:0] move_line;
    line_t move_index, fetch_index;
    length_t move_rem, fetch_left;
    logic move_write, move_crc, write_pending;
    logic [4:0] burst_count;
    logic [6:0] write_bytes;
    wire [6:0] move_bytes = line_bytes(move_rem);
    wire [6:0] fetch_bytes = line_bytes(fetch_left);
    wire ddr_rx_valid, ddr_tx_ready;
    wire [511:0] ddr_rx_data;
    wire crc_ready;
    wire ddr_rx_ready = state == MOVE_READ && (!move_crc || crc_ready || stopping);
    wire ddr_take = ddr_rx_valid && ddr_rx_ready;
    wire ddr_tx_valid = state == MOVE_WRITE && write_pending;
    wire ddr_send = ddr_tx_valid && ddr_tx_ready;
    wire write_fetch = state == MOVE_WRITE && fetch_left != 0 && (!write_pending || ddr_send);
    rivet_a2_ddr ddr (
        .clk(clk), .reset(reset), .online(ddr_online),
        .start(state == MOVE_START && !stopping), .write_burst(move_write), .ready(ddr_ready),
        .line_address(move_line), .line_count(burst_count), .tx_valid(ddr_tx_valid),
        .tx_ready(ddr_tx_ready), .tx_data(read_line), .tx_mask(keep64(write_bytes)),
        .rx_valid(ddr_rx_valid), .rx_ready(ddr_rx_ready), .rx_data(ddr_rx_data), .done(ddr_done),
        .ddr_clk(ddr_clk), .ddr_reset(ddr_reset), .amm_ready(amm_ready),
        .amm_read(amm_read), .amm_write(amm_write), .amm_address(amm_address),
        .amm_readdata(amm_readdata), .amm_writedata(amm_writedata), .amm_burstcount(amm_burstcount),
        .amm_byteenable(amm_byteenable), .amm_readdatavalid(amm_readdatavalid));

    logic scan_valid, scan_last;
    logic [6:0] scan_bytes;
    logic crc_seen;
    logic [31:0] checked_crc;
    wire crc_done;
    wire [31:0] crc_value;
    wire seal_crc_start = state == LAUNCH && job == SEAL && byte_count != 0;
    wire crc_start = !stopping && (seal_crc_start || state == CRC_SCAN_SETUP);
    wire crc_feeding_ddr = state == MOVE_READ && move_crc;
    wire crc_scan_fetch = state == CRC_SCAN && fetch_left != 0 && (!scan_valid || crc_ready);
    rivet_a2_crc crc_pipe (
        .clk(clk), .reset(reset || stopping), .start(crc_start),
        .in_valid(crc_feeding_ddr ? ddr_rx_valid : state == CRC_SCAN && scan_valid),
        .in_ready(crc_ready), .in_data(crc_feeding_ddr ? ddr_rx_data : read_line),
        .in_bytes(crc_feeding_ddr ? move_bytes : scan_bytes),
        .in_last(crc_feeding_ddr ? move_rem <= 64 : scan_last),
        .done(crc_done), .crc(crc_value));

    wire codec_put, codec_done, codec_raw, codec_fault;
    wire [11:0] codec_wa;
    wire [511:0] codec_data;
    wire [17:0] codec_n;
    rivet_a2_lz4 codec (
        .clk(clk), .reset(reset || stopping), .start(state == CODEC_START && !stopping),
        .decode(job == UNSEAL), .plain_length(plain_n), .input_length(coded_n),
        .read_a(codec_read_a), .read_b(codec_read_b), .addr_a(codec_addr_a), .addr_b(codec_addr_b),
        .data_a(job == UNSEAL ? coded_q : plain_q), .data_b(plain_b_q),
        .put(codec_put), .put_address(codec_wa), .put_data(codec_data),
        .done(codec_done), .raw(codec_raw), .fault(codec_fault), .output_length(codec_n));

    logic [127:0] record_tag, open_tag_hi;
    logic [511:0] open_tag_lo;
    wire [127:0] open_tag_wire = 128'({open_tag_hi, open_tag_lo} >> {coded_n[5:0], 3'b0});
    wire g_ready, g_in_ready, g_in_aad, g_out_valid, g_done, g_fault;
    wire [127:0] g_output, g_tag;
    wire [4:0] g_output_bytes;
    logic [13:0] g_aad_pos, g_input_pos, g_output_pos;
    logic g_pending, g_cached;
    buffer_t g_cache_buf;
    line_t g_cache_line;
    logic [511:0] g_src, g_pack, g_merge;
    logic [639:0] tag_append;
    wire g_header = g_in_aad && g_aad_pos < 4;
    wire [1:0] g_lane = g_in_aad ? g_aad_pos[1:0] : g_input_pos[1:0];
    wire [11:0] g_last_aad_line = g_aad_pos[13:2] - 12'd1;
    wire [11:0] g_input_line = g_input_pos[13:2] + line_t'(job == UNSEAL);
    wire [11:0] g_want_line = g_in_aad ? g_last_aad_line : g_input_line;
    buffer_t g_want_buf;
    always_comb begin
        if (g_in_aad) g_want_buf = AAD_BUF;
        else if (job == UNSEAL) g_want_buf = RECORD_BUF;
        else g_want_buf = raw_q ? PLAIN_BUF : CODED_BUF;
    end
    wire g_hit = g_cached && g_cache_buf == g_want_buf && g_cache_line == g_want_line;
    wire g_fetch = state == GCM_RUN && g_in_ready && !g_header && !g_hit && !g_pending;
    wire g_in_valid = state == GCM_RUN && (g_header || g_hit);
    wire [127:0] g_input = swap128(g_header ? header[128*g_lane +: 128] : g_src[128*g_lane +: 128]);
    wire [17:0] g_last_byte = {g_output_pos, 4'b0} + length_t'(g_output_bytes);
    wire g_store = g_out_valid && ((g_output_pos[1:0] == 3 && g_output_bytes == 16) ||
                   (job == UNSEAL && g_last_byte == coded_n));
    always_comb begin
        g_merge = g_pack;
        g_merge[128*g_output_pos[1:0] +: 128] = swap128(g_output);
    end
    rivet_a2_gcm_stream gcm (
        .clk(clk), .reset(reset || stopping), .start(state == GCM_START && !stopping),
        .open(job == UNSEAL), .ready(g_ready), .key(active_key), .received_tag(record_tag),
        .iv(swap96(record_nonce)), .aad_len(length_t'(aad_count) + length_t'(64)), .data_len(coded_n),
        .in_valid(g_in_valid), .in_ready(g_in_ready), .in_aad(g_in_aad), .in_data(g_input),
        .out_valid(g_out_valid), .out_ready(1'b1), .out_data(g_output), .out_bytes(g_output_bytes),
        .done(g_done), .tag(g_tag), .auth_fault(g_fault));

    logic [13:0] host_pos;
    logic host_pending, host_cached;
    logic [511:0] host_line, host_pack, host_merge;
    wire host_source_ready, host_sink_valid;
    wire [127:0] host_sink;
    wire [4:0] host_sink_bytes;
    wire [17:0] host_after_byte = {host_pos, 4'b0} + length_t'(host_sink_bytes);
    wire host_read = state == DMA_RUN && job == GET_DDR && !host_cached && !host_pending &&
                     {host_pos, 4'b0} < length_t'(byte_count);
    wire host_store = host_sink_valid && (host_pos[1:0] == 3 || host_after_byte == length_t'(byte_count));
    always_comb begin
        host_merge = host_pack;
        host_merge[128*host_pos[1:0] +: 128] = host_sink;
    end
    rivet_a2_dma dma (
        .clk(clk), .reset(reset), .abort(dma_abort), .cancel(stopping), .online(dma_online),
        .start(state == DMA_START && !stopping), .write_host(job == GET_DDR),
        .host_address(host_addr), .length(length_t'(byte_count)),
        .source_valid(host_cached), .source_ready(host_source_ready),
        .source_data(host_line[128*host_pos[1:0] +: 128]),
        .sink_valid(host_sink_valid), .sink_data(host_sink), .sink_bytes(host_sink_bytes),
        .done(host_done), .error(host_error),
        .dma_cmd_valid(dma_cmd_valid), .dma_cmd_write(dma_cmd_write), .dma_cmd_ready(dma_cmd_ready),
        .dma_cmd_addr(dma_cmd_addr), .dma_cmd_bytes(dma_cmd_bytes), .dma_cpl_valid(dma_cpl_valid),
        .dma_cpl_error(dma_cpl_error), .dma_cpl_ready(dma_cpl_ready), .dma_tx_valid(dma_tx_valid),
        .dma_tx_last(dma_tx_last), .dma_tx_ready(dma_tx_ready), .dma_tx_data(dma_tx_data),
        .dma_tx_keep(dma_tx_keep), .dma_rx_valid(dma_rx_valid), .dma_rx_last(dma_rx_last),
        .dma_rx_ready(dma_rx_ready), .dma_rx_data(dma_rx_data), .dma_rx_keep(dma_rx_keep));

    logic stage_scan_pending;
    line_t stage_scan_index;
    length_t stage_scan_rem;
    logic [7:0] scan_required;
    wire stage_fetch = state == STAGE_SCAN && stage_scan_rem != 0;
    wire stage_gap = stage_scan_pending && (stage_present & scan_required) != scan_required;
    wire [11:0] tag_line = coded_n[17:6] + 12'd1;
    wire [7:0] host_line_mask = words_present(host_pos[1:0] == 3 ?
                               7'd48 + {2'b0, host_sink_bytes} :
                               {1'b0, host_pos[1:0], 4'b0} + {2'b0, host_sink_bytes});
    logic [63:0] mmio_word;
    always_comb
        for (int j = 0; j < 8; j++)
            mmio_word[8*j +: 8] = j < stage_word_bytes ? reg_wdata[8*j +: 8] : 8'b0;

    always_comb begin
        mem_rd = 1'b0;
        mem_rd_buf = PLAIN_BUF;
        mem_ra = 0;
        if (write_fetch || crc_scan_fetch) begin
            mem_rd = 1'b1;
            mem_rd_buf = move_buf;
            mem_ra = fetch_index;
        end else if (codec_read_a) begin
            mem_rd = 1'b1;
            mem_rd_buf = job == UNSEAL ? CODED_BUF : PLAIN_BUF;
            mem_ra = codec_addr_a;
        end else if (g_fetch) begin
            mem_rd = 1'b1;
            mem_rd_buf = g_want_buf;
            mem_ra = g_want_line;
        end else if (state == OPEN_HEADER_RD || state == OPEN_TAG_RD || state == OPEN_TAG_HI_RD) begin
            mem_rd = 1'b1;
            mem_rd_buf = RECORD_BUF;
            mem_ra = state == OPEN_HEADER_RD ? 12'b0 : tag_line + 12'(state == OPEN_TAG_HI_RD);
        end else if (stage_fetch || host_read || read_mmio) begin
            mem_rd = 1'b1;
            mem_rd_buf = STAGE_BUF;
            mem_ra = stage_fetch ? stage_scan_index : host_read ? host_pos[13:2] : stage_index[14:3];
        end
    end

    always_comb begin
        mem_wr = 1'b0;
        mem_wr_buf = PLAIN_BUF;
        mem_wa = 0;
        mem_d = 0;
        mem_mask = '1;
        if (write_mmio) begin
            mem_wr = 1'b1;
            mem_wr_buf = STAGE_BUF;
            mem_wa = stage_index[14:3];
            mem_d = {8{mmio_word}};
            mem_mask = 8'b1 << stage_index[2:0];
        end else if (!reset && !stopping) begin
            if (ddr_take) begin
                mem_wr = 1'b1;
                mem_wr_buf = move_buf;
                mem_wa = move_index;
                mem_d = mask512_le(ddr_rx_data, move_bytes);
                mem_mask = words_present(move_bytes);
            end else if (codec_put) begin
                mem_wr = 1'b1;
                mem_wr_buf = job == UNSEAL ? PLAIN_BUF : CODED_BUF;
                mem_wa = codec_wa;
                mem_d = codec_data;
            end else if (state == SEAL_HEADER) begin
                mem_wr = 1'b1;
                mem_wr_buf = RECORD_BUF;
                mem_d = header;
            end else if (state == GCM_RUN && g_store) begin
                mem_wr = 1'b1;
                mem_wr_buf = job == UNSEAL ? CODED_BUF : RECORD_BUF;
                mem_wa = g_output_pos[13:2] + line_t'(job == SEAL);
                mem_d = g_merge;
            end else if (state == SEAL_TAG_LOW || state == SEAL_TAG_HIGH) begin
                mem_wr = 1'b1;
                mem_wr_buf = RECORD_BUF;
                mem_wa = tag_line + line_t'(state == SEAL_TAG_HIGH);
                mem_d = state == SEAL_TAG_LOW ? (tag_append[511:0] | g_pack) :
                                              {384'b0, tag_append[639:512]};
            end else if (state == DMA_RUN && host_store) begin
                mem_wr = 1'b1;
                mem_wr_buf = STAGE_BUF;
                mem_wa = host_pos[13:2];
                mem_d = host_merge;
                mem_mask = host_line_mask;
            end
        end
    end

    task automatic move(
        input logic to_ddr, calculate_crc,
        input buffer_t buffer_sel,
        input logic [25:0] address,
        input length_t length,
        input state_t resume
    );
        move_write <= to_ddr;
        move_crc <= calculate_crc;
        move_buf <= buffer_sel;
        move_line <= address;
        move_rem <= length;
        move_index <= 0;
        move_after <= resume;
        state <= MOVE_SETUP;
    endtask

    task automatic invalidate_stage;
        stage_selected <= 1'b0;
        get_valid <= 1'b0;
        if (&stage_epoch) begin
            stage_epoch <= 1;
            stage_init <= 1'b1;
            scrub_line <= 0;
        end else stage_epoch <= stage_epoch + 1'b1;
    endtask

    task automatic finish(input result_t code);
        result <= code;
        completion <= 1'b1;
        state <= IDLE;
        stop_reason <= OK;
        if (code != OK) begin
            result_n <= 0;
            result_crc <= 0;
            if (running && (job == GET_DDR || (job == PUT_DDR && dma_mode)) && !cancel_cmd &&
                stop_reason != CANCELLED)
                invalidate_stage();
        end
    endtask

    wire [31:0] hdr_plain = header[95:64];
    wire [31:0] hdr_coded = header[127:96];
    wire [31:0] hdr_aad = header[159:128];
    wire hdr_raw = header[40];
    // For n = 256*a+b, floor(n/255) = a + floor((a+b)/255).
    wire [9:0] header_a = hdr_plain[17:8];
    wire [9:0] header_a_plus_b = header_a + {2'b0, hdr_plain[7:0]};
    wire [31:0] code_bound = hdr_plain + 32'(header_a) + 32'd16 +
                             32'(header_a_plus_b >= 255) + 32'(header_a_plus_b >= 510) +
                             32'(header_a_plus_b >= 765);
    wire header_bad = header[31:0] != 32'h32415652 || header[39:32] != 1 ||
                      header[47:41] != 0 || header[63:48] != 64 || header[511:288] != 0 ||
                      hdr_plain > 32'(MAX_PLAIN) || hdr_coded > 32'(MAX_CODED) ||
                      64'(hdr_coded) + 64'd80 != byte_count || 64'(hdr_aad) != aad_count ||
                      64'(hdr_plain) > dst_capacity ||
                      (hdr_raw ? hdr_coded != hdr_plain : hdr_coded > code_bound);
    wire [63:0] budget_n = job == SEAL || job == UNSEAL || job == GET_DDR ? byte_count : 0;
    wire seal_or_open = job == SEAL || job == UNSEAL;
    wire [63:0] dst_n = job != GET_DDR ? dst_capacity : 0;
    wire [63:0] aad_n = seal_or_open ? aad_count : 0;
    wire [17:0] sealed_n = coded_n + length_t'(80);
    wire [25:0] src_line = {1'b0, src_addr[30:6]};
    wire [25:0] dst_line = {1'b0, dst_addr[30:6]};
    wire [25:0] aad_line = {1'b0, aad_addr[30:6]};
    wire [31:0] src_base = src_addr[31:0];
    wire [31:0] dst_base = dst_addr[31:0];
    wire [31:0] aad_base = aad_addr[31:0];
    wire [17:0] transfer_n = length_t'(byte_count);

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            {job, dma_mode, key_valid, completion} <= '0;
            {key_shadow, active_key, nonce_shadow, record_nonce} <= '0;
            {src_addr, dst_addr, byte_count, dst_capacity, aad_addr, aad_count, host_addr} <= '0;
            {result_n, result_crc, cycles, read_beats, write_beats, csr_rejection} <= '0;
            {get_valid, get_length, stage_index, stage_selected, scrub_line} <= '0;
            stage_init <= 1'b1;
            stage_epoch <= 1;
            result <= OK;
            stop_reason <= OK;
        end else begin
            if (stage_init) begin
                if (scrub_line == line_t'(STORE_LINES - 1)) stage_init <= 1'b0;
                else scrub_line <= scrub_line + 1'b1;
            end
            if (running && cycles != 32'hffffffff)
                cycles <= cycles + 1'b1;
            if (crc_done) begin
                checked_crc <= crc_value;
                crc_seen <= 1'b1;
            end
            if (crc_start) crc_seen <= 1'b0;

            if (reg_write) begin
                if (cancel_cmd) begin
                    {key_valid, active_key, key_shadow, nonce_shadow, record_nonce} <= '0;
                    invalidate_stage();
                    csr_rejection <= 0;
                end else if (running) csr_rejection <= 2;
                else if (reg_addr == 15) begin
                    if (stage_init || !stage_limit_valid || reg_wdata >= 64'(stage_word_count)) begin
                        csr_rejection <= 3;
                        stage_selected <= 0;
                    end else begin
                        stage_index <= reg_wdata[14:0];
                        stage_selected <= 1;
                    end
                end else if (reg_addr == 2 && reg_wdata == 64'(RETIRE)) begin
                    completion <= 1'b0;
                    result <= OK;
                    {result_n, result_crc, cycles, read_beats, write_beats, csr_rejection} <= '0;
                end else if (completion) csr_rejection <= 2;
                else case (reg_addr)
                    2: begin
                        if (reg_wdata == 64'(LOAD_KEY)) begin
                            active_key <= swap128(key_shadow);
                            key_shadow <= 0;
                            key_valid <= 1'b1;
                            {result_n, result_crc, cycles, read_beats, write_beats, csr_rejection} <= '0;
                            finish(OK);
                        end else if (reg_wdata == 64'(SEAL) || reg_wdata == 64'(UNSEAL) ||
                                     reg_wdata == 64'(PUT_DDR) || reg_wdata == 64'(GET_DDR)) begin
                            if (stage_init && reg_wdata >= 64'(PUT_DDR)) csr_rejection <= 2;
                            else begin
                                job <= reg_wdata[2:0];
                                {result_n, result_crc, cycles, read_beats, write_beats, csr_rejection} <= '0;
                                result <= OK;
                                if (reg_wdata == 64'(GET_DDR) ||
                                    (reg_wdata == 64'(PUT_DDR) && dma_mode))
                                    invalidate_stage();
                                state <= VALIDATE;
                            end
                        end else csr_rejection <= 1;
                    end
                    3: if (reg_wdata[63:1] == 0) dma_mode <= reg_wdata[0];
                       else csr_rejection <= 1;
                    4: key_shadow[63:0] <= reg_wdata;
                    5: key_shadow[127:64] <= reg_wdata;
                    6: nonce_shadow[63:0] <= reg_wdata;
                    7: if (reg_wdata[63:32] == 0) nonce_shadow[95:64] <= reg_wdata[31:0];
                       else csr_rejection <= 1;
                    8: src_addr <= reg_wdata;
                    9: dst_addr <= reg_wdata;
                    10: begin
                        byte_count <= reg_wdata;
                        get_valid <= 0;
                    end
                    11: dst_capacity <= reg_wdata;
                    12: aad_addr <= reg_wdata;
                    13: aad_count <= reg_wdata;
                    14: host_addr <= reg_wdata;
                    16: if (!write_mmio) csr_rejection <= 3;
                    default: csr_rejection <= 1;
                endcase
            end

            if (reg_read && reg_addr == 16 && !read_mmio)
                csr_rejection <= running ? 8'd2 : 8'd3;

            case (state)
                IDLE: begin end
                VALIDATE: begin
                    src_end <= src_base + budget_n[31:0];
                    dst_end <= dst_base + dst_n[31:0];
                    aad_end <= aad_base + aad_n[31:0];
                    state <= RANGES;
                end
                RANGES: begin
                    if (seal_or_open && !key_valid) finish(NO_KEY);
                    else if ((job == SEAL && (byte_count > 64'(MAX_PLAIN) || dst_capacity < 80)) ||
                             (job == UNSEAL && (byte_count < 80 || byte_count > 64'(MAX_RECORD))) ||
                             (!seal_or_open && byte_count > 64'(MAX_RECORD)) ||
                             (job == PUT_DDR && dst_capacity < byte_count) ||
                             (job != PUT_DDR && !valid_span(src_addr, budget_n, src_end)) ||
                             (job != GET_DDR && !valid_span(dst_addr, dst_n, dst_end)) ||
                             (seal_or_open && (aad_n > 1024 ||
                              (aad_n != 0 && !valid_span(aad_addr, aad_n, aad_end)) ||
                              overlaps(src_base, src_end, dst_base, dst_end) ||
                              overlaps(src_base, src_end, aad_base, aad_end) ||
                              overlaps(dst_base, dst_end, aad_base, aad_end))) ||
                             (!seal_or_open && dma_mode && host_bad)) finish(FORMAT);
                    else if (!ddr_online || (!seal_or_open && dma_mode && !dma_online))
                        finish(TRANSPORT);
                    else state <= LAUNCH;
                end
                LAUNCH: begin
                    if (job == SEAL) begin
                        plain_n <= transfer_n;
                        move(1'b0, 1'b1, PLAIN_BUF, src_line, transfer_n, SEAL_CRC_WAIT);
                    end else if (job == UNSEAL) begin
                        move(1'b0, 1'b0, RECORD_BUF, src_line, transfer_n, OPEN_HEADER_RD);
                    end else if (!stage_init) begin
                        if (job == GET_DDR)
                            move(1'b0, 1'b0, STAGE_BUF, src_line, transfer_n, dma_mode ? DMA_START : JOB_OK);
                        else if (dma_mode) state <= DMA_START;
                        else begin
                            stage_scan_rem <= transfer_n;
                            stage_scan_index <= 0;
                            stage_scan_pending <= 1'b0;
                            state <= STAGE_SCAN;
                        end
                    end
                end
                STAGE_SCAN: begin
                    stage_scan_pending <= stage_fetch;
                    if (stage_fetch) begin
                        scan_required <= words_present(line_bytes(stage_scan_rem));
                        stage_scan_rem <= stage_scan_rem - length_t'(line_bytes(stage_scan_rem));
                        stage_scan_index <= stage_scan_index + 1'b1;
                    end
                    if (stage_gap) finish(FORMAT);
                    else if (stage_scan_rem == 0)
                        move(1'b1, 1'b0, STAGE_BUF, dst_line, transfer_n, JOB_OK);
                end
                MOVE_SETUP: begin
                    if (move_rem == 0) state <= move_after;
                    else begin
                        burst_count <= lines_in_burst(move_rem);
                        fetch_left <= move_rem > length_t'(64*BURST_LINES) ?
                                      length_t'(64*BURST_LINES) : move_rem;
                        fetch_index <= move_index;
                        write_pending <= 0;
                        state <= MOVE_START;
                    end
                end
                MOVE_START: if (ddr_ready && !stopping) state <= move_write ? MOVE_WRITE : MOVE_READ;
                MOVE_READ: begin
                    if (ddr_take) begin
                        read_beats <= read_beats + 1'b1;
                        move_line <= move_line + 1'b1;
                        move_index <= move_index + 1'b1;
                        move_rem <= move_rem - length_t'(move_bytes);
                    end
                    if (ddr_done) state <= move_rem == 0 ? move_after : MOVE_SETUP;
                end
                MOVE_WRITE: begin
                    if (write_fetch) begin
                        write_pending <= 1'b1;
                        fetch_index <= fetch_index + 1'b1;
                        fetch_left <= fetch_left - length_t'(fetch_bytes);
                        write_bytes <= fetch_bytes;
                    end else if (ddr_send) write_pending <= 0;
                    if (ddr_send) begin
                        move_line <= move_line + 1'b1;
                        move_index <= move_index + 1'b1;
                        move_rem <= move_rem - length_t'(write_bytes);
                    end
                    if (ddr_done) begin
                        write_beats <= write_beats + 32'(burst_count);
                        state <= move_rem == 0 ? move_after : MOVE_SETUP;
                    end
                end
                DMA_START: begin
                    {host_pos, host_pending, host_cached, host_pack} <= '0;
                    state <= DMA_RUN;
                end
                DMA_RUN: begin
                    host_pending <= host_read;
                    if (host_pending) begin
                        host_line <= stage_q;
                        host_cached <= 1;
                    end
                    if ((host_cached && host_source_ready) || host_sink_valid) begin
                        host_pos <= host_pos + 1'b1;
                        if (host_pos[1:0] == 3) host_cached <= 0;
                    end
                    if (host_sink_valid) host_pack <= host_store ? 512'b0 : host_merge;
                    if (host_done) begin
                        if (host_error) finish(TRANSPORT);
                        else if (job == PUT_DDR)
                            move(1'b1, 1'b0, STAGE_BUF, dst_line, transfer_n, JOB_OK);
                        else state <= JOB_OK;
                    end
                end
                SEAL_CRC_WAIT: if (plain_n == 0 || crc_seen) begin
                    header_crc <= plain_n == 0 ? 32'b0 : checked_crc;
                    state <= CODEC_START;
                end
                CODEC_START: state <= CODEC_RUN;
                CODEC_RUN: if (codec_done) begin
                    if (codec_fault) finish(LZ4);
                    else if (job == UNSEAL) state <= plain_n == 0 ? CRC_WAIT : CRC_SCAN_SETUP;
                    else if (64'(codec_n) + 64'd80 > dst_capacity) finish(FORMAT);
                    else begin
                        coded_n <= codec_n;
                        raw_q <= codec_raw;
                        record_nonce <= nonce_shadow;
                        header <= {224'b0, nonce_shadow, header_crc, aad_count[31:0],
                                   32'(codec_n), 32'(plain_n), 16'd64, 7'b0, codec_raw,
                                   8'd1, 32'h32415652};
                        state <= SEAL_HEADER;
                    end
                end
                SEAL_HEADER: move(1'b0, 1'b0, AAD_BUF, aad_line, length_t'(aad_count), GCM_START);
                OPEN_HEADER_RD: state <= OPEN_HEADER_Q;
                OPEN_HEADER_Q: begin
                    header <= record_q;
                    state <= OPEN_VALIDATE;
                end
                OPEN_VALIDATE: if (header_bad) finish(FORMAT);
                else begin
                    plain_n <= length_t'(hdr_plain);
                    coded_n <= length_t'(hdr_coded);
                    raw_q <= hdr_raw;
                    header_crc <= header[191:160];
                    record_nonce <= header[287:192];
                    state <= OPEN_TAG_RD;
                end
                OPEN_TAG_RD: state <= OPEN_TAG_Q;
                OPEN_TAG_Q: begin
                    open_tag_lo <= record_q;
                    open_tag_hi <= 0;
                    state <= coded_n[5:0] > 48 ? OPEN_TAG_HI_RD : OPEN_TAG_JOIN;
                end
                OPEN_TAG_HI_RD: state <= OPEN_TAG_HI_Q;
                OPEN_TAG_HI_Q: begin
                    open_tag_hi <= record_q[127:0];
                    state <= OPEN_TAG_JOIN;
                end
                OPEN_TAG_JOIN: begin
                    record_tag <= swap128(open_tag_wire);
                    move(1'b0, 1'b0, AAD_BUF, aad_line, length_t'(aad_count), GCM_START);
                end
                GCM_START: if (g_ready) begin
                    {g_aad_pos, g_input_pos, g_output_pos, g_pending, g_cached, g_pack} <= '0;
                    state <= GCM_RUN;
                end
                GCM_RUN: begin
                    g_pending <= g_fetch;
                    if (g_fetch) begin
                        g_cache_buf <= g_want_buf;
                        g_cache_line <= g_want_line;
                        g_cached <= 0;
                    end
                    if (g_pending) begin
                        g_src <= read_line;
                        g_cached <= 1;
                    end
                    if (g_in_ready && g_in_valid) begin
                        if (g_in_aad) g_aad_pos <= g_aad_pos + 1'b1;
                        else g_input_pos <= g_input_pos + 1'b1;
                    end
                    if (g_out_valid) begin
                        g_output_pos <= g_output_pos + 1'b1;
                        g_pack <= g_store ? 512'b0 : g_merge;
                    end
                    if (g_done) begin
                        if (g_fault) finish(AUTH);
                        else if (job == SEAL) state <= SEAL_TAG_PREP;
                        else if (!raw_q) state <= CODEC_START;
                        else state <= plain_n == 0 ? CRC_WAIT : CRC_SCAN_SETUP;
                    end
                end
                SEAL_TAG_PREP: begin
                    tag_append <= {512'b0, swap128(g_tag)} << {coded_n[5:0], 3'b0};
                    state <= SEAL_TAG_LOW;
                end
                SEAL_TAG_LOW: begin
                    if (coded_n[5:0] > 48) state <= SEAL_TAG_HIGH;
                    else move(1'b1, 1'b0, RECORD_BUF, dst_line, sealed_n, JOB_OK);
                end
                SEAL_TAG_HIGH: move(1'b1, 1'b0, RECORD_BUF, dst_line, sealed_n, JOB_OK);
                CRC_SCAN_SETUP: begin
                    move_buf <= raw_q ? CODED_BUF : PLAIN_BUF;
                    fetch_index <= 0;
                    fetch_left <= plain_n;
                    scan_valid <= 0;
                    state <= CRC_SCAN;
                end
                CRC_SCAN: begin
                    if (crc_scan_fetch) begin
                        scan_valid <= 1;
                        scan_bytes <= fetch_bytes;
                        scan_last <= fetch_left <= 64;
                        fetch_left <= fetch_left - length_t'(fetch_bytes);
                        fetch_index <= fetch_index + 1'b1;
                    end else if (scan_valid && crc_ready) begin
                        scan_valid <= 0;
                        if (scan_last) state <= CRC_WAIT;
                    end
                end
                CRC_WAIT: if (plain_n == 0 || crc_seen) begin
                    if ((plain_n == 0 ? 32'b0 : checked_crc) != header_crc) finish(CRC);
                    else move(1'b1, 1'b0, raw_q ? CODED_BUF : PLAIN_BUF, dst_line, plain_n, JOB_OK);
                end
                JOB_OK: begin
                    if (job == GET_DDR && !dma_mode) begin
                        get_length <= transfer_n;
                        get_valid <= 1'b1;
                    end
                    result_n <= job == SEAL ? sealed_n : job == UNSEAL ? plain_n : transfer_n;
                    result_crc <= seal_or_open ? header_crc : 32'b0;
                    finish(OK);
                end
                default: finish(TRANSPORT);
            endcase

            if ((running || cancel_cmd) && stopping) begin
                if (draining) begin
                    stop_reason <= stop_code;
                    result <= stop_code;
                end else finish(stop_code);
            end
        end
    end

    logic [63:0] csr_q;
    logic mmio_response;
    logic [2:0] mmio_lane;
    logic [3:0] mmio_bytes;
    wire [63:0] selected_word = stage_q[64*mmio_lane +: 64];
    wire [63:0] read_word;
    genvar j;
    generate
        for (j = 0; j < 8; j = j + 1) begin : g_mmio_tail
            assign read_word[8*j +: 8] = j < mmio_bytes ? selected_word[8*j +: 8] : 8'b0;
        end
    endgenerate
    assign reg_rdata = mmio_response ? (stage_present[mmio_lane] ? read_word : 64'b0) : csr_q;

    always_ff @(posedge clk) begin
        reg_rvalid <= !reset && reg_read;
        mmio_response <= read_mmio;
        if (read_mmio) begin
            mmio_lane <= stage_index[2:0];
            mmio_bytes <= stage_word_bytes;
        end
        if (reset) csr_q <= 0;
        else if (reg_read) begin
            case (reg_addr)
                0: csr_q <= MAGIC;
                1: csr_q <= 64'(role_status);
                3: csr_q <= 64'(dma_mode);
                6: csr_q <= nonce_shadow[63:0];
                7: csr_q <= 64'(nonce_shadow[95:64]);
                8: csr_q <= src_addr;
                9: csr_q <= dst_addr;
                10: csr_q <= byte_count;
                11: csr_q <= dst_capacity;
                12: csr_q <= aad_addr;
                13: csr_q <= aad_count;
                14: csr_q <= host_addr;
                15: csr_q <= 64'(stage_index);
                17: csr_q <= 64'(result_n);
                18: csr_q <= 64'(result_crc);
                19: csr_q <= 64'(cycles);
                20: csr_q <= 64'(read_beats);
                21: csr_q <= 64'(write_beats);
                22: csr_q <= 64'(csr_rejection);
                default: csr_q <= 0;
            endcase
        end
    end
endmodule
