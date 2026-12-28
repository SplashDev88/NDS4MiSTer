-- SPDX-License-Identifier: GPL-3.0-or-later
-- Exercise the real MiSTer scaler in the DS progressive fixed-window mode.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_scaler is
    generic (bilinear : boolean := false; full_hd : boolean := false);
end;
architecture bench of tb_scaler is
    type frame is record
        w,h,dw,dh : natural;
    end record;
    type sequence_t is array (natural range <>) of frame;
    -- The quick test uses a reduced canvas and forces the two clocks
    -- through difficult phase relationships. Full HD uses real line totals.
    function select_layouts return sequence_t is
    begin
        if full_hd then
            return sequence_t'(0=>(256,192,1280,960),1=>(256,392,512,784),
                2=>(776,384,1552,768),3=>(520,192,1560,576),4=>(256,392,512,784));
        end if;
        return sequence_t'(
        (32,49,64,98), (97,48,97,48), (97,48,97,48),
        (32,24,128,96), (32,24,128,96), (65,24,130,48),
        (32,49,64,98), (97,48,97,48), (32,24,128,96),
        (65,24,130,48), (32,49,64,98), (97,48,97,48),
        (32,24,128,96), (32,49,64,98));
    end function;
    function choose(small,large : natural) return natural is
    begin
        if full_hd then return large; else return small; end if;
    end function;
    constant layouts : sequence_t := select_layouts;
    constant display_w : natural := choose(160,1920);
    constant display_h : natural := choose(106,1080);
    constant hsync : natural := choose(180,2008);
    constant vsend : natural := choose(114,1089);
    constant words : natural := choose(4096,65536);
    constant cols : natural := choose(192,1065);
    constant first_blank : natural := choose(77,460);
    constant hstart : natural := choose(155,862);
    constant hstop : natural := choose(168,941);
    constant vwidth : natural := choose(1,4);
    subtype u8 is unsigned(7 downto 0);
    signal ic,oc,ac,reset_n,ide,ihs,ivs,ice : std_logic := '0';
    signal ode,ovs,obrd,ohs,ovbl : std_logic;
    signal r,g,b : u8;
    signal shown_w,shown_h,shown_iw,shown_ih : natural range 0 to 4095;
    signal raw : frame := layouts(0);
    signal serial : natural := 0;
    signal value : u8;
    signal aw,ar,rv : std_logic := '0';
    signal addr : std_logic_vector(27 downto 0);
    signal wd,rd : std_logic_vector(127 downto 0);
    signal burst : std_logic_vector(7 downto 0);
    signal stall : std_logic;
    signal done : boolean := false;
    signal filter_mode : unsigned(4 downto 0);
    function color(i : natural) return u8 is
    begin
        return to_unsigned(18+16*i,8);
    end function;
begin
    ic <= not ic after choose(4000,7450) * 1 ps;
    oc <= not oc after choose(5000,3367) * 1 ps;
    ac <= not ac after choose(2600,5000) * 1 ps;
    reset_n <= '1' after 333 ns;
    value <= color(serial) when ide='1' else x"00";
    filter_mode <= "01001" when bilinear else "01000";
    dut: entity work.ascal
        generic map (RAMBASE=>x"00000000", RAMSIZE=>to_unsigned(words*16,32),
            N_DW=>128,N_AW=>28,FRAC=>8)
        port map (
            i_clk=>ic, i_ce=>ice, i_de=>ide, i_r=>value, i_g=>value, i_b=>value,
            i_hs=>ihs, i_vs=>ivs, i_fl=>'0', iauto=>'0',
            himin=>0, himax=>raw.w-1, vimin=>0, vimax=>raw.h-1,
            o_clk=>oc, o_ce=>'1', o_r=>r, o_g=>g, o_b=>b,
            o_hs=>ohs, o_vs=>ovs, o_de=>ode, o_brd=>obrd, o_vbl=>ovbl,
            htotal=>choose(224,2200), hsstart=>hsync, hsend=>choose(196,2052), hdisp=>display_w,
            hmin=>(display_w-raw.dw)/2, hmax=>(display_w-raw.dw)/2+raw.dw-1,
            vtotal=>choose(128,1125), vsstart=>choose(112,1084), vsend=>vsend, vdisp=>display_h,
            vmin=>(display_h-raw.dh)/2, vmax=>(display_h-raw.dh)/2+raw.dh-1,
            shown_w=>shown_w, shown_h=>shown_h, shown_iw=>shown_iw, shown_ih=>shown_ih,
            mode=>filter_mode,poly_clk=>ic,poly_dw=>(others=>'0'),poly_a=>(others=>'0'),poly_wr=>'0',
            avl_clk=>ac,avl_waitrequest=>stall,avl_readdata=>rd,avl_readdatavalid=>rv,
            avl_burstcount=>burst,avl_writedata=>wd,avl_address=>addr,avl_write=>aw,avl_read=>ar,
            reset_na=>reset_n);

    -- A blocking burst memory with independent Avalon clock.
    ram: process(ac)
        type store is array(0 to words*3-1) of std_logic_vector(127 downto 0);
        variable mem : store := (others=>(others=>'0'));
        variable ptr,n,beat : natural := 0;
    begin
        if rising_edge(ac) then
            rv<='0';
            if n>0 then
                rd<=mem(ptr); rv<='1'; n:=n-1; ptr:=ptr+1;
            elsif ar='1' then
                ptr:=to_integer(unsigned(addr)); n:=to_integer(unsigned(burst));
            elsif aw='1' then
                mem(to_integer(unsigned(addr))+beat):=wd;
                beat:=(beat+1) mod to_integer(unsigned(burst));
            end if;
            if n=0 then stall<='0'; else stall<='1'; end if;
        end if;
    end process;

    source: process
        alias hc is <<signal .tb_scaler.dut.o_hcpt : natural range 0 to 4095>>;
        alias vc is <<signal .tb_scaler.dut.o_vcpt : natural range 0 to 4095>>;
        procedure pixel is
        begin
            ice<='1'; wait until falling_edge(ic);
            ice<='0'; wait until falling_edge(ic);
        end procedure;
        procedure lines(n : natural) is
        begin
            for y in 1 to n loop
                for x in 0 to cols-1 loop
                    if x=hstart then ihs<='1'; elsif x=hstop then ihs<='0'; end if;
                    pixel;
                end loop;
            end loop;
        end procedure;
    begin
        wait until reset_n='1';wait until falling_edge(ic);
        lines(3); ivs<='1'; lines(vwidth); ivs<='0'; lines(5);
        -- Run the auto-interlace detector and triple buffer to steady state
        -- with a blank test tag before changing layouts.
        for i in -choose(4,2) to layouts'high loop
            if i>=0 then
                raw<=layouts(i); serial<=i+1;
            end if;
            lines(3);
            for y in 0 to first_blank-1 loop
                for x in 0 to cols-1 loop
                    if x<raw.w and y<raw.h then ide<='1'; else ide<='0'; end if;
                    if x=hstart then ihs<='1'; elsif x=hstop then ihs<='0'; end if;
                    pixel;
                end loop;
                -- Speed up two frames to replace an unpresented buffer.
                if (i=9 or i=10) and y=52 then exit; end if;
            end loop;
            if i=6 or i=11 then
                -- In input VBlank only, vary relative phase to arrange a
                -- simultaneous input completion and output VS falling edge.
                ice<='1';
                wait until rising_edge(oc) and hc=hsync-1 and vc=vsend;
                wait for 1 ps;
                ivs<='1'; wait until falling_edge(ic); wait until falling_edge(ic);
            end if;
            ivs<='1'; lines(vwidth); ivs<='0';
            if i=8 then lines(47); else lines(choose(9,59)); end if;
        end loop;
        lines(choose(260,1280)); done<=true; wait;
    end process;

    -- The reference queue uses only source tags and the two sync events.
    -- It does not read the RTL's pending dimensions or pending valid flag.
    monitor: process
        alias vs is <<signal .tb_scaler.dut.o_vsv : unsigned(0 to 11)>>;
        alias e1 is <<signal .tb_scaler.dut.o_iendframe0 : std_logic>>;
        alias e2 is <<signal .tb_scaler.dut.o_iendframe02 : std_logic>>;
        alias ib is <<signal .tb_scaler.dut.o_ibuf0 : natural range 0 to 2>>;
        alias ob is <<signal .tb_scaler.dut.o_obuf0 : natural range 0 to 2>>;
        variable pending,current,delayed,ready_bank,display_bank : natural := 0;
        variable swaps,simult,replaced,repeats,checks,samples : natural := 0;
        variable completions,layout_changes,seen_newer : natural := 0;
        variable x,y : natural := 0;
        variable f,prev : frame;
        variable complete,output,inside : boolean;
        variable de_prev : std_logic := '0';
    begin
        wait until rising_edge(oc);
        complete:=e1='1' and e2='0';
        output:=vs(1)='1' and vs(0)='0';
        if complete and serial>0 then
            assert serial=completions+1 report "missing input frame" severity failure;
            completions:=completions+1;
            if pending/=0 then replaced:=replaced+1; end if;
            pending:=serial; ready_bank:=ib;
            if output then simult:=simult+1; end if;
        end if;
        if output then
            if current/=0 then
                assert checks=f.dw*f.dh and y=display_h
                    report "incomplete displayed rectangle" severity failure;
            end if;
            if pending/=0 then
                if serial>pending then seen_newer:=seen_newer+1; end if;
                current:=pending; pending:=0; display_bank:=ready_bank;
                swaps:=swaps+1;
            elsif current/=0 then
                repeats:=repeats+1;
            end if;
            x:=0; y:=0; checks:=0;
        end if;
        wait until falling_edge(oc);
        if current>0 then
            f:=layouts(current-1);
            assert shown_w=f.w and shown_h=f.h
                report "mixed source dimensions" severity failure;
            assert ob=display_bank report "wrong triple buffer" severity failure;
            -- o_hsize/o_vsize are registered one clock after the source
            -- dimensions. This latency is legal only in HDMI blanking.
            if delayed/=current then
                assert ode='0' and ovbl='1' report "active swap" severity failure;
                if delayed/=0 then
                    prev:=layouts(delayed-1);
                    assert shown_iw=prev.dw and shown_ih=prev.dh
                        report "early destination dimensions" severity failure;
                    if prev/=f then layout_changes:=layout_changes+1; end if;
                end if;
            else
                assert shown_iw=f.dw and shown_ih=f.dh
                    report "mixed destination dimensions" severity failure;
            end if;
            if ode='1' then
                inside:=x>=(display_w-f.dw)/2 and x<(display_w-f.dw)/2+f.dw
                    and y>=(display_h-f.dh)/2 and y<(display_h-f.dh)/2+f.dh;
                if inside then
                    assert obrd='0' report "missing image pixel" severity failure;
                    assert r=color(current) and g=color(current) and b=color(current)
                        report "wrong picture tag " & integer'image(current) &
                            " at " & integer'image(x) & "," & integer'image(y) &
                            " RGB " & to_hstring(r&g&b) severity failure;
                    checks:=checks+1; samples:=samples+1;
                else
                    assert obrd='1' and (r&g&b)=x"000000"
                        report "image in border" severity failure;
                end if;
                x:=x+1;
            elsif de_prev='1' then
                assert x=display_w report "short or long active line" severity failure;
                x:=0; y:=y+1;
            end if;
            de_prev:=ode;
        end if;
        delayed:=current;
        if done then
            report "swaps "&integer'image(swaps)&", simultaneous "&integer'image(simult)&
                ", replacements "&integer'image(replaced)&", repeats "&integer'image(repeats)&
                ", newer source "&integer'image(seen_newer)&", layout changes "&integer'image(layout_changes);
            assert current=layouts'length and repeats>0 report "last picture missing" severity failure;
            if full_hd then
                assert swaps=5 and layout_changes=4 and samples>4000000
                    report "missing 1080p coverage" severity failure;
            else
                assert simult=2 and replaced>0 and seen_newer>0 and layout_changes>=7 and samples>50000
                    report "missing transition coverage" severity failure;
            end if;
            report "PASS mixed-clock scaler (full_hd=" & boolean'image(full_hd) & ", bilinear=" & boolean'image(bilinear) & ") with " & integer'image(samples) &
                " frame-tagged image pixels and all active borders";
            std.env.finish;
        end if;
    end process;
    process begin
        wait for choose(9,210) * 1 ms; assert false report "timeout" severity failure; wait;
    end process;
end;
