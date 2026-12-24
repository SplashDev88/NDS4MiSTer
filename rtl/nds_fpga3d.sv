// SPDX-License-Identifier: GPL-3.0-only
// Experimental pipelined DS scanline rasterizer with two-layer AA and alpha blending. See tools/fpga3d/abi.h.
// All addresses are physical 64-bit DDR word addresses. Commands and textures
// are immutable until completion. This block never writes cartridge memory.
module nds_fpga3d #(
 parameter integer POLL_CYCLES=16384,
 parameter bit ENABLE_SEGMENTED_EXPERIMENT=0,
 parameter integer TEX_CACHE_INDEX_BITS=8,
 parameter bit TEX_CACHE_XOR_INDEX=0,
 parameter bit ENABLE_TEXTURE_HASH_EXPERIMENT=0
)(
 input logic clk, reset, enable,
 input logic [31:0] session,
 output logic rd,wr,
 output logic [7:0] burst,
 output logic [28:0] addr,
 output logic [63:0] din,
 output logic [7:0] be,
 input logic busy,
 input logic [63:0] dout,
 input logic dout_ready,accepted
);
 localparam [28:0] MB=29'h07f90000,CM=29'h07f90200,OUT=29'h07fa0000;
 localparam [31:0] MAGIC=32'h38443346;
 localparam integer TEX_CACHE_WORDS=1<<TEX_CACHE_INDEX_BITS;
 localparam integer TEX_CACHE_ENTRY_BITS=82-TEX_CACHE_INDEX_BITS;
 initial begin
  if(TEX_CACHE_INDEX_BITS<8 || TEX_CACHE_INDEX_BITS>11)
   $error("Texture cache index width must be8..11");
  if(ENABLE_TEXTURE_HASH_EXPERIMENT && !ENABLE_SEGMENTED_EXPERIMENT)
   $error("Hash capability includes segmented transport support");
 end
 localparam [31:0] SEGMENTED_MAGIC=32'h41443346;
 // F3DB requests retain the F3D8 arena/count contract and select hashing
 // for this job only. F3DB readiness also guarantees F3D8 and F3DA support.
 localparam [31:0] HASHED_MAGIC=32'h42443346;
 localparam [31:0] TILED_MAGIC=32'h44443346;
 localparam [31:0] READY_MAGIC=ENABLE_TEXTURE_HASH_EXPERIMENT?TILED_MAGIC:
     ENABLE_SEGMENTED_EXPERIMENT?SEGMENTED_MAGIC:MAGIC;
 typedef enum logic[5:0] {INIT,INIT_WAIT,READY,POLL_DELAY,POLL,POLL_WAIT,
 HEADER,HEADER_WAIT,PARAM,PARAM_WAIT,AVAILABLE,REFILL_DELAY,REFILL,REFILL_WAIT,FETCH,FETCH_WAIT,CMD_LOAD_FIRST,CMD_LOAD,UNPACK,DECODE,CLEAR_LINE,
 TEX_READ,TEX_WAIT,
 FLUSH_LOAD,FLUSH_WAIT,FLUSH_WRITE,NEXT_COMMAND,COMPLETE,CACHE_CLEAR,PIPE_RUN,RESOLVE_RUN,
 STENCIL_READ,STENCIL_WAIT,SEED_READ,SEED_WRITE,DUMP_READ,DUMP_PACK,DUMP_WRITE,
 RESOLVE_START,EDGE_READ,EDGE_CENTER,EDGE_NEIGHBOR,EDGE_APPLY,
 PALETTE_READ,PALETTE_WAIT} state_t;
 state_t state;
 logic [31:0] cmd[0:31];
 logic [8:0] stencil_index;
 logic [63:0] stencil_output_word;
 wire [1:0] stencil_dump_value;
 // The descriptor buffer holds both an initial cache load and a prefetched
 // command. Decode it directly so expanded cmd fields never store raw bits.
 logic [63:0] next_descriptor[0:7];
 wire [511:0] packed_command;
 genvar packed_word;
 generate for(packed_word=0;packed_word<8;packed_word=packed_word+1)begin: pack_bus
 assign packed_command[64*packed_word+:64]=next_descriptor[packed_word];
 end endgenerate
 logic [31:0] seq,seen,status,epoch;
 // F3D8 retains its 8128-command limit. Experimental F3DA concatenates the
 // existing padded arena with an aligned free texture tail (at most 16383).
 // All producer counts and addresses are validated before truncation.
 logic [13:0] count,index;
 logic segmented_frame,tiled_frame;
 logic hashed_frame;
 logic [31:0] texture_end;
 logic [15:0] command_slot_base;
 logic command_padded;
 logic [13:0] capacity;
 logic producer_final;
 wire [31:0] param_base=dout[63:32];
 wire param_device=param_base==32'h3fc81000;
 wire param_padded=param_base==32'h3fe31000;
 wire param_wc=param_base>=32'h3fd40000 && param_base<32'h3fe00000 && param_base[5:0]==0;
 wire param_segmented=param_base>=32'h3fd40000 && param_base<=32'h3fe00000 && param_base[5:0]==0;
 // A valid WC range contains at most 768 KiB / 64 = 12288 slots.
 // Reject using the full original address before using these bounded fields.
 wire [13:0] param_space=14'((32'h3fe00000-param_base)>>6);
 wire [31:0] canonical_base={10'h0ff,param_base[21:6],6'd0};
 wire [14:0] segment_space={1'b0,param_space}+15'd8128;
 wire [13:0] param_capacity=segmented_frame?(segment_space>16383?14'd16383:segment_space[13:0]):
      (param_device || param_padded)?14'd8128:(param_space>8128?14'd8128:14'(param_space));
 // The first 64 slots belong to telemetry. Every following group of 1024
 // slots is in the next plane's padding, never its 192 visible rows.
 // All accepted command storage lies in the same 4 MiB physical window.
 // Bias the linear tail base once per frame, keeping only 64-byte slot bits.
 // This shares one bounded 16-bit adder between legacy and segmented fetches
 // instead of selecting between two full address adders on every request.
 wire [12:0] padded_slot=index[12:0]+13'd64;
 wire [28:0] padded_address={11'h1ff,padded_slot[12:10],2'b11,padded_slot[9:0],3'd0};
 wire [15:0] linear_slot=command_slot_base+{2'b0,index};
 wire command_is_padded=command_padded && (!segmented_frame || index<14'd8128);
 wire [28:0] command_address=command_is_padded?padded_address:{10'h0ff,linear_slot,3'd0};
 logic [15:0] poll;
 logic [3:0] beat;
 // Use the two M10Ks released by the short scaler/audio delay chains.
 // The existing enabled synchronous read retains its one-cycle latency.
 (* ramstyle="M10K" *) logic [63:0] command_cache[0:127];
 logic [63:0] command_cache_q;
 logic [4:0] cached_commands;
 logic [3:0] cache_slot;
 logic [6:0] cache_fill_beat,cache_last_beat;
 logic descriptor_loading;
 wire request_ready=!busy && !descriptor_loading;
 wire write_accepted=accepted && !descriptor_loading;
 // The first eight returned beats form one complete descriptor. While the
 // rest arrive, slots strictly below the write cursor can be read safely.
 wire [3:0] filled_slots=cache_fill_beat[6:3];
 wire current_slot_ready=!descriptor_loading || cache_slot<filled_slots;
 wire [3:0] next_slot=cache_slot+4'd1;
 wire next_slot_ready=!descriptor_loading || next_slot<filled_slots;
 // Keep each read inside one 4 KiB page even when the WC arena begins at
 // an arbitrary 64-byte boundary. Never prefetch an unpublished record.
 // Derive the page from the selected physical segment, including an arbitrary
 // 64-byte texture-tail offset. The 8128 seam is itself a page boundary.
 wire [5:0] command_page_index=command_is_padded?index[5:0]:linear_slot[5:0];
 wire [6:0] page_commands=7'd64-{1'b0,command_page_index};
 wire [4:0] fetch_limit=page_commands>16?5'd16:page_commands[4:0];
 wire [4:0] fetch_commands=count-index>fetch_limit?fetch_limit:5'(count-index);
 wire [7:0] fetch_words={fetch_commands,3'b0};

 logic next_active,next_ready;
 logic [3:0] next_step;
 wire next_start=state==DECODE && cached_commands>1 && next_slot_ready;
 wire normal_read=state==CMD_LOAD_FIRST || (state==CMD_LOAD && beat<7);
 wire cache_read_en=normal_read || next_start || (next_active && next_step<8) || state==SEED_READ;
 wire [6:0] cache_normal_addr=state==CMD_LOAD_FIRST?{cache_slot,3'd0}:
                             {cache_slot,3'd0}+7'(beat)+7'd1;
 wire [6:0] cache_next_addr={next_slot,3'd0}+(next_start?7'd0:7'(next_step));
 wire [6:0] cache_read_addr=state==SEED_READ?{1'b0,stencil_index[8:3]}:normal_read?cache_normal_addr:cache_next_addr;
 always_ff @(posedge clk)begin
  if((descriptor_loading || state==STENCIL_WAIT) && dout_ready)command_cache[cache_fill_beat]<=dout;
  // The arbiter retains an accepted read through enable loss. Consume its
  // final beat before the next session can issue a mailbox or stencil read.
  if(reset)begin descriptor_loading<=0;cache_fill_beat<=0;cache_last_beat<=0;end
  else if(descriptor_loading && dout_ready)begin
   if(cache_fill_beat==cache_last_beat)descriptor_loading<=0;
   else cache_fill_beat<=cache_fill_beat+1'b1;
  end else if(enable && state==FETCH && request_ready)begin
   descriptor_loading<=1;cache_fill_beat<=0;cache_last_beat<=fetch_words-1'b1;
  end else if(state==STENCIL_READ && request_ready)cache_fill_beat<=0;
  else if(state==STENCIL_WAIT && dout_ready)cache_fill_beat<=cache_fill_beat+1'b1;
  if(cache_read_en)command_cache_q<=command_cache[cache_read_addr];
  if(reset || !enable || state==UNPACK || state==FETCH ||
     (state==NEXT_COMMAND && !next_ready))begin
   next_active<=0;next_ready<=0;next_step<=0;
  end else begin
   if(state==CMD_LOAD || (next_active && !next_start))
    next_descriptor[state==CMD_LOAD?beat[2:0]:3'(next_step-1'b1)]<=command_cache_q;
   if(next_start)begin
    next_active<=1;next_step<=1;
   end else if(next_active)begin
    if(next_step==8)begin next_active<=0;next_ready<=1;end
    else next_step<=next_step+1'b1;
   end
  end
 end
 logic [8:0] x,last,dx,line_y,flush_x;
 wire [9:0] span_width=cmd[3][9:0];
 logic line_open,flush_inflight;
 logic coverage_valid;
 wire [6:0] flush_read=(state==FLUSH_WRITE && write_accepted)?flush_x[7:1]+7'd1:flush_x[7:1];
 wire [63:0] flush_pair;
 logic [31:0] line_config,fog_color,fog_offset;
 logic [3:0] fog_shift;
 logic [271:0] fog_table;
 logic fog_configured;
 logic edge_configured;
 logic [1:0] toon_configured;
 logic [511:0] toon_table;
 logic [127:0] edge_table;
 logic [31:0] edge_border_attr,edge_border_depth;
 logic [1:0] render_bank,output_bank,edge_bank,edge_phase;
 logic [8:0] output_y;
 logic [31:0] row_config[0:2],output_config;
 logic [8:0] row_first[0:2],row_end[0:2],output_first,output_end;
 wire [8:0] command_first=cmd[2][31]?cmd[2][8:0]:9'd0;
 wire [8:0] command_end=cmd[2][31]?cmd[2][24:16]:9'd256;
 wire output_active=state==RESOLVE_START || state==RESOLVE_RUN ||
     state==EDGE_READ || state==EDGE_CENTER || state==EDGE_NEIGHBOR || state==EDGE_APPLY ||
     state==FLUSH_LOAD || state==FLUSH_WAIT || state==FLUSH_WRITE;
 wire [31:0] pixel_config=output_active?output_config:line_config;
 function automatic [1:0] next_bank(input logic [1:0] b);next_bank=b==2?2'd0:b+2'd1;endfunction
 function automatic [1:0] prev_bank(input logic [1:0] b);prev_bank=b==0?2'd2:b-2'd1;endfunction
 logic [7:0] edge_x;
 wire [31:0] edge_attr,edge_depth,edge_color;
 logic [31:0] edge_center_attr,edge_center_depth,edge_center_color;
 logic edge_hit,edge_left_hit;
 // After the first center, the previous center still holds the left ID
 // and depth. Edge writes affect neither. A partial row must actually
 // read its first left neighbor, even if its x coordinate isn't zero.
 wire need_left_read=(x==output_first);
 wire edge_border=(edge_phase==0 && x==255) || (edge_phase==1 && x==0) ||
     (edge_phase==2 && output_y==0) || (edge_phase==3 && output_y==191);
 wire [31:0] neighbor_attr=edge_border?edge_border_attr:edge_attr;
 wire [31:0] neighbor_depth=edge_border?edge_border_depth:edge_depth;
 wire [15:0] edge_rgb555=edge_table[16*int'(edge_center_attr[29:27])+:16];
 function automatic [5:0] expand5(input logic [4:0] c);expand5={c,1'b0}+6'(c!=0);endfunction
 wire [31:0] edge_result={edge_center_color[31:24],2'd0,expand5(edge_rgb555[14:10]),
     2'd0,expand5(edge_rgb555[9:5]),2'd0,expand5(edge_rgb555[4:0])};
 always_comb begin
  edge_bank=output_bank;edge_x=x[7:0];
  // A single synchronous read serves both cases. For an unmarked pixel
  // it fetches the next center. Otherwise it fetches the right neighbor.
  // The selector never depends on the attribute RAM output.
  if(state==EDGE_CENTER || state==EDGE_APPLY)edge_x=x[7:0]+8'd1;
  else if(state==EDGE_NEIGHBOR)case(edge_phase)
   0:if(need_left_read)edge_x=x[7:0]-8'd1;
     else edge_bank=prev_bank(output_bank);
   1:edge_bank=prev_bank(output_bank);
   2:edge_bank=next_bank(output_bank);
   // Fetch the next center alongside the last neighbor comparison.
   default:edge_x=x[7:0]+8'd1;
  endcase
 end
 // In both cases x+1 is already being read. Never consume the speculative
 // result past the right boundary, including a clipped or single-pixel row.
 task automatic advance_edge_pixel;
  begin
   if(x+9'd1==output_end)begin
    x<=output_first;
    state<=(output_config[4] || output_config[7])?RESOLVE_RUN:FLUSH_LOAD;
   end else begin x<=x+1'b1;state<=EDGE_CENTER;end
  end
 endtask
 logic [1:0] resolve_mode;
 wire pixels_pending,p_depth_pass,top_fog_possible;
 // The lower layer can still contribute when AA is enabled.
 wire [31:0] completed_config=line_config &
     ((line_config[4] || top_fog_possible)?32'hffffffff:32'hffffff7f);
 // The descriptor is immutable until the last pixel drains.
 // Read invariant coefficients directly, retaining only accumulators.
 wire [15:0] w0=cmd[4][15:0],w1=cmd[4][31:16];
 logic signed [31:0] av[0:4],delta[0:4];
 logic [15:0] rems[0:4];
 logic [16:0] sums[0:4];
 logic [17:0] reduced[0:4];
 logic [13:0] zsum;
 logic [12:0] zrem;
 wire [12:0] zrstep=cmd[7][28:16];
 logic signed [31:0] zlinear;
 wire signed [31:0] zstep=$signed(cmd[6]);
 // The full-span validation in DECODE proves all texture words
 // lie within 3fd40000..3fdfffff. Keep byte bits 19:3 through the
 // sampler and restore the fixed prefix at the read port.
 logic [16:0] tex_addr;

 // Pipelined opaque path; descriptors remain constant until the span drains.
 logic [13:0] p_valid;
 // Decode proves dx < span_width <= 256 for each valid pixel.
 // Thus numerator <= denominator <= 256 * 65535. After subtracting
 // one divisor, each remainder fits 24 bits. Shift it for the next
 // fractional bit rather than carrying eight trailing zeros.
 logic [23:0] p_rem[0:9];
 logic [23:0] p_den[0:9];
 wire [25:0] trial_rem[1:9];
 wire [24:0] numerator[1:9];
 assign numerator[1]={1'b0,p_rem[0]};
 genvar bitstage;
 generate for(bitstage=1;bitstage<=9;bitstage=bitstage+1)begin: divide_step
  if(bitstage>1)assign numerator[bitstage]={p_rem[bitstage-1],1'b0};
  assign trial_rem[bitstage]={1'b0,numerator[bitstage]} -
      {2'b0,p_den[bitstage-1]};
 end endgenerate
 wire [8:0] divide_enabled;
 logic [8:1] divide_pipe;
 assign divide_enabled={divide_pipe,(!cmd[2][0] || cmd[2][1]) && p_den[0]!=0};
 logic [8:0] p_f[0:9];
 logic [7:0] p_x[10:13];
 // The validated span is contiguous. Advance the output coordinate
 // with the same enable and valid bit as linear depth and color.
 logic [7:0] output_x;
 logic signed [15:0] p_av[10:13][0:4];
 logic [31:0] p_z[10:13];
 logic [16:0] p_addr[11:12];
 logic p_half[11:12],p_pass[11:13];
 logic [2:0] p_byte[11:12];
 // Each request has immutable texture data. Invalidate all tags at its start.
 // Keep recently loaded palettes to avoid reading a full 1 KiB on every span change.
 (* ramstyle="M10K, no_rw_check" *) logic [63:0] palette_rows[0:1023];
 // An indexed span is accepted only inside [3fd40000,3fe00000)
 // with 64-byte alignment. All other address bits are constant.
 logic [13:0] palette_tag[0:7];
 logic [7:0] palette_valid;
 logic [2:0] active_palette,next_palette;
 // Store the bank at each rank, coldest first. Shift the banks
 // between the old and new positions down by one on each access.
 logic [2:0] palette_order[0:7];
 logic palette_update,palette_insert;
 logic [7:0] insert_at;
 logic first_insert;
 wire [7:0] selected;
 genvar pbank;
 generate for(pbank=0;pbank<8;pbank=pbank+1)begin: palette_selection
  assign selected[pbank]=palette_order[pbank]==active_palette;
 end endgenerate
 // Promote four places on a hit, saturating at the hottest bank.
 wire [7:0] destination=palette_insert ? insert_at :
                         {|selected[7:3],selected[2:0],4'b0};
 assign next_palette=palette_order[0];
 always_ff @(posedge clk)begin
  if(reset || (!enable && !flush_inflight) || (state==HEADER_WAIT && dout_ready))begin
   first_insert<=1;
   insert_at<=8'h80;
   for(int j=0;j<8;j=j+1)palette_order[j]<=3'(j);
  end else if(palette_update)begin
   // Insertions 1 and 2 go to rank 7, then 6, 5, ... down to 1.
   if(palette_insert)begin
    first_insert<=0;
    if(!first_insert && !insert_at[1])insert_at<=insert_at>>1;
   end
   for(int j=0;j<7;j=j+1)begin
    if(destination[j])palette_order[j]<=active_palette;
    else if((|(selected << (7-j))) && (|(destination >> (j+1))))
     palette_order[j]<=palette_order[j+1];
   end
   if(destination[7])palette_order[7]<=active_palette;
  end
 end
 logic palette_hit;
 logic [2:0] palette_hit_bank;
 always_comb begin
  palette_hit=0;palette_hit_bank=0;
  for(int bank=0;bank<8;bank=bank+1)begin
   if(palette_valid[bank] && palette_tag[bank]==cmd[13][19:6])begin
    palette_hit=1;palette_hit_bank=3'(bank);
   end
  end
 end
 logic [6:0] palette_word;
 wire aux_hit;
 wire [63:0] aux_data;
 wire [63:0] texture_word=p_override?p_override_data:aux_hit?aux_data:p_cache_q;
 wire [7:0] palette_index=texture_word[8*int'(p_byte[12])+:8];
 wire [15:0] binary_texel=texture_word[16*int'(p_byte[12][1:0])+:16];
 logic [9:0] p_ts,p_tt,tex_mask_s,tex_mask_t;
 logic [10:0] tex_size_s,tex_size_t;
 logic tile_pair;
 logic [19:0] p_index;
 // Cut the indexed-cache -> palette -> color arithmetic path. The extra
 // stage advances with the same global stall enable as its metadata.
 logic [31:0] p_texel,p_direct_texel_q,p_color;
 logic [63:0] palette_pair_q;
 logic p_indexed_q,p_odd_index_q;
 wire [31:0] p_texel_q=p_indexed_q?(p_odd_index_q?palette_pair_q[63:32]:palette_pair_q[31:0]):p_direct_texel_q;
 logic [15:0] toon_rgb555_q;
 logic [12:0] p_mr,p_mg,p_mb;
 logic [5:0] p_vr,p_vg,p_vb;
 wire [15:0] toon_rgb555=toon_table[16*int'(p_av[12][0][8:4])+:16];
 function automatic [5:0] add_saturate6(input logic [5:0] a,b);
  logic [6:0] sum;
  begin sum={1'b0,a}+{1'b0,b};add_saturate6=sum[6]?6'd63:sum[5:0];end
 endfunction
 logic [11:0] p_ma;
 logic p_ce,p_hit,p_miss,p_bad_alpha,p_override;
 logic [63:0] p_override_data;
 logic [TEX_CACHE_INDEX_BITS-1:0] p_clear_index;
 // A cache hit can consume an early word while the remaining burst
 // drains. A same-address RAM read/write must never rely on mixed-port
 // data. Forward matching words and reject unrelated aliases.
 logic p_alias;
 logic [2:0] tex_beat;
 logic tex_short;
 // Optional conflict experiment: fold upper line bits into the set index.
 // Keep all three word-offset bits unchanged so both16-byte sectors and
 //64-byte bursts retain the existing refill/validity contract. The original
 // upper address tag remains stored: equal tag+index still identifies one
 // exact texture word. No additional pipeline or arbitration state.
 function automatic [TEX_CACHE_INDEX_BITS-1:0] texture_cache_index(
     input logic [16:0] word_address);
  begin
   texture_cache_index=word_address[TEX_CACHE_INDEX_BITS-1:0];
   if(TEX_CACHE_XOR_INDEX || (ENABLE_TEXTURE_HASH_EXPERIMENT && hashed_frame))
    texture_cache_index[TEX_CACHE_INDEX_BITS-1:3]=
        word_address[TEX_CACHE_INDEX_BITS-1:3] ^
        (TEX_CACHE_INDEX_BITS-3)'(word_address[16:3] >> (TEX_CACHE_INDEX_BITS-3));
  end
 endfunction
 wire [TEX_CACHE_INDEX_BITS-1:0] tex_line_index=texture_cache_index(tex_addr);
 wire tex_last = tex_beat == (tex_short ? (tex_addr[1] ? 3'd1 : 3'd3) : 3'd7);
 wire [TEX_CACHE_INDEX_BITS-1:0] tex_fill_index = tex_short ?
     {tex_line_index[TEX_CACHE_INDEX_BITS-1:2],tex_addr[1] | tex_beat[1],tex_beat[0]} :
     {tex_line_index[TEX_CACHE_INDEX_BITS-1:3],tex_beat};
 // Default to2 KiB; larger experimental capacities use the same independently valid16-byte sectors. Sparse
 // perspective sampling fetches one sector only when the next staged pixel
 // is absent or addresses a different64-byte line. Linear/local accesses
 // retain the full burst and publish each completed sector. Nothing reads a partial
 // refill: the stalled pixel resumes only after the entire burst drains.
 // Every accepted texture lies in byte addresses 3fd40000..3fdfffff.
 // The full descriptor bounds check below precedes every textured lookup;
 // only the varying tag bits above the configured word index need storage.
 // Duplicate the sector tag beside each word. Default256x74 storage shares
 // two M10Ks; larger capacities require separate physical qualification.
 // Partial refills remain inaccessible until the stalled pipeline resumes.
 wire tex_return = state==TEX_WAIT && dout_ready;
 wire [16:0] tex_word_addr = tex_short ?
     {tex_addr[16:2],tex_addr[1] | tex_beat[1],tex_beat[0]} : {tex_addr[16:3],tex_beat};
 wire tex_collision = tex_return &&
     texture_cache_index(p_addr[11])==tex_fill_index;
 (* ramstyle = "M10K" *) logic [TEX_CACHE_ENTRY_BITS-1:0] p_cache_words[0:TEX_CACHE_WORDS-1];
 logic [TEX_CACHE_ENTRY_BITS-1:0] p_cache_storage_q;
 wire [63:0] p_cache_q=p_cache_storage_q[63:0];
 wire [17-TEX_CACHE_INDEX_BITS:0] p_tag_q=p_cache_storage_q[TEX_CACHE_ENTRY_BITS-1:64];
 // The miss address is stable until the pipeline advances. If the
 // arbiter cannot accept it now, TEX_READ holds the identical request.
 wire miss_short=!cmd[2][0] && (!p_valid[11] ||
     p_addr[11][16:3]!=p_addr[12][16:3]);
 // Save displaced words during unused refill cycles. Tags include both the primary
 // tag and the omitted high index bits, even for hashed layouts.
 wire rescue;
 wire [TEX_CACHE_INDEX_BITS-1:0] rescue_index;

 generate if(TEX_CACHE_INDEX_BITS==11)begin: aux
  (* ramstyle="M10K, no_rw_check" *) logic [72:0] words[0:511];
  logic [72:0] q;
  wire [10:0] look=texture_cache_index(p_addr[11]);
  wire [10:0] held=texture_cache_index(p_addr[12]);
  wire [8:0] rdslot=look[8:0];
  // Use the idle primary read port before the first refill beat.
  // Never delay a return or a pixel. A fast response ends the walk.
  logic [3:0] cursor;
  logic delayed;
  // A read holds the line address until the refill. Only pipeline
  // the word number. A zero-latency reply needs no eviction copy.
  logic [2:0] delayed_word;
  wire [8:0] wrslot={held[8:3],delayed_word};
  assign rescue_index={held[10:3],cursor[2:0]};
  assign rescue=(state==TEX_READ || state==TEX_WAIT) && !dout_ready &&
      !cursor[3] && !p_ce && enable && !reset;
  always_ff @(posedge clk)begin
   if(reset || !enable)begin delayed<=0;cursor<=8;end
   else begin
    delayed<=rescue;
    if(state==PIPE_RUN && p_miss)
     cursor<=miss_short ? {1'b0,p_addr[12][2:1],1'b0} : 4'd0;
    else if(tex_return || (rescue && tex_short && cursor[1:0]==3))cursor<=8;
    else if(rescue)cursor<=cursor+1'b1;
    if(rescue)delayed_word<=cursor[2:0];
   end
   if(state==CACHE_CLEAR)words[p_clear_index[8:0]]<=0;
   else if(delayed &&
            p_tag_q[6] && enable && !reset)
    words[wrslot]<={p_tag_q,held[10:9],p_cache_q};
   if(p_ce)q<=words[rdslot];
  end
  assign aux_hit=q[72:64]=={1'b1,p_addr[12][16:11],held[10:9]};
  assign aux_data=q[63:0];
 end else begin
  assign rescue=0;
  assign rescue_index=0;
  assign aux_hit=0;
  assign aux_data=0;
 end endgenerate
 integer i;

 // Accepted dimensions are powers of two from 8 through 1024.
 // Mirroring a masked coordinate about size-1 complements its low bits.
 function automatic [9:0] texture_coord(input logic signed [15:0] value,
    input logic [10:0] size,input logic [9:0] mask,input logic repeat_mode,input logic flip_mode);
   logic [11:0] coord;
   begin
    coord=value[15:4];
    if(repeat_mode)
     texture_coord=(coord[9:0] ^ {10{flip_mode && |(coord[10:0]&size)}})&mask;
    else if(coord[11])texture_coord=0;
    else if(coord[10] || |(coord[9:0]&~mask))texture_coord=mask;
    else texture_coord=coord[9:0];
   end
 endfunction

 function automatic signed [31:0] p_interpolate(input signed [31:0] base_value,
  input signed [31:0] delta_value,input [8:0] factor);
  logic signed [41:0] product_value;
  begin product_value=delta_value*$signed({1'b0,factor});
   p_interpolate=base_value+32'(product_value>>>8);end
 endfunction
 function automatic [5:0] decal_channel(input logic [5:0] texel,vertex,input logic [4:0] alpha);
  logic signed [7:0] difference;
  logic signed [14:0] product_value,total;
  begin
   difference=$signed({2'b00,texel})-$signed({2'b00,vertex});
   product_value=difference*$signed({1'b0,alpha});
   total=$signed({4'd0,vertex,5'd0})-$signed({9'd0,vertex})+product_value;
   decal_channel=alpha==0?vertex:alpha==31?texel:total[10:5];
  end
 endfunction
 function automatic [31:0] p_interpolate_z(input [31:0] base_value,end_value,input [8:0] factor);
  logic signed [32:0] delta_value;logic signed [42:0] product_value;
  begin delta_value=$signed({1'b0,end_value})-$signed({1'b0,base_value});
   product_value=delta_value*$signed({1'b0,factor});
   p_interpolate_z=base_value+32'(product_value>>>8);end
 endfunction
 always_comb begin
  p_ts=texture_coord(p_av[10][3][15:0],tex_size_s,tex_mask_s,cmd[14][8],cmd[14][10]);
  p_tt=texture_coord(p_av[10][4][15:0],tex_size_t,tex_mask_t,cmd[14][9],cmd[14][11]);
  // In tiled jobs exchange the two-row strip's row bit with
  // the high X field. Palette bytes and the low nibble stay put.
  // Each component owns disjoint bits in the final address.
  tile_pair=tiled_frame && cmd[14][3:0]>=4;
  p_index=({10'b0,p_tt[9:1],p_tt[0] && !tile_pair}<<cmd[14][3:0]) |
           (tile_pair ? {9'b0,p_ts[9:4],p_tt[0],p_ts[3:0]} : {10'b0,p_ts});
  p_hit=p_override || aux_hit || (!p_alias && p_tag_q=={1'b1,p_addr[12][16:TEX_CACHE_INDEX_BITS]});
  p_texel=cmd[14][13]?{3'd0,{5{binary_texel[15]}},2'd0,expand5(binary_texel[14:10]),
                         2'd0,expand5(binary_texel[9:5]),2'd0,expand5(binary_texel[4:0])}:
                       (p_half[12]?texture_word[63:32]:texture_word[31:0]);
  p_vr=p_av[13][0][8:3];p_vg=p_av[13][1][8:3];p_vb=p_av[13][2][8:3];
  if(cmd[31][12])begin
   if(line_config[1])begin p_vg=p_vr;p_vb=p_vr;end
   else begin p_vr=expand5(toon_rgb555_q[4:0]);p_vg=expand5(toon_rgb555_q[9:5]);p_vb=expand5(toon_rgb555_q[14:10]);end
  end
  p_mr=({1'b0,p_texel_q[5:0]}+7'd1)*({1'b0,p_vr}+7'd1)-13'd1;
  p_mg=({1'b0,p_texel_q[13:8]}+7'd1)*({1'b0,p_vg}+7'd1)-13'd1;
  p_mb=({1'b0,p_texel_q[21:16]}+7'd1)*({1'b0,p_vb}+7'd1)-13'd1;
  p_ma=({1'b0,p_texel_q[28:24]}+6'd1)*({1'b0,cmd[31][4:0]}+6'd1)-12'd1;
  p_color=cmd[2][2]?{3'd0,p_ma[9:5],2'd0,p_mb[11:6],2'd0,p_mg[11:6],2'd0,p_mr[11:6]}:
             {3'd0,cmd[31][4:0],2'd0,p_vb,2'd0,p_vg,2'd0,p_vr};
  if(cmd[2][2] && cmd[31][10])p_color={3'd0,cmd[31][4:0],
      2'd0,decal_channel(p_texel_q[21:16],p_av[13][2][8:3],p_texel_q[28:24]),
      2'd0,decal_channel(p_texel_q[13:8],p_av[13][1][8:3],p_texel_q[28:24]),
      2'd0,decal_channel(p_texel_q[5:0],p_av[13][0][8:3],p_texel_q[28:24])};
  if(cmd[31][12] && line_config[1])p_color={p_color[31:24],
      2'd0,add_saturate6(p_color[21:16],expand5(toon_rgb555_q[14:10])),
      2'd0,add_saturate6(p_color[13:8],expand5(toon_rgb555_q[9:5])),
      2'd0,add_saturate6(p_color[5:0],expand5(toon_rgb555_q[4:0]))};
  p_miss=p_valid[12] && p_pass[12] && cmd[2][2] && !p_hit;
  // A stage-13 texel was accepted only after its cache hit. Validate its
  // alpha here to keep palette decode out of the global stall-enable path.
  p_bad_alpha=p_valid[13] && p_pass[13] && cmd[2][2] && p_texel_q[31:24]>31;
  p_ce=(state==PIPE_RUN || state==TEX_WAIT) && !reset && enable && !p_miss && !p_bad_alpha;
 end
 always_ff @(posedge clk)begin
  if(state==PALETTE_WAIT && dout_ready)begin
   palette_rows[{active_palette,palette_word}]<=dout;
  end
  if(p_ce)palette_pair_q<=palette_rows[{active_palette,palette_index[7:1]}];
  if(state==CACHE_CLEAR)p_cache_words[p_clear_index]<=0;
  else if(state==TEX_WAIT && dout_ready)
   p_cache_words[tex_fill_index]<={1'b1,tex_addr[16:TEX_CACHE_INDEX_BITS],dout};
  if(p_ce || rescue)p_cache_storage_q<=p_cache_words[rescue ? rescue_index : texture_cache_index(p_addr[11])];
  if(reset || !enable || state==DECODE)begin p_valid<=0;p_override<=0;p_alias<=0;end
  else begin
   // The primary RAM output now describes an evicted neighbour. Only
   // the exact response for the blocked pixel can resume this request.
   if(rescue)p_alias<=1;
   if(p_ce)begin
    p_alias<=tex_collision;
    p_override<=tex_return && tex_word_addr==p_addr[11];
    if(tex_return)p_override_data<=dout;
   end else if(tex_return && tex_word_addr==p_addr[12])begin
    p_override<=1;p_override_data<=dout;
   end
   if(p_ce)begin
    p_valid<={p_valid[12:0],x<last};
    p_rem[0]<=24'(dx)*24'(w0);
    p_den[0]<=32'(dx)*32'(w0)+(32'(span_width)-32'(dx))*32'(w1);
    p_f[0]<=0;
    for(integer k=1;k<=9;k=k+1)begin
     p_den[k]<=p_den[k-1];p_rem[k]<=numerator[k][23:0];p_f[k]<=p_f[k-1];
     if(k<9)divide_pipe[k]<=divide_enabled[k-1];
     if(divide_enabled[k-1] &&
         !trial_rem[k][25])begin
      p_rem[k]<=trial_rem[k][23:0];p_f[k]<=p_f[k-1]|(9'd1<<(9-k));
     end
    end
    p_x[10]<=output_x;
    p_z[10]<=cmd[2][1] && !cmd[31][13]?p_interpolate_z(cmd[15],cmd[26],p_f[9]):zlinear;
    for(integer a=0;a<5;a=a+1)
     p_av[10][a]<=cmd[2][0]?av[a][15:0]:p_interpolate($signed({{16{cmd[8+a][15]}},cmd[8+a][15:0]}),delta[a],p_f[9]);
    p_x[11]<=p_x[10];p_z[11]<=p_z[10];p_pass[11]<=1'b1;
    p_addr[11]<=cmd[13][19:3]+(cmd[14][13]?p_index[18:2]:
                              cmd[14][12]?17'd128+p_index[19:3]:p_index[17:1]);
    p_half[11]<=p_index[0];p_byte[11]<=p_index[2:0];
    p_x[12]<=p_x[11];p_z[12]<=p_z[11];p_pass[12]<=p_depth_pass;
    p_addr[12]<=p_addr[11];p_half[12]<=p_half[11];p_byte[12]<=p_byte[11];
    p_x[13]<=p_x[12];p_z[13]<=p_z[12];p_pass[13]<=p_pass[12];
    p_direct_texel_q<=p_texel;p_indexed_q<=cmd[14][12] && !cmd[14][13];p_odd_index_q<=palette_index[0];
    toon_rgb555_q<=toon_rgb555;
    for(integer a=0;a<3;a=a+1)p_av[13][a]<=p_av[12][a];
    for(integer a=0;a<3;a=a+1)begin p_av[11][a]<=p_av[10][a];p_av[12][a]<=p_av[11][a];end
   end
  end
 end
 always_comb begin
  rd=0;wr=0;burst=1;addr=MB;din=0;be=8'hff;
  case(state)
   INIT,POLL:begin rd=1;addr=MB;end
   READY:begin wr=1;addr=MB+3;din={epoch,READY_MAGIC};end
   HEADER,REFILL:begin rd=1;addr=MB+1;end
   PARAM:begin rd=1;addr=MB+7;end
   FETCH:begin rd=1;burst=fetch_words;addr=command_address;end
   STENCIL_READ:begin rd=1;burst=64;addr=29'h07f901c0;end
   DUMP_WRITE:begin wr=1;addr=OUT+29'h6000+29'(stencil_index[8:3]);din=stencil_output_word;end
   PIPE_RUN:if(p_miss && !p_bad_alpha)begin
    rd=1;burst=miss_short?(p_addr[12][1]?8'd2:8'd4):8'd8;
    addr=miss_short?{12'h3fd,p_addr[12][16:1],1'b0}:{12'h3fd,p_addr[12][16:3],3'd0};end
   TEX_READ:begin rd=1;burst=tex_short?(tex_addr[1]?8'd2:8'd4):8'd8;
    addr=tex_short?{12'h3fd,tex_addr[16:1],1'b0}:{12'h3fd,tex_addr[16:3],3'd0};end
   PALETTE_READ:begin rd=1;burst=8;addr=29'(cmd[13]>>3)+29'(palette_word);end
   FLUSH_WRITE:begin wr=1;burst=128;addr=OUT+(output_y<<7);din=flush_pair;end
   COMPLETE:begin wr=1;addr=MB+2;din={status,seq};end
   default:begin end
  endcase
  // Finish any physical row burst already accepted by the fabric before
  // obeying enable loss. Reset also resets the complete shared fabric.
  if(reset || (!enable && !flush_inflight) || descriptor_loading)begin rd=0;wr=0;end
  for(integer k=0;k<5;k=k+1)sums[k]={1'b0,rems[k]}+{1'b0,cmd[21+k][31:16]};
  for(integer k=0;k<5;k=k+1)
   reduced[k]={1'b0,sums[k]}-{8'd0,span_width};
  zsum={1'b0,zrem}+{1'b0,zrstep};
 end
 // With edge configuration, row y flushes while y+1 is the current
 // rendered line. The next line y+2 will reuse y's color bank and
 // y-1's top metadata bank. Both are free at each retiring pixel pair.
 // Beat j retires pixels 2j and 2j+1. Write pixel j, behind the read.
 // With no edge table, finish each row before rendering the next.
 // In that case we can reuse color bank 0 on every line, and write
 // the next line's top metadata in the usual rotating bank.
 wire prepare_pixel=state==FLUSH_WRITE && line_y<191 &&
                   write_accepted && !reset;
 logic [31:0] clear_c,clear_z,clear_a;
 wire [31:0] incoming_a=cmd[5]|(cmd[3][0]?32'd16:32'd0);
 // Compare the full next clear before allowing a shorter sweep.
 wire same_clear=(line_y>=2 || (!edge_configured && line_y==1)) &&
                 clear_c==cmd[1] && clear_z==cmd[2] && clear_a==incoming_a;
 always_ff @(posedge clk)if(state==DECODE && cmd[0]==1)begin
  clear_c<=cmd[1];clear_z<=cmd[2];clear_a<=incoming_a;
 end
 nds_fpga3d_pixels #(.RASTER_DELAY(3)) pixels(
  .clk,.reset(reset || (!enable && !flush_inflight)),
  .bank(state==FLUSH_WRITE?next_bank(render_bank):output_active?output_bank:render_bank),
  .color_bank(edge_configured && (output_active?output_y[0]:line_y[0])),
  .edge_read(enable && !reset && (state==EDGE_READ || state==EDGE_CENTER || state==EDGE_APPLY || state==EDGE_NEIGHBOR)),
  .edge_bank,.edge_x,.edge_attr,.edge_depth,.edge_color,
  .edge_write(enable && !reset && state==EDGE_APPLY && edge_hit && edge_center_attr[3:0]!=0),
  .edge_write_x(x[7:0]),.edge_write_color(edge_result),
  .edge_write_attr((edge_center_attr&32'hffffe0ff)|32'h00001000),
  .ce(p_ce || (state==RESOLVE_RUN && enable && !reset)),
  .clear_we((state==CLEAR_LINE && enable && !reset) || prepare_pixel),
  .clear_x(state==FLUSH_WRITE?{1'b0,flush_x[7:1]}:x[7:0]),
  .clear_color(clear_c),.clear_depth(clear_z),.clear_attr(clear_a),
  .span_start(state==DECODE && cmd[0]==2 && !cmd[31][14]),.flags(cmd[2][5:0]),
  .poly_attr(cmd[27]),.left_cov(cmd[28]),.right_cov(cmd[29]),
  .left_end(cmd[30][8:0]),.right_begin(cmd[30][24:16]),.y_edge(cmd[31][9:6]),
  .antialias(pixel_config[4]),.blend_enable(pixel_config[3]),.translucent_depth_write(cmd[31][5]),
  .precheck_valid(p_valid[10]),.precheck_x(p_x[10][7:0]),.precheck_depth(p_z[10]),.precheck_pass(p_depth_pass),
  .pixel_valid(p_ce && p_valid[13] && p_pass[13] && p_color[31:24]>cmd[2][12:8]),
  .resolve_valid(state==RESOLVE_RUN && x<output_end),.resolve_mode,
  .shadow_mode(cmd[31][11:10]),.stencil_row(line_y[0]),
  .stencil_frame_start(state==CACHE_CLEAR && p_clear_index==0),
  .stencil_clear(state==DECODE && cmd[0]==5 && line_open && cmd[1]==line_y),
  .stencil_seed_we(state==SEED_WRITE),.stencil_seed_index(stencil_index),
  .stencil_seed_bits(command_cache_q[8*int'(stencil_index[2:0])+:2]),
  .stencil_dump_en(state==DUMP_READ),.stencil_dump_index(stencil_index),.stencil_dump_value,
  .fog_color,.fog_offset,.fog_shift,.fog_table,.fog_alpha_only(pixel_config[6]),
  .pixel_x(state==RESOLVE_RUN?x[7:0]:p_x[13][7:0]),.pixel_color(p_color),.pixel_depth(p_z[13]),
  .pending(pixels_pending),.top_fog_possible,
  .flush_en(state==FLUSH_LOAD || state==FLUSH_WAIT || (state==FLUSH_WRITE && write_accepted)),
  .flush_index(flush_read),.flush_pair
 );
 always_ff @(posedge clk)begin
  palette_update<=0;
  if(reset || (!enable && !flush_inflight))begin
   state<=INIT;seen<=0;seq<=0;index<=0;status<=0;epoch<=session;poll<=0;
   line_open<=0;line_y<=0;flush_x<=0;x<=0;flush_inflight<=0;line_config<=0;fog_configured<=0;resolve_mode<=0;
   edge_configured<=0;render_bank<=0;output_bank<=0;output_y<=0;output_config<=0;edge_hit<=0;edge_phase<=0;
   palette_valid<=0;palette_word<=0;active_palette<=0;palette_update<=0;palette_insert<=0;
   toon_configured<=0;
   coverage_valid<=0;
   output_first<=0;output_end<=256;
   segmented_frame<=0;tiled_frame<=0;
   hashed_frame<=0;
  end else begin
   if((state==FLUSH_WRITE || state==DUMP_WRITE) && request_ready)flush_inflight<=1;
   case(state)
    INIT:if(request_ready)begin epoch<=session;state<=INIT_WAIT;end
    INIT_WAIT:if(dout_ready)begin seen<=dout[63:32];state<=READY;end
    READY:if(request_ready)begin poll<=0;state<=POLL_DELAY;end
    POLL_DELAY:if(poll==POLL_CYCLES-1)state<=POLL;else poll<=poll+1'b1;
    POLL:if(request_ready)state<=POLL_WAIT;
    POLL_WAIT:if(dout_ready)begin
     if((dout[31:0]==MAGIC || (ENABLE_SEGMENTED_EXPERIMENT && dout[31:0]==SEGMENTED_MAGIC) ||
         (ENABLE_TEXTURE_HASH_EXPERIMENT && (dout[31:0]==HASHED_MAGIC || dout[31:0]==TILED_MAGIC))) && dout[63:32]!=0 && dout[63:32]!=seen)begin
      segmented_frame<=ENABLE_SEGMENTED_EXPERIMENT && (dout[31:0]==SEGMENTED_MAGIC || dout[31:0]==TILED_MAGIC);
      tiled_frame<=ENABLE_TEXTURE_HASH_EXPERIMENT && dout[31:0]==TILED_MAGIC;
      hashed_frame<=ENABLE_TEXTURE_HASH_EXPERIMENT && dout[31:0]==HASHED_MAGIC;
      seq<=dout[63:32];seen<=dout[63:32];state<=HEADER;
     end else begin poll<=0;state<=POLL_DELAY;end
    end
    HEADER:if(request_ready)state<=HEADER_WAIT;
    HEADER_WAIT:if(dout_ready)begin
     status<=0;index<=0;cached_commands<=0;cache_slot<=0;line_y<=0;line_open<=0;p_clear_index<=0;fog_configured<=0;
     edge_configured<=0;render_bank<=0;
     palette_valid<=0;palette_update<=0;palette_insert<=0;
     toon_configured<=0;
     count<=dout[13:0];producer_final<=dout[31];
     if(dout[63:32]!=epoch || epoch!=session)begin status<=2;state<=COMPLETE;end
     else if(dout[30:0]>(segmented_frame?31'd16383:31'd8128))begin status<=1;state<=COMPLETE;end
     else state<=PARAM;
    end
    PARAM:if(request_ready)state<=PARAM_WAIT;
    PARAM_WAIT:if(dout_ready)begin
     command_slot_base<=param_base[21:6]-(segmented_frame?16'd8128:16'd0);
     command_padded<=param_padded || segmented_frame;
     texture_end<=segmented_frame?canonical_base:(param_device || param_padded)?32'h3fe00000:canonical_base;capacity<=param_capacity;
     if((segmented_frame?!param_segmented:(!param_device && !param_wc && !param_padded)) || count>param_capacity)begin status<=1;state<=COMPLETE;end
     else state<=CACHE_CLEAR;
    end
    CACHE_CLEAR:if(p_clear_index==TEX_CACHE_WORDS-1)state<=STENCIL_READ;else p_clear_index<=p_clear_index+1'b1;
    STENCIL_READ:if(request_ready)begin stencil_index<=0;state<=STENCIL_WAIT;end
    STENCIL_WAIT:if(dout_ready)begin
     if(cache_fill_beat==63)state<=SEED_READ;
    end
    SEED_READ:state<=SEED_WRITE;
    SEED_WRITE:begin
     if(stencil_index==511)state<=AVAILABLE;
     else begin stencil_index<=stencil_index+1'b1;if(stencil_index[2:0]==7)state<=SEED_READ;end
    end
    AVAILABLE:begin
     if(index<count)begin
      if(cached_commands!=0 && next_ready)state<=UNPACK;
      else if(cached_commands==0)state<=FETCH;
      else if(current_slot_ready)state<=CMD_LOAD_FIRST;
     end
     else if(producer_final)begin
      if(line_open || line_y!=192)begin status<=1;state<=COMPLETE;end
      else begin stencil_index<=0;stencil_output_word<=0;state<=DUMP_READ;end
     end else begin poll<=0;state<=REFILL_DELAY;end
    end
    REFILL_DELAY:if(poll==15)state<=REFILL;else poll<=poll+1'b1;
    REFILL:if(request_ready)state<=REFILL_WAIT;
    REFILL_WAIT:if(dout_ready)begin
     if(dout[63:32]!=epoch || epoch!=session)begin status<=2;state<=COMPLETE;end
     else if(dout[30:0]<count || dout[30:0]>capacity)begin status<=1;state<=COMPLETE;end
     else begin count<=dout[13:0];producer_final<=dout[31];state<=AVAILABLE;end
    end
    FETCH:if(request_ready)begin
     cached_commands<=fetch_commands;cache_slot<=0;state<=FETCH_WAIT;
    end
    FETCH_WAIT:if(dout_ready && cache_fill_beat==7)state<=CMD_LOAD_FIRST;
    CMD_LOAD_FIRST:begin beat<=0;state<=CMD_LOAD;end
    CMD_LOAD:begin
     if(beat==7)state<=UNPACK;else beat<=beat+1'b1;
    end
    UNPACK:begin
     for(integer k=0;k<32;k=k+1)cmd[k]<=0;
     state<=DECODE;
     if(packed_command[511])cmd[0]<=99;
     else if(packed_command[2:0]==2)begin
      cmd[0]<=2;
      cmd[1]<={7'd0,(packed_command[11+:8]==0?9'd256:{1'b0,packed_command[11+:8]}),8'd0,packed_command[3+:8]};
      cmd[2]<={19'd0,packed_command[41+:5],2'd0,packed_command[35+:6]};
      cmd[3]<={8'd0,packed_command[27+:8],7'd0,(packed_command[19+:8]==0?9'd256:{1'b0,packed_command[19+:8]})};
      cmd[4]<=packed_command[102+:32];
      cmd[5]<={packed_command[500]?packed_command[501+:8]:8'd0,packed_command[54+:24]};
      cmd[6]<={{8{packed_command[101]}},packed_command[78+:24]};
      cmd[7]<={3'd0,packed_command[482+:13],3'd0,packed_command[469+:13]};
      cmd[13]<=32'h3fd40000+{12'd0,packed_command[134+:17],3'd0};
      cmd[14]<={18'd0,packed_command[509],packed_command[497],packed_command[157+:4],(4'd3+{1'b0,packed_command[154+:3]}),(4'd3+{1'b0,packed_command[151+:3]})};
      cmd[15]<={8'd0,packed_command[54+:24]};cmd[26]<={8'd0,packed_command[78+:24]};
      cmd[27]<={2'd0,packed_command[161+:6],8'd0,packed_command[168],10'd0,packed_command[167],4'd0};
      cmd[28]<={packed_command[189],9'd0,packed_command[179+:10],2'd0,packed_command[169+:10]};
      cmd[29]<={packed_command[210],9'd0,packed_command[200+:10],2'd0,packed_command[190+:10]};
      cmd[30]<={7'd0,packed_command[220+:9],7'd0,packed_command[211+:9]};
      cmd[31]<={17'd0,packed_command[499],packed_command[500],packed_command[498],packed_command[495+:2],packed_command[52+:2],2'd0,packed_command[51],packed_command[46+:5]};
      cmd[8]<=packed_command[35]?{16'd0,packed_command[229+:16]}:packed_command[229+:32];
      cmd[16]<={{16{packed_command[260]}},packed_command[245+:16]};
      cmd[21]<={8'd0,packed_command[397+:8],8'd0,packed_command[389+:8]};
      cmd[9]<=packed_command[35]?{16'd0,packed_command[261+:16]}:packed_command[261+:32];
      cmd[17]<={{16{packed_command[292]}},packed_command[277+:16]};
      cmd[22]<={8'd0,packed_command[413+:8],8'd0,packed_command[405+:8]};
      cmd[10]<=packed_command[35]?{16'd0,packed_command[293+:16]}:packed_command[293+:32];
      cmd[18]<={{16{packed_command[324]}},packed_command[309+:16]};
      cmd[23]<={8'd0,packed_command[429+:8],8'd0,packed_command[421+:8]};
      cmd[11]<=packed_command[35]?{16'd0,packed_command[325+:16]}:packed_command[325+:32];
      cmd[19]<={{16{packed_command[356]}},packed_command[341+:16]};
      cmd[24]<={8'd0,packed_command[445+:8],8'd0,packed_command[437+:8]};
      cmd[12]<=packed_command[35]?{16'd0,packed_command[357+:16]}:packed_command[357+:32];
      cmd[20]<={{16{packed_command[388]}},packed_command[373+:16]};
      cmd[25]<={8'd0,packed_command[461+:8],8'd0,packed_command[453+:8]};
     end else if(packed_command[31:0]==1)begin
      for(integer k=0;k<7;k=k+1)cmd[k]<=packed_command[32*k+:32];
     end else if(packed_command[31:0]==3 || packed_command[31:0]==5)begin
      cmd[0]<=packed_command[31:0];cmd[1]<=packed_command[32+:32];cmd[2]<=packed_command[64+:32];
     end else if(packed_command[31:0]==4)begin
      for(integer k=0;k<13;k=k+1)cmd[k]<=packed_command[32*k+:32];
     end else if(packed_command[31:0]==6)begin
      for(integer k=0;k<7;k=k+1)cmd[k]<=packed_command[32*k+:32];
     end else if(packed_command[31:0]==7)begin
      for(integer k=0;k<10;k=k+1)cmd[k]<=packed_command[32*k+:32];
     end else cmd[0]<=99;
    end
    DECODE:begin
     if(cmd[0]==4 && !fog_configured && !line_open && line_y==0 && cmd[3]<=15)begin
      fog_color<=cmd[1];fog_offset<=cmd[2];fog_shift<=cmd[3][3:0];
      for(integer f=0;f<34;f=f+1)fog_table[8*f+:8]<=cmd[4+f/4][8*(f%4)+:8];
      fog_configured<=1;state<=NEXT_COMMAND;
     end else if(cmd[0]==6 && !edge_configured && !line_open && line_y==0)begin
      edge_border_depth<=cmd[1];edge_border_attr<=cmd[2];
      for(integer e=0;e<4;e=e+1)edge_table[32*e+:32]<=cmd[3+e];
      edge_configured<=1;state<=NEXT_COMMAND;
     end else if(cmd[0]==7 && cmd[1]<=1 && !toon_configured[cmd[1][0]] && !line_open && line_y==0)begin
      for(integer t=0;t<8;t=t+1)toon_table[256*int'(cmd[1][0])+32*t+:32]<=cmd[2+t];
      toon_configured[cmd[1][0]]<=1;state<=NEXT_COMMAND;
     end else if(cmd[0]==5 && line_open && cmd[1]==line_y)begin
      state<=NEXT_COMMAND;
     end else if(cmd[0]==1 && !line_open && line_y<192 && cmd[4]==line_y &&
       (!cmd[6][7] || fog_configured) && (!cmd[6][5] || edge_configured))begin
      x<=same_clear?9'd128:9'd0;line_open<=1;line_config<=cmd[6];coverage_valid<=0;state<=CLEAR_LINE;
     end else if(cmd[0]==3 && line_open && cmd[1]==line_y &&
       (cmd[2]==0 || (cmd[2][31] && cmd[2][15:0]<={1'b0,cmd[2][30:16]} && cmd[2][30:16]<=256)))begin
      row_config[render_bank]<=completed_config;
      row_first[render_bank]<=command_first;row_end[render_bank]<=command_end;
      if(edge_configured && line_y==0)begin
       line_open<=0;line_y<=1;render_bank<=next_bank(render_bank);state<=NEXT_COMMAND;
      end else begin
       output_bank<=edge_configured?prev_bank(render_bank):render_bank;
       output_y<=edge_configured?line_y-9'd1:line_y;
       output_config<=edge_configured?row_config[prev_bank(render_bank)]:completed_config;
       output_first<=edge_configured?row_first[prev_bank(render_bank)]:command_first;
       output_end<=edge_configured?row_end[prev_bank(render_bank)]:command_end;
       state<=RESOLVE_START;
      end
     end else if(cmd[0]==2 && line_open && cmd[1][15:0]<cmd[1][31:16] &&
       cmd[1][31:16]<=256 && cmd[30][15:0]<=cmd[30][31:16] && cmd[30][31:16]<=256 &&
       cmd[31][31:15]==0 && cmd[31][12:10]<=4 && (!cmd[31][12] || toon_configured==3) &&
       (!cmd[31][14] || coverage_valid) &&
       (!cmd[31][13] || (cmd[3]==1 && cmd[1][31:16]==cmd[1][15:0]+16'd1 && cmd[2][0])) &&
       cmd[3][15:0]>0 && cmd[3][15:0]<=256 &&
       ({1'b0,cmd[3][31:16]}+{1'b0,cmd[1][31:16]}-{1'b0,cmd[1][15:0]})<={1'b0,cmd[3][15:0]} &&
       (!cmd[2][2] || (cmd[13]>=32'h3fd40000 && cmd[13][2:0]==0 &&
          cmd[14][3:0]>=3 && cmd[14][3:0]<=10 && cmd[14][7:4]>=3 && cmd[14][7:4]<=10 &&
          (cmd[14][13:12]!=2'b11) && (!cmd[14][12] || cmd[13][5:0]==0) &&
          ({1'b0,cmd[13]}+(cmd[14][12]?
             33'd1024+(33'd1<<({1'b0,cmd[14][3:0]}+{1'b0,cmd[14][7:4]})):
             ((cmd[14][13]?33'd2:33'd4)<<({1'b0,cmd[14][3:0]}+{1'b0,cmd[14][7:4]}))))<={1'b0,texture_end})))begin
      x<=cmd[1][8:0];output_x<=cmd[1][7:0];last<=cmd[1][24:16];dx<=cmd[3][24:16];
      coverage_valid<=1;
      tex_size_s<=11'd1<<cmd[14][3:0];tex_mask_s<=10'((11'd1<<cmd[14][3:0])-11'd1);
      tex_size_t<=11'd1<<cmd[14][7:4];tex_mask_t<=10'((11'd1<<cmd[14][7:4])-11'd1);
      zlinear<=$signed(cmd[5]);zrem<=cmd[7][12:0];
      for(i=0;i<5;i=i+1)begin
       av[i]<={{16{cmd[8+i][15]}},cmd[8+i][15:0]};
       delta[i]<=$signed({{16{cmd[8+i][31]}},cmd[8+i][31:16]})-$signed({{16{cmd[8+i][15]}},cmd[8+i][15:0]});
       rems[i]<=cmd[21+i][15:0];
      end
      if(cmd[2][2] && cmd[14][12])begin
       palette_update<=1;palette_insert<=!palette_hit;
       if(palette_hit)begin active_palette<=palette_hit_bank;state<=PIPE_RUN;end
       else begin
        active_palette<=next_palette;palette_valid[next_palette]<=0;
        palette_word<=0;state<=PALETTE_READ;
       end
      end else state<=PIPE_RUN;
     end else begin status<=1;state<=COMPLETE;end
    end
    CLEAR_LINE:if(x==255)state<=NEXT_COMMAND;else x<=x+1'b1;
    TEX_READ:if(request_ready)begin tex_beat<=0;state<=TEX_WAIT;end
    PALETTE_READ:if(request_ready)state<=PALETTE_WAIT;
    PALETTE_WAIT:if(dout_ready)begin
     palette_word<=palette_word+1'b1;
     if(palette_word==127)begin palette_tag[active_palette]<=cmd[13][19:6];palette_valid[active_palette]<=1;state<=PIPE_RUN;end
     else if(palette_word[2:0]==7)state<=PALETTE_READ;
    end
    TEX_WAIT,PIPE_RUN:begin
     // Keep the bus in TEX_WAIT through the last accepted beat, even
     // on another miss, a bad texel, or the last pixel of the span.
     if(state==TEX_WAIT)begin
      if(dout_ready)begin
       if(tex_last)state<=PIPE_RUN;else tex_beat<=tex_beat+1'b1;
      end
     end else if(p_bad_alpha)begin status<=3;state<=COMPLETE;end
     else if(p_miss)begin
      tex_addr<=p_addr[12];tex_short<=miss_short;tex_beat<=0;
      state<=request_ready?TEX_WAIT:TEX_READ;
     end
     if(p_ce)begin
      if(x<last)begin
       x<=x+1'b1;dx<=dx+1'b1;
      end else if(state==PIPE_RUN && p_valid==0 && !pixels_pending)state<=NEXT_COMMAND;
      // Spans drain before a new descriptor is decoded. Linear attributes
      // are first consumed when the divider result enters stage 10. Advance
      // the accumulators at that point, including during the span tail.
      // A stalled pipeline holds both the valid bit and these accumulators.
      if(p_valid[9])begin
       output_x<=output_x+1'b1;
       zlinear<=zlinear+zstep+32'(zsum>=8192);zrem<=zsum[12:0];
       if(cmd[2][0])for(i=0;i<5;i=i+1)begin
        av[i]<=av[i]+$signed(cmd[16+i])+32'(!reduced[i][17]);
        rems[i]<=reduced[i][17]?sums[i][15:0]:reduced[i][15:0];
       end
      end
     end
    end
    RESOLVE_START:begin
     x<=output_first;flush_x<=0;resolve_mode<=output_config[7]?2'd1:2'd3;
     state<=output_first==output_end?FLUSH_LOAD:output_config[5]?EDGE_READ:(output_config[4] || output_config[7])?RESOLVE_RUN:FLUSH_LOAD;
    end
    EDGE_READ:state<=EDGE_CENTER;
    EDGE_CENTER:begin
     edge_center_attr<=edge_attr;edge_center_depth<=edge_depth;edge_center_color<=edge_color;
     edge_phase<=0;edge_hit<=0;
     edge_left_hit<=!need_left_read && edge_attr[31:24]!=edge_center_attr[31:24] &&
                    edge_depth<edge_center_depth;
     if(edge_attr[3:0]!=0)state<=EDGE_NEIGHBOR;
     else advance_edge_pixel();
    end
    EDGE_NEIGHBOR:begin
     // Check both horizontal results together except at the first center.
     if(edge_left_hit || (edge_center_attr[31:24]!=neighbor_attr[31:24] && edge_center_depth<neighbor_depth))begin
      edge_hit<=1;state<=EDGE_APPLY;
     end else if(edge_phase==3)advance_edge_pixel();
     else if(edge_phase==0 && !need_left_read)edge_phase<=2;
     else edge_phase<=edge_phase+1'b1;
    end
    EDGE_APPLY:advance_edge_pixel();
    RESOLVE_RUN:begin
     if(x<output_end)x<=x+1'b1;
     else if(!pixels_pending)begin
      // Only AA resolve reads the fogged lower layer. Scanout reads color0.
      if(resolve_mode==1 && output_config[4])begin resolve_mode<=2; x<=output_first;end
      else if(resolve_mode==2 && output_config[4])begin resolve_mode<=3;x<=output_first;end
      else state<=FLUSH_LOAD;
     end
    end
    FLUSH_LOAD:state<=FLUSH_WAIT;
    FLUSH_WAIT:state<=FLUSH_WRITE;
    FLUSH_WRITE:if(write_accepted)begin
     if(flush_x==254)begin
      flush_inflight<=0;
      if(edge_configured && line_y==191 && output_y==190)begin
       output_bank<=render_bank;output_y<=191;output_config<=row_config[render_bank];state<=RESOLVE_START;
       output_first<=row_first[render_bank];output_end<=row_end[render_bank];
      end else begin
       line_open<=0;line_y<=line_y+1'b1;render_bank<=next_bank(render_bank);state<=NEXT_COMMAND;
      end
     end
     else flush_x<=flush_x+2;
    end
    DUMP_READ:state<=DUMP_PACK;
    DUMP_PACK:begin
     stencil_output_word[8*int'(stencil_index[2:0])+:8]<={6'd0,stencil_dump_value};
     if(stencil_index[2:0]==7)state<=DUMP_WRITE;
     else begin stencil_index<=stencil_index+1'b1;state<=DUMP_READ;end
    end
    DUMP_WRITE:if(write_accepted)begin
     flush_inflight<=0;
     if(stencil_index==511)state<=COMPLETE;
     else begin stencil_index<=stencil_index+1'b1;state<=DUMP_READ;end
    end
    NEXT_COMMAND:begin index<=index+1'b1;cached_commands<=cached_commands-1'b1;cache_slot<=cache_slot+1'b1;state<=AVAILABLE;end
    COMPLETE:if(request_ready)begin poll<=0;state<=POLL_DELAY;end
    default:state<=INIT;
   endcase
  end
 end
endmodule
