-- SPDX-License-Identifier: GPL-3.0-only
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
entity tb_nds_test_slot is end;
architecture tb of tb_nds_test_slot is
  signal clk,mem,ena7,ena9,done7,done9,se,ack,rnw : std_logic := '0';
  signal reset : std_logic := '1';
  signal phase : unsigned(1 downto 0) := "00";
  signal slot : std_logic_vector(1 downto 0) := "00";
  signal addr : std_logic_vector(21 downto 2) := x"00000";
  signal phys,last : std_logic_vector(26 downto 0);
  signal din,out7,out9 : std_logic_vector(31 downto 0) := (others=>'0');
  signal cmd : std_logic_vector(3 downto 0) := x"0";
  signal status : std_logic_vector(15 downto 0);
begin
  clk<=not clk after 15 ns;
  mem<=not mem after 5 ns;
  process(mem) begin
    if rising_edge(mem) then
      if phase=2 then phase<="00";else phase<=phase+1;end if;
      ack<=se;
      if se='1' then last<=phys;end if;
    end if;
  end process;
  dut: entity work.nds_mainram
  generic map(Softmap_NDS_MAINRAM_ADDR=>16#800000#)
  port map(clk1x=>clk,clkMem=>mem,clkMemIndex=>phase,reset=>reset,arm7_priority=>'0',
    slot_command=>cmd,slot_status=>status,mem7_slot=>slot,mem9_slot=>slot,
    mem9_ena=>ena9,mem9_rnw=>rnw,mem9_addr=>addr,mem9_be=>"1111",mem9_writedata=>din,mem9_done=>done9,mem9_readdata=>out9,
    mem7_ena=>ena7,mem7_rnw=>rnw,mem7_addr=>addr,mem7_be=>"1111",mem7_writedata=>din,mem7_done=>done7,mem7_readdata=>out7,
    mainram_allow=>'1',mainram_active=>open,mainram_busy=>open,mr_sdram_ena=>se,mr_sdram_Adr=>phys,
    sdram_Dout=>x"06543210",sdram_done32=>ack);
  process
    procedure trans(cpu,bank,offset,base:natural;wr:integer:=-1) is
    begin
      wait until falling_edge(clk);
      slot<=std_logic_vector(to_unsigned(bank,2));addr<=std_logic_vector(to_unsigned(offset/4,20));
      if wr<0 then rnw<='1';else rnw<='0';din<=std_logic_vector(to_unsigned(wr,32));end if;
      if cpu=7 then ena7<='1';else ena9<='1';end if;
      wait until falling_edge(clk);
      ena9<='0';ena7<='0';slot<="00";addr<=x"00000";
      wait until rising_edge(clk) and (done7='1' or done9='1') for 2 us;
      assert (done7='1' and cpu=7) or (done9='1' and cpu=9) report "lost transaction" severity failure;
      assert to_integer(unsigned(last))=base+offset report "SDRAM alias" severity failure;
      if wr<0 then
        if bank=3 and offset=16#3ffffc# then
          if cpu=7 then assert out7=x"534c"&status severity failure;
          else assert out9=x"534c"&status severity failure;end if;
        elsif cpu=7 then assert out7=x"06543210" severity failure;
        else assert out9=x"06543210" severity failure;end if;
      end if;
    end;
  begin
    wait for 160 ns;reset<='0';wait for 60 ns;assert status=x"a000" severity failure;
    for cpu in 7 to 9 loop
      if cpu/=8 then
        for i in 0 to 32 loop
          trans(cpu,0,4*(i*32767),16#800000#);
          trans(cpu,2,4*(i*32767),16#c00000#,i);
          trans(cpu,3,4*(i*32767),16#400000#);
        end loop;
        trans(cpu,0,16#3ffffc#,16#800000#);
        trans(cpu,2,16#3ffffc#,16#c00000#);
      end if;
    end loop;
    cmd<=x"1";
    trans(9,3,16#3ffffc#,16#400000#,1);
    trans(7,3,16#3ffffc#,16#400000#,2);
    assert status=x"a112" severity failure;
    trans(7,3,16#3ffffc#,16#400000#);
    trans(9,3,16#3ffffc#,16#400000#);
    trans(9,3,16#3ffffc#,16#400000#,10);
    assert status=x"a1a2" severity failure;
    trans(7,3,16#3ffffc#,16#400000#,10);
    assert status=x"b1aa" severity failure;
    cmd<=x"0";wait for 60 ns;assert status=x"b000" severity failure;
    cmd<=x"2";trans(7,3,16#3ffffc#,16#400000#,2);
    assert status=x"b202" severity failure;
    cmd<=x"0";wait for 60 ns;cmd<=x"1";
    trans(9,3,16#3ffffc#,16#400000#,2);assert status=x"a120" severity failure;
    trans(9,3,16#3ffffc#,16#400000#,10);
    trans(7,3,16#3ffffc#,16#400000#,10);
    reset<='1';cmd<=x"0";wait for 60 ns;assert status=x"a000" severity failure;
    report "PASS slot address isolation, CPU mailbox, validity, replacement, reset";
    std.env.finish;
  end process;
end;
