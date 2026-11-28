`timescale 1ns/1ps

package rivet_a2_pkg;
    localparam int LEN_W = 18;
    localparam int LINE_W = 12;
    localparam int MAX_PLAIN = 131072;
    localparam int MAX_CODED = MAX_PLAIN + MAX_PLAIN/255 + 16;
    localparam int MAX_RECORD = 80 + MAX_CODED;
    localparam int STORE_LINES = (MAX_RECORD + 63)/64;
    localparam int BURST_LINES = 16;

    typedef logic [LEN_W-1:0] length_t;
    typedef logic [LINE_W-1:0] line_t;
    typedef enum logic [7:0] {
        OK, FORMAT, NO_KEY, AUTH, LZ4, CRC, TRANSPORT, TIMEOUT, CANCELLED
    } result_t;

    localparam logic [2047:0] AES_SBOX = {
        128'h637c777bf26b6fc53001672bfed7ab76, 128'hca82c97dfa5947f0add4a2af9ca472c0,
        128'hb7fd9326363ff7cc34a5e5f171d83115, 128'h04c723c31896059a071280e2eb27b275,
        128'h09832c1a1b6e5aa0523bd6b329e32f84, 128'h53d100ed20fcb15b6acbbe394a4c58cf,
        128'hd0efaafb434d338545f9027f503c9fa8, 128'h51a3408f929d38f5bcb6da2110fff3d2,
        128'hcd0c13ec5f974417c4a77e3d645d1973, 128'h60814fdc222a908846eeb814de5e0bdb,
        128'he0323a0a4906245cc2d3ac629195e479, 128'he7c8376d8dd54ea96c56f4ea657aae08,
        128'hba78252e1ca6b4c6e8dd741f4bbd8b8a, 128'h703eb5664803f60e613557b986c11d9e,
        128'he1f8981169d98e949b1e87e9ce5528df, 128'h8ca1890dbfe6426841992d0fb054bb16
    };

    function automatic logic [7:0] aes_sub(input logic [7:0] x);
        return AES_SBOX[{~x, 3'b000} +: 8];
    endfunction

    function automatic logic [7:0] aes_xtime(input logic [7:0] x);
        return {x[6:0], 1'b0} ^ (8'h1b & {8{x[7]}});
    endfunction

    function automatic logic [127:0] aes_next_key(input logic [127:0] key, input logic [7:0] rc);
        logic [31:0] a, b, c, d, g;
        {a, b, c, d} = key;
        g = {aes_sub(d[23:16]), aes_sub(d[15:8]), aes_sub(d[7:0]), aes_sub(d[31:24])}
            ^ {rc, 24'b0};
        return {a ^ g, a ^ b ^ g, a ^ b ^ c ^ g, (a ^ b) ^ (c ^ d) ^ g};
    endfunction

    function automatic logic [127:0] aes_sub_shift(input logic [127:0] x);
        for (int c = 0; c < 4; c++)
            for (int r = 0; r < 4; r++)
                aes_sub_shift[127-8*(4*c+r) -: 8] =
                    aes_sub(x[127-8*(4*((c+r)%4)+r) -: 8]);
    endfunction

    function automatic logic [127:0] aes_mix(input logic [127:0] x);
        logic [7:0] a, b, c, d;
        for (int col = 0; col < 4; col++) begin
            for (int row = 0; row < 4; row++) begin
                a = x[127-8*(4*col+row) -: 8];
                b = x[127-8*(4*col+(row+1)%4) -: 8];
                c = x[127-8*(4*col+(row+2)%4) -: 8];
                d = x[127-8*(4*col+(row+3)%4) -: 8];
                aes_mix[127-8*(4*col+row) -: 8] = b ^ c ^ d ^ aes_xtime(a ^ b);
            end
        end
    endfunction

    function automatic logic [127:0] swap128(input logic [127:0] x);
        for (int i = 0; i < 16; i++)
            swap128[8*i +: 8] = x[127-8*i -: 8];
    endfunction

    function automatic logic [95:0] swap96(input logic [95:0] x);
        for (int i = 0; i < 12; i++)
            swap96[8*i +: 8] = x[95-8*i -: 8];
    endfunction

    function automatic logic [15:0] keep16(input logic [4:0] n);
        return 16'hffff >> (5'd16 - n);
    endfunction

    function automatic logic [63:0] keep64(input logic [6:0] n);
        return 64'hffffffffffffffff >> (7'd64 - n);
    endfunction

    function automatic logic [127:0] mask128_be(input logic [127:0] x, input logic [4:0] n);
        for (int i = 0; i < 16; i++)
            mask128_be[127-8*i -: 8] = i < n ? x[127-8*i -: 8] : 8'b0;
    endfunction

    function automatic logic [511:0] mask512_le(input logic [511:0] x, input logic [6:0] n);
        for (int i = 0; i < 64; i++)
            mask512_le[8*i +: 8] = i < n ? x[8*i +: 8] : 8'b0;
    endfunction

    function automatic logic [6:0] line_bytes(input length_t remaining);
        return remaining >= 64 ? 7'd64 : remaining[6:0];
    endfunction

    function automatic logic [31:0] crc_zero(input logic [31:0] initial_crc, input int bits);
        logic [31:0] x;
        x = initial_crc;
        for (int i = 0; i < bits; i++)
            x = (x >> 1) ^ (32'h82f63b78 & {32{x[0]}});
        return x;
    endfunction

    function automatic logic [31:0] crc_unzero(input logic [31:0] initial_crc, input int bits);
        logic [31:0] x;
        x = initial_crc;
        // Bit 31 identifies the discarded low bit in the reflected recurrence.
        for (int i = 0; i < bits; i++)
            x = ((x ^ (32'h82f63b78 & {32{x[31]}})) << 1) | {31'b0, x[31]};
        return x;
    endfunction
endpackage
