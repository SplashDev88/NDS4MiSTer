-- SPDX-License-Identifier: GPL-3.0-or-later
-- Exercise the tagged cache interface without a ROM or feature-marker skip.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_nds_cache_dirty_half is
  generic (stream : boolean := true;
           delay : natural := 2; jitter : boolean := false);
end;
architecture test of tb_nds_cache_dirty_half is
  subtype word is std_logic_vector(31 downto 0);
  subtype nibble is std_logic_vector(3 downto 0);
  type line_t is array (0 to 7) of word;
  type addr_t is array (0 to 7) of natural;
  type ram_t is array (0 to 2047) of word;
  signal clk, rst, en, done, me, mr, mp, ml, md, mlock, oe, busy : std_logic := '0';
  signal rn, cache : std_logic := '1';
  signal a, spec, din, dout, oa, mw, lo, hi : word := (others=>'0');
  signal be, op, mb : nibble := x"F";
  signal ma : std_logic_vector(21 downto 2);
  signal dbg : std_logic_vector(7 downto 0);
  signal wr, rd, ack, clocks, last_read : natural := 0;
  signal wa : addr_t;
  signal wd : line_t;
  function init return ram_t is
    variable r : ram_t;
  begin
    for i in r'range loop r(i) := std_logic_vector(to_unsigned(16#12340000#+257*i,32)); end loop;
    return r;
  end;
  signal ram : ram_t := init;
  function addr(i : natural; alias_port : boolean := false) return word is
  begin
    if alias_port then return std_logic_vector(to_unsigned(16#02400000#+4*i,32)); end if;
    return std_logic_vector(to_unsigned(16#02000000#+4*i,32));
  end;
begin
  clk <= not clk after 5 ns;
  dut : entity work.nds_cache9
    generic map(is_simu=>'0', cache_line_stream=>stream)
    port map(clk=>clk, reset=>rst, req_ena=>en, req_rnw=>rn, req_code=>'0',
      req_cacheable=>cache, req_addr=>a, req_be=>be, req_wdata=>din, spec_addr=>spec,
      resp_done=>done, resp_rdata=>dout, mem_ena=>me, mem_rnw=>mr, mem_addr=>ma,
      mem_be=>mb, mem_wdata=>mw, mem_done=>md, mem_rdata=>lo, mem_rdata_hi=>hi,
      mem_pair=>mp, mem_line=>ml, mem_lock=>mlock, op_ena=>oe, op=>op, op_addr=>oa,
      op_busy=>busy, dbg_state=>dbg);

  -- One outstanding command. Each stream wraps within its physical line.
  process(clk)
    variable wait_n : integer := -1;
    variable idx, left_pairs : natural := 0;
    variable base : std_logic_vector(ma'range);
    variable read_req, pair_req, line_req : std_logic;
    variable payload : word;
    variable seed : unsigned(15 downto 0) := x"A6D3";
    procedure set_delay is
    begin
      seed := seed(14 downto 0) & (seed(15) xor seed(13) xor seed(12) xor seed(10));
      if jitter then wait_n := to_integer(seed(4 downto 0)); else wait_n := delay; end if;
    end;
  begin
    if rising_edge(clk) then
      clocks<=clocks+1; md<='0';
      if me='1' then
        assert wait_n=-1 and mlock='0' and mb=x"F" report "bad memory command" severity failure;
        base:=ma; idx:=to_integer(unsigned(ma)); read_req:=mr; pair_req:=mp; line_req:=ml; payload:=mw;
        assert idx<ram'length severity failure;
        left_pairs:=0;
        if ml='1' then
          assert stream and mp='1' and mr='1' severity failure;
          left_pairs:=3;
        end if;
        if mr='1' then
          if mp='1' then assert idx mod 2=0 severity failure; end if;
          rd<=rd+1; last_read<=clocks+1;
        else
          assert mp='0' and ml='0' severity failure;
          wa(wr mod 8)<=idx; wd(wr mod 8)<=mw; wr<=wr+1;
        end if;
        set_delay;
      elsif wait_n>=0 then
        assert ma=base and mr=read_req and mp=pair_req and ml=line_req and mb=x"F"
          and (mr='1' or mw=payload) report "memory payload changed while stalled" severity failure;
        if wait_n=0 then
          md<='1';
          if read_req='1' then
            lo<=ram(idx); hi<=ram((idx+1) mod ram'length);
          else
            ram(idx)<=payload; ack<=ack+1;
          end if;
          if left_pairs>0 then
            idx:=idx/8*8 + (idx+2) mod 8;
            left_pairs:=left_pairs-1; set_delay; wait_n:=wait_n+1;
          else wait_n:=-1; end if;
        else wait_n:=wait_n-1; end if;
      end if;
    end if;
  end process;

  process
    type ways_t is array (0 to 31) of natural range 0 to 3;
    variable rr : ways_t := (others=>0);
    type masks_t is array(0 to 6) of nibble;
    constant masks : masks_t := (x"1",x"2",x"4",x"8",x"3",x"C",x"F");
    variable b, pos, off, ext, first, cnt, before_wr, before_rd : natural;
    variable cases, lost, preserved, slow, fast, resp_c, issue_c, start, total_c : natural := 0;
    variable gold : line_t;
    variable data, tmp, mark, target : word;
    variable mask : nibble;
    procedure tick is
    begin wait until rising_edge(clk); wait for 1 ns; end;
    procedure idle is
    begin
      for n in 0 to 3000 loop
        exit when dbg(3 downto 0)=x"0" and busy='0'; tick;
      end loop;
      assert dbg(3 downto 0)=x"0" and busy='0' and ack=wr report "idle before drain or timeout" severity failure;
    end;
    procedure maintenance(action : natural; mva : word) is
    begin
      op<=std_logic_vector(to_unsigned(action,4)); oa<=mva; oe<='1'; tick; oe<='0';
      for n in 0 to 3000 loop
        exit when busy='0'; tick;
      end loop;
      assert busy='0' and wr=ack and dbg(3 downto 0)=x"0" report "early maintenance completion or timeout" severity failure;
    end;
    procedure access_mem(i : natural; value : word; read_en : std_logic; lanes : nibble:=x"F";
                         use_cache : std_logic:='1'; mirror : boolean:=false; queued : boolean:=false) is
      variable address : word;
    begin
      address:=addr(i,mirror);
      if not queued then idle; spec<=address; tick; end if;
      start:=clocks;
      a<=address; din<=value; be<=lanes; rn<=read_en; cache<=use_cache; en<='1';
      -- Check the stable response before the consumer edge, including early hits.
      for n in 0 to 3000 loop
        wait until falling_edge(clk);
        if n=0 and use_cache='1' and read_en='0' then
          if queued then
            assert dbg(3 downto 0)/=x"0" report "queued store did not overlap a fill" severity failure;
            slow:=slow+1;
          else fast:=fast+1; end if;
        end if;
        if done='1' then
          if read_en='1' then
            assert dout=value report "read mismatch i="&integer'image(i)&" got="&to_hstring(dout)&" want="&to_hstring(value) severity failure;
          end if;
          tick; en<='0';
          resp_c:=clocks-start; if last_read>=start then issue_c:=last_read-start; else issue_c:=0; end if;
          return;
        end if;
        tick; en<='0';
      end loop;
      assert false report "CPU response timeout" severity failure;
    end;
    procedure allocate(i : natural; mirror : boolean:=false) is
      variable s : natural := i/8 mod 32;
    begin
      access_mem(i,ram(i),'1',x"F",'1',mirror);
      rr(s):=(rr(s)+1) mod 4;
    end;
    procedure reset_cache is
    begin
      rst<='1'; tick; tick; rst<='0'; tick; idle;
    end;
  begin
    reset_cache;
    -- Actions 5..8 are MVA/index clean and clean+invalidate. 9 here denotes a
    -- demand miss to a fifth tag, forcing the chosen way out of the set.
    for action in 5 to 9 loop
      for dirty in 0 to 3 loop
        for s in 0 to 31 loop
          for way in 0 to 3 loop
            maintenance(2,addr(0));
            b:=8*s;
            for n in 0 to 2 loop
              exit when rr(s)=way;
              allocate(b+(5+n)*256); idle;
            end loop;
            assert rr(s)=way severity failure;
            for w in 0 to 7 loop gold(w):=ram(b+w); end loop;
            cases:=cases+1;
            allocate(b+(s+way) mod 8);
            for half in 0 to 1 loop
              if dirty/(2**half) mod 2=1 then
                pos:=half*4+((s+way+action) mod 4);
                mask:=masks((s+way+action+half) mod 7);
                data:=gold(pos) xor x"B7E895A1";
                access_mem(b+pos,data,'0',mask,'1',false,((s+way) mod 2=1) and (dirty/=3 or half=0));
                for lane in 0 to 3 loop
                  if mask(lane)='1' then
                    gold(pos)(lane*8+7 downto lane*8):=data(lane*8+7 downto lane*8);
                  end if;
                end loop;
              end if;
            end loop;
            idle;
            if dirty=1 or dirty=2 then
              ext:=((dirty mod 2)*4)+(s+way+action+1) mod 4;
              mark:=gold(ext) xor x"DEADEC0D";
              access_mem(b+ext,mark,'0',x"F",'0',true); idle;
              assert ram(b+ext)=mark report "uncached store never reached RAM" severity failure;
            end if;
            if action=9 then
              for tag in 1 to 3 loop allocate(b+tag*256); idle; end loop;
              assert rr(s)=way severity failure;
            end if;
            before_wr:=wr;
            if action=9 then
              allocate(b+1024+((s+way) mod 8)); idle;
              total_c:=clocks-start;
              if s=0 and way=0 then
                report "MISS stream="&boolean'image(stream)&" delay="&integer'image(delay)&
                  " jitter="&boolean'image(jitter)&" dirty="&integer'image(dirty)&" writes="&integer'image(wr-before_wr)&
                  " issue="&integer'image(issue_c)&" response="&integer'image(resp_c)&" idle="&integer'image(total_c);
              end if;
            else
              target:=addr(b+7);
              if action mod 2=0 then target(31 downto 30):=std_logic_vector(to_unsigned(way,2)); end if;
              maintenance(action,target);
            end if;
            first:=0; cnt:=8;
            if dirty=0 then cnt:=0;
            elsif dirty=1 or dirty=2 then
              cnt:=4;
              if dirty=2 then first:=4; end if;
            end if;
            assert wr-before_wr=cnt report "write count case="&integer'image(cases)&" got="&integer'image(wr-before_wr)&" want="&integer'image(cnt) severity failure;
            for j in 0 to cnt-1 loop
              off:=(before_wr+j) mod 8;
              assert wa(off)=b+first+j and wd(off)=gold(first+j) report "wrong write address or payload" severity failure;
            end loop;
            if dirty=1 or dirty=2 then
              if ram(b+ext)=mark then preserved:=preserved+1; else lost:=lost+1; end if;
              if cases=129 then
                report "WITNESS cached_line="&to_hstring(addr(b))&" uncached="&to_hstring(addr(b+ext,true))&
                  " original="&to_hstring(gold(ext))&" stored="&to_hstring(mark)&" final="&to_hstring(ram(b+ext));
              end if;
              gold(ext):=mark;
              access_mem(b+ext,gold(ext),'1',x"F",'0',true);
            end if;
            for w in 0 to 7 loop assert ram(b+w)=gold(w) report "final backing RAM mismatch" severity failure; end loop;
            before_wr:=wr;
            maintenance(5,addr(b));
            assert wr=before_wr report "repeat clean wrote a clean line" severity failure;
            before_rd:=rd;
            -- Probe the resident data without expecting alias writes to update cached copies.
            if dirty=1 then off:=0; else off:=7; end if;
            if action<7 then
              access_mem(b+off,gold(off),'1'); idle;
              assert rd=before_rd report "clean unexpectedly invalidated" severity failure;
            else
              allocate(b+off); idle;
              assert rd>before_rd report "victim or invalidated line still valid" severity failure;
            end if;
          end loop;
        end loop;
      end loop;
    end loop;
    assert cases=2560 and fast>0 and slow>0 severity failure;
    assert lost=0 and preserved=1280
      report "unexpected clean-half outcome" severity failure;
    -- Invalidate without clean by MVA/index/all, then idle reset. Discard both halves.
    for action in 1 to 4 loop
      b:=0; maintenance(2,addr(0)); target:=addr(0);
      target(31 downto 30):=std_logic_vector(to_unsigned(rr(0),2));
      allocate(b); idle; before_wr:=wr;
      access_mem(b,not ram(b),'0'); access_mem(b+7,not ram(b+7),'0'); idle;
      if action=1 then reset_cache;
      elsif action=4 then maintenance(4,target);
      else maintenance(action,addr(0)); end if;
      maintenance(5,addr(0));
      assert wr=before_wr severity failure;
      before_rd:=rd;
      allocate(b); idle; assert rd>before_rd severity failure;
      access_mem(b+7,ram(b+7),'1'); idle;
    end loop;
    -- A second cacheable 4 MiB mirror can miss on a different tag while
    -- targeting the same physical line. The dirty value must reach that fill.
    maintenance(2,addr(0)); allocate(0); idle; tmp:=not ram(0);
    access_mem(0,tmp,'0'); idle;
    for tag in 1 to 3 loop allocate(tag*256); idle; end loop;
    access_mem(0,tmp,'1',x"F",'1',true); idle;
    assert ram(0)=tmp report "physical alias ordering" severity failure;
    -- Upper first, then lower. Re-dirty only one half after a clean, on
    -- the same resident line, with two successive stores to the same word.
    maintenance(2,addr(0)); allocate(0); idle;
    before_wr:=wr;
    access_mem(7,x"FEDCBA98",'0'); access_mem(0,x"76543210",'0');
    maintenance(5,addr(7));
    assert wr=before_wr+8 and ram(7)=x"FEDCBA98" and ram(0)=x"76543210" severity failure;
    before_wr:=wr;
    access_mem(7,x"0000ACDC",'0',x"3"); access_mem(7,x"76000000",'0',x"8");
    maintenance(5,addr(0));
    assert ram(7)=x"76DCACDC" and ram(0)=x"76543210" severity failure;
    assert wr=before_wr+4 severity failure;
    before_wr:=wr;
    access_mem(0,x"DEAD1111",'0',x"0"); maintenance(5,addr(0));
    assert wr=before_wr severity failure;
    assert ram(0)=x"76543210" severity failure;
    report "PASS dirty-half stream="&boolean'image(stream)&" delay="&integer'image(delay)&
      " jitter="&boolean'image(jitter)&" cases="&integer'image(cases)&" preserved="&integer'image(preserved)&
      " lost="&integer'image(lost)&" direct_stores="&integer'image(fast)&" queued_stores="&integer'image(slow);
    std.env.finish;
  end process;
end;
