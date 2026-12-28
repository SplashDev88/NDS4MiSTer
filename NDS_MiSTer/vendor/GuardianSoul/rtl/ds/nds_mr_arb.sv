// Two clients on the main-RAM port (PSRAM, docs/phase2-integration.md,
// "3D"): the bus fabric (a: CPUs, DMA, sound; first) and the 3D polygon
// store (b, nds_g3d_store, at 0x400000 and up), taking turns when both
// wait. A request is held until ack;
// a read then returns four words (rvalid), and the port stays with its
// client until the fourth.
// B_BLK (core_top_ds STORE_BW): the store's requests may be blocks too (b_n8): an 8-word read (two records), or with
// b_we a block write of 8 words or, with b_w4, 4 (one record), its words handed over on b_wnext (nds_psram BW). The
// kind is taken when b is granted, so the store may change it after its ack while a read's words still come.
module nds_mr_arb #(
    parameter bit B_BLK = 1'b0,
    // 1: a request goes out in the clock it is granted, not the one after (a clock less for every main RAM access; its
    // address then passes the choice between the clients in the same clock)
    parameter bit FG = 1'b0,
    parameter bit A_N16 = 1'b0              // a's block read may be 64 bytes (a_n16 with a_n8: 16 words, nds_psram B16)
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        a_req,
    input  logic        a_we,
    input  logic [21:2] a_addr,
    input  logic [3:0]  a_be,
    input  logic [31:0] a_wdata,
    output logic        a_ack,
    output logic        a_rvalid,
    input  logic        a_n8,               // a 32-byte block (nds_fabric MR_BLOCK): 8 read words / mr_wnext writes
    input  logic        a_w4,               // with a_n8 and a_we: the block write is 4 words (nds_fabric A9_WG bit 1; else 0)
    input  logic        a_n16,              // A_N16: ... 64 bytes, held with a_n8 until the last word
    output logic        a_wnext,
    input  logic        b_req,
    input  logic        b_we,
    input  logic [22:2] b_addr,
    input  logic [31:0] b_wdata,
    input  logic        b_urg,              // the store's write queue is nearly full: b takes every other turn (plan-next §24 B)
    input  logic        b_n8,               // B_BLK: a block (8 read words; a block write with b_we)
    input  logic        b_w4,               // B_BLK: the block write is 4 words
    output logic        b_ack,
    output logic        b_rvalid,
    output logic        b_wnext,            // B_BLK: the block write's word on b_wdata is taken
    output logic        mr_req,
    output logic        mr_we,
    output logic [22:2] mr_addr,
    output logic [3:0]  mr_be,
    output logic [31:0] mr_wdata,
    input  logic        mr_ack,
    input  logic        mr_rvalid,
    output logic        mr_n8,
    output logic        mr_n16,
    output logic        mr_w4,              // B_BLK: a 4-word block write (nds_psram s_w4)
    input  logic        mr_wnext
);
    typedef enum logic [1:0] { O_NONE, O_A, O_B } own_t;
    own_t       own;
    logic [3:0] beat;
    logic       rd;                       // waiting for the read's words
    logic       last_a;
    wire        g_a = own == O_NONE && a_req && !(b_req && last_a && (!b_we || b_urg));   // granted at this edge
    wire        g_b = own == O_NONE && !g_a && b_req;
    wire        on_a = own == O_A || (FG && g_a), on_b = own == O_B || (FG && g_b);
    logic       b_n8_l, b_w4_l;           // B_BLK: b's request kind, from its grant
`ifdef MRARB_BN8_MUT
    wire sel_n8 = own == O_A && a_n8 || own == O_B && b_n8;          // deliberate bug: b's kind live, not from its grant
`else
    wire sel_n8 = on_a && a_n8 || own == O_B && b_n8_l || FG && g_b && B_BLK && b_n8;
`endif
    wire sel_n16 = A_N16 && on_a && a_n8 && a_n16;
    always_ff @(posedge clk) begin
        if (rst) begin own <= O_NONE; rd <= 1'b0; beat <= 4'd0; last_a <= 1'b0; b_n8_l <= 1'b0; b_w4_l <= 1'b0; end
        else if (own == O_NONE) begin
            if (g_a) begin own <= O_A; last_a <= 1'b1; end     // the store's writes wait in its queue behind the CPUs and DMA, unless it is nearly full
            else if (g_b) begin own <= O_B; last_a <= 1'b0; b_n8_l <= B_BLK && b_n8; b_w4_l <= B_BLK && b_w4; end
        end else if (!rd) begin
            if (mr_ack) begin
                if (mr_we) own <= O_NONE;
                else begin rd <= 1'b1; beat <= 4'd0; end
            end
        end else if (mr_rvalid) begin
            beat <= {A_N16 && (beat[3] ^ (&beat[2:0])), beat[2:0] + 3'd1};
            if (beat == (sel_n16 ? 4'd15 : sel_n8 ? 4'd7 : 4'd3)) begin rd <= 1'b0; own <= O_NONE; end
        end
    end
    wire sel_b = on_b;
    assign mr_n16  = sel_n16;
    assign mr_n8   = sel_n8;
    assign mr_w4   = sel_b ? (FG && g_b ? B_BLK && b_w4 : b_w4_l) : a_w4;
    assign a_wnext = own == O_A && !rd && mr_wnext;
    assign b_wnext = B_BLK && sel_b && !rd && mr_wnext;
    assign mr_req   = (on_a || on_b) && !rd;
    assign mr_we    = sel_b ? b_we : a_we;
    assign mr_addr  = sel_b ? b_addr : {1'b0, a_addr};
    assign mr_be    = sel_b ? 4'hF : a_be;
    assign mr_wdata = sel_b ? b_wdata : a_wdata;
    assign a_ack    = own == O_A && !rd && mr_ack;
    assign b_ack    = sel_b && !rd && mr_ack;
    assign a_rvalid = own == O_A && rd && mr_rvalid;
    assign b_rvalid = sel_b && rd && mr_rvalid;
endmodule
