`timescale 1ns/1ps

module tb_rivet_a1;
    logic clk = 0, ddr_clk = 0, pcie_clk = 0;
    always #5 clk = !clk;
    always #7 ddr_clk = !ddr_clk;
    always #6 pcie_clk = !pcie_clk;

    logic rst_n = 0, key_valid, key_ready, key_loaded, in_valid, in_ready, in_dir;
    logic out_valid, out_ready, out_dir, core_busy;
    logic [127:0] key_data, in_data, out_data;
    logic [7:0] in_tag, out_tag;
    rivet_a1_top core (
        .clk(clk), .rst_n(rst_n), .key_valid(key_valid), .key_ready(key_ready),
        .key_in(key_data), .key_loaded(key_loaded), .in_valid(in_valid), .in_ready(in_ready),
        .in_enc_dec(in_dir), .in_block(in_data), .in_tag_id(in_tag), .out_valid(out_valid),
        .out_ready(out_ready), .out_block(out_data), .out_tag_id(out_tag), .out_enc_dec(out_dir),
        .busy(core_busy), .err_unloaded_key()
    );

    logic rst = 1, ddr_rst = 1, pcie_rst = 1;
    logic reg_read, reg_write, reg_valid;
    logic [17:0] reg_addr;
    logic [63:0] reg_wdata, reg_rdata;
    logic [31:0] id, version, status, asl_id, asl_version, asl_status;
    logic ddr_ready = 1, ddr_read, ddr_write, ddr_rvalid;
    logic [25:0] ddr_address;
    logic [511:0] ddr_rdata, ddr_wdata;
    logic [6:0] ddr_burst;
    logic [63:0] ddr_byte_en;
    logic rdreq, rdack, rx_wren, rx_afull, wrreq, wrack, tx_rden, wrdone;
    logic [63:0] rdaddr, wraddr;
    logic [25:0] rdbytes, wrbytes;
    logic [255:0] rx_native, tx_native;
    SoftShell shell (
        .pcie_refclk(pcie_clk), .pcie_pinrst_n(!pcie_rst), .nic_refclk(1'b0), .tor_refclk(1'b0),
        .clk_100(clk), .rst_100(rst), .asl_id_out(asl_id), .asl_version_out(asl_version),
        .asl_status_out(asl_status), .role_id_out(id), .role_version_out(version),
        .role_status_out(status), .aslregA_read_in(reg_read), .aslregA_write_in(reg_write),
        .aslregA_addr_in(reg_addr), .aslregA_wrdata_in(reg_wdata),
        .aslregA_rddata_out(reg_rdata), .aslregA_rdvalid_out(reg_valid),
        .aslregB_read_in(1'b0), .aslregB_write_in(1'b0), .aslregB_addr_in('0), .aslregB_wrdata_in('0),
        .shellreg_rddata_in('0), .shellreg_rdvalid_in(1'b0), .asl_network_active_in(1'b0),
        .nic_clk(1'b0), .nic_rst(1'b1), .tor_clk(1'b0), .tor_rst(1'b1), .nic_rx_in('0), .tor_rx_in('0),
        .nic_rx_valid_in(1'b0), .nic_rx_error_in(1'b0), .nic_rx_fcs_error_in(1'b0), .nic_rx_fcs_valid_in(1'b0),
        .tor_rx_valid_in(1'b0), .tor_rx_error_in(1'b0), .tor_rx_fcs_error_in(1'b0), .tor_rx_fcs_valid_in(1'b0),
        .nic_tx_ready_in(1'b0), .tor_tx_ready_in(1'b0),
        .ammA_clk(ddr_clk), .ammA_rst(ddr_rst), .ammA_ready_in(ddr_ready),
        .ammA_read_out(ddr_read), .ammA_write_out(ddr_write), .ammA_address_out(ddr_address),
        .ammA_readdata_in(ddr_rdata), .ammA_writedata_out(ddr_wdata), .ammA_burstcount_out(ddr_burst),
        .ammA_byteenable_out(ddr_byte_en), .ammA_readdatavalid_in(ddr_rvalid),
        .ammB_clk(1'b0), .ammB_rst(1'b1), .ammB_ready_in(1'b0),
        .ammB_readdata_in('0), .ammB_readdatavalid_in(1'b0),
        .pcieA_clk(pcie_clk), .pcieA_rst(pcie_rst), .pcieB_clk(1'b0), .pcieB_rst(1'b1),
        .pcieA_intack_in(1'b0), .pcieB_intack_in(1'b0), .pcieA_intmax_in('0), .pcieB_intmax_in('0),
        .pcieA_intaux_read_in(1'b0), .pcieB_intaux_read_in(1'b0),
        .pcieA_wrreq_out(wrreq), .pcieA_wrack_in(wrack), .pcieA_wrbytes_out(wrbytes),
        .pcieA_wraddr_out(wraddr), .pcieA_wrdata_out(tx_native),
        .pcieA_wrdata_rden_in(tx_rden), .pcieA_wrdone_in(wrdone), .pcieB_wrack_in(1'b0),
        .pcieB_wrdata_rden_in(1'b0), .pcieB_wrdone_in(1'b0),
        .pcieA_rdreq_out(rdreq), .pcieA_rdack_in(rdack), .pcieA_rdbytes_out(rdbytes),
        .pcieA_rdaddr_out(rdaddr), .pcieA_rddata_in(rx_native),
        .pcieA_rddata_wren_in(rx_wren), .pcieA_rddata_afull_out(rx_afull),
        .pcieB_rdack_in(1'b0), .pcieB_rddata_in('0), .pcieB_rddata_wren_in(1'b0)
    );

    typedef struct packed {
        logic [127:0] key_bits, data, expected;
        logic direction;
        logic [7:0] tag;
    } aes_case_t;
    localparam logic [63:0] MAGIC = 64'h5249_5645_545f_4131;
    localparam logic [63:0] HOST_SRC = 'h8040, HOST_DST = 'h9100, DDR_SRC = 'h1c0, DDR_DST = 'h580;
    string suite, vector_path;
    bit failed, allow_ddr, allow_fetch, allow_send;
    int role_cycles, compared, role_rx, role_tx, native_rx, native_tx, ddr_reads, ddr_writes;
    int cycle_limit;
    logic [511:0] input_lines [2], readback_lines [2], expected_lines [2];
    logic [127:0] bulk_key;
    logic bulk_dir;
    int bulk_blocks;

    task automatic check(input bit condition, input string message);
        if (!condition && !failed) begin
            failed = 1;
            $display("FAIL %s role_cycle=%0d %s", suite, role_cycles, message);
            $finish;
        end
    endtask

    always @(posedge clk) begin
        role_cycles <= role_cycles + 1;
        if (cycle_limit > 0) check(role_cycles < cycle_limit, "simulated cycle limit exceeded");
        if (!rst) begin
            check(!shell.role_abort || shell.cpl_ready, "completion backpressured during DMA abort");
            if (shell.rx_valid && shell.rx_ready) begin
                check(shell.rx_keep == '1 && shell.rx_last == (role_rx % 4 == 3), "Role DMA RX keep/last");
                role_rx <= role_rx + 1;
            end
            if (shell.tx_valid && shell.tx_ready) begin
                check(shell.tx_keep == '1 && shell.tx_last == (role_tx % 4 == 3), "Role DMA TX keep/last");
                role_tx <= role_tx + 1;
            end
        end
    end
    always @(posedge ddr_clk) if (!ddr_rst) begin
        check(allow_ddr || !(ddr_read || ddr_write), "unexpected DDR request");
        if (ddr_ready && ddr_read) ddr_reads <= ddr_reads + 1;
        if (ddr_ready && ddr_write) ddr_writes <= ddr_writes + 1;
    end
    always @(posedge pcie_clk) if (!pcie_rst) begin
        check(allow_fetch || !rdreq, "unexpected native PCIe read request");
        check(allow_send || !wrreq, "unexpected native PCIe write request");
        if (rx_wren) native_rx <= native_rx + 1;
        if (tx_rden) native_tx <= native_tx + 1;
    end

    task automatic tick;
        @(posedge clk);
        #1;
    endtask

    task automatic core_reset;
        @(negedge clk);
        rst_n = 0;
        key_valid = 0;
        in_valid = 0;
        out_ready = 0;
        tick();
        check(!key_loaded && !out_valid && !in_ready && !core_busy, "core reset did not cancel state");
        @(negedge clk);
        rst_n = 1;
        repeat (12) begin
            tick();
            check(!key_loaded && !out_valid && !in_ready && key_ready, "stale key or result after reset");
        end
    endtask

    task automatic key_offer(input logic [127:0] value);
        @(negedge clk);
        in_valid = 1;
        key_valid = 1;
        key_data = value;
        #1;
        check(key_ready && !in_ready, "key must win simultaneous idle block/key offers");
        tick();
        check(!key_loaded && core_busy && !out_valid && !in_ready, "key not captured at K0");
        @(negedge clk);
        key_valid = 0;
        key_data = ~value;
    endtask

    task automatic load_key(input logic [127:0] value);
        key_offer(value);
        for (int k = 1; k < 10; k++) begin
            tick();
            check(!key_loaded && !in_ready && !key_ready && core_busy && !out_valid,
                  $sformatf("premature key/result/ready at K%0d", k));
        end
        tick();
        check(key_loaded && in_ready && key_ready && !out_valid && !core_busy, "key not available at K10");
    endtask

    task automatic block_offer(input aes_case_t vector);
        @(negedge clk);
        in_valid = 1;
        {in_dir, in_tag, in_data} = {vector.direction, vector.tag, vector.data};
        #1;
        check(in_ready, "block not accepted at B0");
        tick();
        check(!out_valid && !in_ready && core_busy, "wrong activity at B0");
        @(negedge clk);
        {in_dir, in_tag, in_data} = ~{vector.direction, vector.tag, vector.data};
    endtask

    task automatic compare_core(input string label_id, input aes_case_t vector, input bit inject);
        logic [127:0] observed;
        observed = out_data ^ (inject ? 128'd1 : 128'd0);
        if ({observed, out_dir, out_tag} != {vector.expected, vector.direction, vector.tag}) begin
            check(0, $sformatf("SCOREBOARD_MISMATCH %s expected=%032h/%1h/%02h observed=%032h/%1h/%02h",
                              label_id, vector.expected, vector.direction, vector.tag, observed, out_dir, out_tag));
        end else begin
            compared++;
            $display("COMPARED %s core role_cycle=%0d", label_id, role_cycles);
        end
    endtask

    task automatic await_result;
        for (int b = 1; b < 10; b++) begin
            tick();
            check(!out_valid && !in_ready && !key_ready && core_busy,
                  $sformatf("premature result or ready at B%0d", b));
        end
        tick();
        check(out_valid && !in_ready && core_busy, "result not available at B10");
    endtask

    task automatic run_core_case(input string label_id, input aes_case_t vector, input int stall_cycles,
                                 input bit inject);
        logic [136:0] held;
        block_offer(vector);
        await_result();
        compare_core(label_id, vector, inject);
        if (failed) return;
        held = {out_data, out_dir, out_tag};
        repeat (stall_cycles) begin
            tick();
            check(out_valid && !in_ready && !key_ready && {out_data, out_dir, out_tag} == held,
                  "stalled result/metadata or input ready changed");
        end
        @(negedge clk);
        out_ready = 1;
        #1;
        check(out_valid && !in_ready && !key_ready, "available before retirement edge");
        tick();
        check(!out_valid && in_ready && key_ready && !core_busy, "B11 retirement did not enable B12");
        out_ready = 0;
    endtask

    task automatic read_count(input int file_number, output int count);
        int fields;
        fields = $fscanf(file_number, "%d\n", count);
        check(fields == 1 && count > 0, "missing core vector count");
    endtask

    task automatic read_vector(input int file_number, output string label_id, output aes_case_t vector);
        logic [127:0] key_bits, data, expected;
        logic direction;
        logic [7:0] tag;
        int fields;
        fields = $fscanf(file_number, "%s %h %h %h %h %h\n", label_id, key_bits, data, direction, tag, expected);
        vector = {key_bits, data, expected, direction, tag};
        check(fields == 6, "malformed or truncated core vector");
    endtask

    task automatic read_single(input int file_number, output string label_id, output aes_case_t vector);
        int count;
        read_count(file_number, count);
        check(count == 1, "expected exactly one core vector");
        read_vector(file_number, label_id, vector);
    endtask

    task automatic core_suite(input int file_number, input bit inject);
        string label_id;
        aes_case_t vector;
        logic [127:0] last_key;
        int count;
        read_count(file_number, count);
        core_reset();
        @(negedge clk);
        in_valid = 1;
        repeat (3) begin
            tick();
            check(!in_ready && !out_valid && !core_busy, "block accepted without loaded key");
        end
        for (int i = 0; i < count && !failed; i++) begin
            read_vector(file_number, label_id, vector);
            if (!key_loaded || vector.key_bits != last_key) load_key(vector.key_bits);
            last_key = vector.key_bits;
            run_core_case(label_id, vector, compared % 3 == 1 ? 7 : 0, inject && compared == 0);
            if (inject) return;
        end
        check(compared > 0, "no core vectors compared");
    endtask

    task automatic reset_suite(input int file_number);
        aes_case_t vector;
        string label_id;
        read_single(file_number, label_id, vector);
        core_reset();
        key_offer(vector.key_bits);
        repeat (4) tick();
        core_reset();
        load_key(vector.key_bits);
        block_offer(vector);
        repeat (4) tick();
        core_reset();
        load_key(vector.key_bits);
        block_offer(vector);
        await_result();
        core_reset();
        load_key(vector.key_bits);
        run_core_case(label_id, vector, 0, 0);
    endtask

    task automatic csr(input logic [17:0] addr, input bit read_enable, input bit write_enable,
                       input logic [63:0] value);
        bit previous_valid;
        logic [63:0] previous_data;
        @(negedge clk);
        {previous_valid, previous_data} = {reg_valid, reg_rdata};
        {reg_addr, reg_read, reg_write, reg_wdata} = {addr, read_enable, write_enable, value};
        #1;
        check({reg_valid, reg_rdata} == {previous_valid, previous_data}, "unregistered CSR read response");
        tick();
        check(reg_valid == read_enable, $sformatf("CSR %05h response valid did not track read age", addr));
        {reg_read, reg_write} = '0;
    endtask

    task automatic wr(input logic [17:0] addr, input logic [63:0] value);
        csr(addr, 0, 1, value);
    endtask

    task automatic expect_reg(input logic [17:0] addr, input logic [63:0] value);
        csr(addr, 1, 0, '0);
        check(reg_rdata == value, $sformatf("CSR %05h expected=%016h observed=%016h", addr, value, reg_rdata));
    endtask

    task automatic wait_bits(input logic [31:0] mask, input logic [31:0] value);
        while ((status & mask) != value && !failed) tick();
    endtask

    task automatic shell_reset;
        repeat (12) tick();
        @(negedge ddr_clk);
        ddr_rst = 0;
        @(negedge pcie_clk);
        pcie_rst = 0;
        @(negedge clk);
        rst = 0;
        wait_bits(32'h1c0, 32'h1c0);
    endtask

    task automatic csr_key(input logic [127:0] value);
        wr(10, value[63:0]);
        wr(11, value[127:64]);
        wr(3, 1);
        check(status[0] && status[2] && !status[8], "load key not pending after command");
        tick();
        check(!status[0] && status[2], "accepted key not marked busy");
        wait_bits(32'h106, 32'h102);
    endtask

    task automatic csr_suite(input int file_number);
        aes_case_t vector;
        string label_id;
        read_single(file_number, label_id, vector);
        shell_reset();
        check({asl_version, asl_id, asl_status} == {version, id, status}
              && {version, id} == 64'h00020000_00025241, "SoftShell identity/status mismatch");
        expect_reg(0, MAGIC);
        expect_reg(1, 64'h00020000_00025241);
        expect_reg(63, 64'h8926_fc9c_4e62_56d9);
        expect_reg(18'h20000, 64'h8926_fc9c_4e62_56d9);
        expect_reg(18'h20001, 65536);
        expect_reg(18'h20002, 64);
        expect_reg(18'h20003, 128);
        expect_reg(15, 0);
        csr(4, 1, 1, 64'h1234);
        check(reg_rdata == 0, "coincident CSR write visible before subsequent read");
        expect_reg(4, 64'h1234);
        wr(3, 3);
        expect_reg(23, 1);
        wr(3, 2);
        expect_reg(23, 3);
        wr(3, 16);
        csr_key(vector.key_bits);
        check(status[1] && !status[4], "key load status");
        expect_reg(22, 10);
        wr(9, {63'b0, vector.direction});
        wr(12, vector.data[63:0]);
        wr(13, vector.data[127:64]);
        wr(14, {56'b0, vector.tag});
        wr(3, 2);
        check(status[0] && status[2], "direct command not pending");
        wr(14, {56'b0, ~vector.tag});
        expect_reg(23, 2);
        expect_reg(14, {56'b0, vector.tag});
        wait_bits(32'h1c, 32'h18);
        check(!status[8], "new command ready with held result");
        wr(3, 2);
        expect_reg(23, 6);
        wr(3, 16);
        check(status[3] && status[1] && !status[4] && !status[5], "clear changed held result or key");
        repeat (5) tick();
        expect_reg(16, vector.expected[63:0]);
        expect_reg(17, vector.expected[127:64]);
        expect_reg(18, {54'b0, 1'b1, vector.direction, vector.tag});
        expect_reg(19, 1);
        expect_reg(20, 0);
        expect_reg(21, 0);
        expect_reg(22, 10);
        compared++;
        $display("COMPARED %s csr role_cycle=%0d", label_id, role_cycles);
        wr(3, 4);
        check(status[8] && !status[3], "direct result not retired");
        expect_reg(18, 0);
        wr(3, 32);
        expect_reg(0, MAGIC);
        check(!status[1] && !status[3], "soft reset left key/result");
    endtask

    task automatic fetch_request(input logic [63:0] address);
        allow_fetch = 1;
        do @(negedge pcie_clk); while (!rdreq && !failed);
        repeat (4) begin
            check(rdreq && rdaddr == address && rdbytes == 64 && !rx_afull, "stalled native PCIe read command");
            @(negedge pcie_clk);
        end
    endtask

    task automatic fetch_payload(input logic [511:0] payload);
        rdack = 1;
        rx_wren = 1;
        rx_native = payload[255:0];
        @(negedge pcie_clk);
        {rdack, rx_wren} = '0;
        allow_fetch = 0;
        repeat (3) @(negedge pcie_clk);
        check(!rx_afull, "PCIe RX became full inside reserved line");
        rx_wren = 1;
        rx_native = payload[511:256];
        @(negedge pcie_clk);
        rx_wren = 0;
    endtask

    task automatic ddr_command(input logic [25:0] address, input bit write_not_read, input logic [511:0] payload);
        check({ddr_write, ddr_read} == {write_not_read, !write_not_read}
              && ddr_address == address && ddr_burst == 1 && ddr_byte_en == '1,
              $sformatf("DDR command expected line=%07h write=%b; got line=%07h read/write=%b%b burst=%d be=%h",
                         address, write_not_read, ddr_address, ddr_read, ddr_write, ddr_burst, ddr_byte_en));
        if (write_not_read)
            check(ddr_wdata == payload,
                  $sformatf("DDR write payload line=%07h expected=%0128h observed=%0128h", address, payload, ddr_wdata));
    endtask

    task automatic ddr_exchange(input logic [25:0] address, input logic [511:0] payload,
                                input logic [511:0] readback, input bit same_edge);
        allow_ddr = 1;
        ddr_ready = 0;
        do @(negedge ddr_clk); while (!ddr_write && !ddr_read && !failed);
        repeat (3) begin
            ddr_command(address, 1, payload);
            @(negedge ddr_clk);
        end
        ddr_command(address, 1, payload);
        ddr_ready = 1;
        @(negedge ddr_clk);
        ddr_ready = 0;
        repeat (3) begin
            ddr_command(address, 0, '0);
            @(negedge ddr_clk);
        end
        ddr_command(address, 0, '0);
        ddr_rdata = same_edge ? readback : ~readback;
        ddr_rvalid = same_edge;
        ddr_ready = 1;
        @(negedge ddr_clk);
        ddr_rvalid = 0;
        allow_ddr = 0;
    endtask

    task automatic delayed_return(input logic [511:0] payload);
        repeat (43) @(negedge ddr_clk);
        ddr_rdata = payload;
        ddr_rvalid = 1;
        @(negedge ddr_clk);
        ddr_rvalid = 0;
    endtask

    task automatic send_line(input logic [63:0] address, input logic [511:0] payload);
        allow_send = 1;
        do @(negedge pcie_clk); while (!wrreq && !failed);
        repeat (4) begin
            check(wrreq && wraddr == address && wrbytes == 64 && tx_native == payload[255:0],
                  $sformatf("stalled PCIe TX address=%016h expected_low=%064h observed_low=%064h",
                            address, payload[255:0], tx_native));
            @(negedge pcie_clk);
        end
        wrack = 1;
        tx_rden = 1;
        @(negedge pcie_clk);
        {wrack, tx_rden} = '0;
        allow_send = 0;
        repeat (4) begin
            check(tx_native == payload[511:256], $sformatf("PCIe TX upper expected=%064h observed=%064h",
                                                         payload[511:256], tx_native));
            @(negedge pcie_clk);
        end
        tx_rden = 1;
        @(negedge pcie_clk);
        tx_rden = 0;
        repeat (12) begin
            check(status[2] && !status[4], "bulk retired before native completion");
            @(negedge pcie_clk);
        end
        wrdone = 1;
        @(negedge pcie_clk);
        wrdone = 0;
    endtask

    task automatic configure_bulk;
        wr(4, 64'(bulk_blocks));
        wr(5, HOST_SRC);
        wr(6, HOST_DST);
        wr(7, DDR_SRC);
        wr(8, DDR_DST);
        wr(9, {63'b0, bulk_dir});
        wr(14, 255);
    endtask

    task automatic run_bulk;
        int lines, saved_dr, saved_dw, saved_rx, saved_tx, saved_nr, saved_nt;
        logic [31:0] ddr_beats, role_beats;
        lines = (bulk_blocks + 3) / 4;
        {saved_dr, saved_dw, saved_rx, saved_tx, saved_nr, saved_nt} =
            {ddr_reads, ddr_writes, role_rx, role_tx, native_rx, native_tx};
        ddr_beats = 2 * lines;
        role_beats = 4 * lines;
        csr_key(bulk_key);
        configure_bulk();
        wr(3, 8);
        check(status[0] && status[2], "bulk not pending");
        for (int i = 0; i < lines; i++) begin
            fetch_request(HOST_SRC + 64'(64*i));
            fetch_payload(input_lines[i]);
            ddr_exchange(26'(DDR_SRC >> 6) + 26'(i), input_lines[i], readback_lines[i], i % 2 == 0);
            if (i % 2 != 0) delayed_return(readback_lines[i]);
            ddr_exchange(26'(DDR_DST >> 6) + 26'(i), expected_lines[i], expected_lines[i], i % 2 != 0);
            if (i % 2 == 0) delayed_return(expected_lines[i]);
            send_line(HOST_DST + 64'(64*i), expected_lines[i]);
            compared += bulk_blocks - i*4 < 4 ? bulk_blocks - i*4 : 4;
            $display("COMPARED %s/line%0d bulk role_cycle=%0d", suite, i, role_cycles);
        end
        wait_bits(32'h4, 0);
        check(status[5] && !status[4] && !status[3], "local completion incorrectly certified host visibility");
        expect_reg(23, 9);
        expect_reg(19, 64'(bulk_blocks));
        expect_reg(20, {ddr_beats, ddr_beats});
        expect_reg(21, {role_beats, role_beats});
        csr(22, 1, 0, '0);
        check(reg_rdata > 0, "zero bulk elapsed cycles");
        check(ddr_reads - saved_dr == 2*lines && ddr_writes - saved_dw == 2*lines &&
              role_rx - saved_rx == 4*lines && role_tx - saved_tx == 4*lines &&
              native_rx - saved_nr == 2*lines && native_tx - saved_nt == 2*lines,
              "observable transport beat count did not match telemetry");
        $display("TRANSPORT blocks=%0d ddr_read=%0d ddr_write=%0d role_rx_128=%0d role_tx_128=%0d native_rx_256=%0d native_tx_256=%0d elapsed=%0d changed_source_readback=%0d",
                 bulk_blocks, ddr_beats, ddr_beats, role_beats, role_beats, 2*lines, 2*lines, reg_rdata,
                 input_lines[0] != readback_lines[0]);
    endtask

    task automatic rejects_suite;
        logic [17:0] addresses [12];
        logic [63:0] values [12];
        addresses = '{4, 4, 5, 6, 7, 8, 6, 8, 5, 8, 9, 14};
        values = '{0, 1048577, HOST_SRC+1, HOST_DST+32, DDR_SRC+1, DDR_DST+32,
                   HOST_SRC+64, DDR_SRC+64, 64'hffff_ffff_ffff_ffc0, 64'h7fff_ffc0, 2, 256};
        csr_key(bulk_key);
        for (int i = 0; i < 12; i++) begin
            configure_bulk();
            wr(4, 5);
            wr(addresses[i], values[i]);
            wr(3, 8);
            wait_bits(32'h4, 0);
            expect_reg(23, 4);
            check(!status[4] && status[5], "invalid descriptor asserted done or lost error");
            wr(3, 16);
            expect_reg(23, 0);
        end
        check(ddr_reads == 0 && ddr_writes == 0 && native_rx == 0 && native_tx == 0,
              "invalid descriptor reached transport");
    endtask

    task automatic start_abort_case;
        csr_key(bulk_key);
        configure_bulk();
        wr(3, 8);
        fetch_request(HOST_SRC);
    endtask

    task automatic clean_after_abort(input logic [63:0] error_code);
        expect_reg(0, MAGIC);
        expect_reg(23, error_code);
        expect_reg(19, 0);
        expect_reg(20, 0);
        expect_reg(21, 0);
        expect_reg(22, 0);
        check(!(status[0] || status[1] || status[2] || status[3] || status[4]), "old epoch left work or result");
    endtask

    task automatic abort_suite;
        logic [511:0] old_payload;
        old_payload = ~input_lines[0];
        start_abort_case();
        wr(3, 32);
        check(!status[6], "PCIe epoch not drained before advertising ready");
        fetch_payload(old_payload);
        wait_bits(32'h140, 32'h140);
        clean_after_abort(0);

        start_abort_case();
        fetch_payload(old_payload);
        ddr_exchange(26'(DDR_SRC >> 6), old_payload, old_payload, 0);
        wr(3, 32);
        check(!status[6], "DDR epoch not drained before advertising ready");
        delayed_return(old_payload);
        wait_bits(32'h140, 32'h140);
        clean_after_abort(0);

        start_abort_case();
        @(negedge pcie_clk);
        pcie_rst = 1;
        allow_fetch = 0;
        wait_bits(32'h24, 32'h20);
        clean_after_abort(7);
        @(negedge pcie_clk);
        pcie_rst = 0;
        wait_bits(32'h140, 32'h140);
        wr(3, 16);
        run_bulk();
    endtask

    task automatic read_transport(input int file_number);
        int fields;
        fields = $fscanf(file_number, "%h %h %d\n", bulk_key, bulk_dir, bulk_blocks);
        check(fields == 3 && bulk_blocks >= 1 && bulk_blocks <= 8, "malformed bulk header");
        for (int i = 0; i < (bulk_blocks + 3) / 4 && i < 2; i++) begin
            fields = $fscanf(file_number, "%h %h %h\n", input_lines[i], readback_lines[i], expected_lines[i]);
            check(fields == 3, "malformed bulk line");
        end
    endtask

    initial begin
        int file_number;
        check($value$plusargs("case=%s", suite), "missing case");
        check($value$plusargs("vectors=%s", vector_path), "missing vectors");
        check($value$plusargs("cycle_limit=%d", cycle_limit) && cycle_limit > 0, "missing cycle limit");
        file_number = $fopen(vector_path, "r");
        check(file_number != 0, "could not open vectors");
        case (suite)
            "core_frozen", "core_seeded", "negative": core_suite(file_number, suite == "negative");
            "core_reset": reset_suite(file_number);
            "csr": csr_suite(file_number);
            "pilot", "bulk_single", "bulk_full", "rejects", "abort": begin
                read_transport(file_number);
                shell_reset();
                if (suite == "abort") abort_suite();
                else if (suite == "rejects") rejects_suite();
                else run_bulk();
            end
            default: check(0, "unknown suite");
        endcase
        $fclose(file_number);
        if (!failed)
            $display("PASS %s role_cycles=%0d compared=%0d", suite, role_cycles, compared);
        $finish;
    end
endmodule
