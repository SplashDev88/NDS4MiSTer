-- SPDX-License-Identifier: GPL-3.0-or-later
-- SPDX-FileCopyrightText: 2026 Sarah Aronson <v@pingas.org>
-- NDS main RAM (4 MB in SDRAM): dual guest channels for ARM9 and ARM7 sharing
-- one SDRAM request port, following the gba_mem_ewram_sdram idiom from
-- GBA_MiSTfits (request latched on clk1x, issued on clkMem at phase 0 when the
-- extern scheduler allows, done/readdata re-registered back onto clk1x).
--
-- Both CPUs address the same 4 MB window (Softmap_NDS_MAINRAM_ADDR). When both
-- have a request pending, `arm7_priority` picks the winner (EXMEMCNT bit 15
-- semantics land here later); the loser is served immediately after — the
-- channel keeps the request bus (busy) until both queues drain, so a scheduler
-- never interleaves a foreign op between our back-to-back grants.
--
-- clkMemIndex counts the clkMem phases inside one clk1x period (0 on the
-- rising edge of clk1x). GBA used 6 phases at 16.78 MHz x6; the NDS plan is
-- 3 phases at 33.514 MHz x3 — the module only cares about phase 0.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity nds_mainram is
   generic
   (
      Softmap_NDS_MAINRAM_ADDR : integer  -- byte offset of the 4 MB window in SDRAM
   );
   port
   (
      clk1x            : in  std_logic;
      clkMem           : in  std_logic;
      clkMemIndex      : in  unsigned(1 downto 0);
      reset            : in  std_logic;

      arm7_priority    : in  std_logic;   -- '1': ARM7 wins simultaneous pendings

      -- ARM9 port (dword address inside the 4 MB)
      slot_command     : in std_logic_vector(3 downto 0) := x"0";
      slot_status      : out std_logic_vector(15 downto 0) := x"0000";
      mem9_slot        : in std_logic_vector(1 downto 0) := "00";
      mem7_slot        : in std_logic_vector(1 downto 0) := "00";
      mem9_ena         : in  std_logic;
      mem9_lock        : in  std_logic := '0'; -- SWP read/write pair
      mem9_rnw         : in  std_logic;
      mem9_addr        : in  std_logic_vector(21 downto 2);
      mem9_be          : in  std_logic_vector(3 downto 0);
      mem9_writedata   : in  std_logic_vector(31 downto 0);
      -- PAIR MODE (ARM9 reads only). One request, two words back: the aligned
      -- 8-byte block containing mem9_addr. Costs nothing extra on the SDRAM bus
      -- because BURST_LENGTH is 4 and the controller already moves 64 bits per
      -- access - ch2 simply used to discard half (see rtl/sdram.sv ch2_dout_hi).
      -- What it saves is a whole round trip through THIS module: the clk1x
      -- request latch, the wait for clkMemIndex = 0 with mainram_allow, and the
      -- done/pending ping-pong, all of which cost more than the burst does.
      --
      -- mem9_addr MUST be even in pair mode. ACCESS_TYPE is sequential, so a
      -- burst from an odd word address wraps inside its aligned block and comes
      -- back with the halves swapped. An ARM9 cache line is 32-byte aligned, so
      -- its four pairs are aligned by construction.
      mem9_pair        : in  std_logic := '0';
      -- Four aligned pairs, critical pair first, wrapping inside 32 bytes.
      -- Each pair produces mem9_done; the last releases the logical request.
      -- Only unlocked paired reads may stream. Arbitration still runs between
      -- pairs, including ARM7 priority and the external scheduler allowance.
      mem9_line        : in  std_logic := '0';
      mem9_done        : out std_logic := '0';
      mem9_readdata    : out std_logic_vector(31 downto 0) := (others => '0');
      mem9_readdata_hi : out std_logic_vector(31 downto 0) := (others => '0');

      -- ARM7 port
      mem7_ena         : in  std_logic;
      mem7_lock        : in  std_logic := '0'; -- SWP read/write pair
      mem7_rnw         : in  std_logic;
      mem7_addr        : in  std_logic_vector(21 downto 2);
      mem7_be          : in  std_logic_vector(3 downto 0);
      mem7_writedata   : in  std_logic_vector(31 downto 0);
      mem7_done        : out std_logic := '0';
      mem7_readdata    : out std_logic_vector(31 downto 0) := (others => '0');

      -- extern scheduler handshake (gba_mem_ewram_sdram idiom)
      mainram_allow    : in  std_logic;   -- scheduler idle, may start at clkMemIndex 0
      mainram_active   : out std_logic;   -- request pending or in flight
      mainram_busy     : out std_logic;   -- SDRAM op in flight -> owns the request bus

      -- SDRAM controller request port (ch2-style 32-bit op)
      mr_sdram_ena     : out std_logic := '0';
      mr_sdram_rnw     : out std_logic := '0';
      mr_sdram_Adr     : out std_logic_vector(26 downto 0) := (others => '0');
      mr_sdram_Din     : out std_logic_vector(31 downto 0) := (others => '0');
      mr_sdram_be      : out std_logic_vector(3 downto 0) := (others => '1');
      sdram_Dout       : in  std_logic_vector(31 downto 0);
      sdram_done32     : in  std_logic;
      -- the other half of the same burst, and its (two cycles later) done
      sdram_Dout_hi    : in  std_logic_vector(31 downto 0) := (others => '0');
      sdram_done64     : in  std_logic := '0';

      -- diagnostic export for the ch4 debug mailbox:
      -- {allow, lock_pair, serving7, req7_pending, req9_pending, state[1:0]}
      dbg_mr           : out std_logic_vector(7 downto 0) := (others => '0')
   );
end entity;

architecture arch of nds_mainram is

   component lcell is
      port (a_in : in std_logic; a_out : out std_logic);
   end component;

   type tState is
   (
      MR_IDLE,
      MR_LOCKWAIT,
      MR_WAIT,
      MR_DONE
   );
   signal state         : tState := MR_IDLE;
   signal serving7      : std_logic := '0';
   signal lock_pair     : std_logic := '0';
   signal lock_second   : std_logic := '0';

   signal req9_slot, req7_slot : std_logic_vector(1 downto 0) := "00";
   signal slot9, slot7 : std_logic_vector(3 downto 0) := x"0";
   signal state_valid : std_logic := '0';
   signal checkpoint : std_logic_vector(15 downto 0);
   -- Leave the display, main RAM and large cartridge tail allocations alone.
   -- Private lower 4 MiB lives at 12 MiB, the upper half at 4 MiB.
   function bank_addr(a : std_logic_vector(21 downto 2);
                      bank : std_logic_vector(1 downto 0)) return std_logic_vector is
      variable b : std_logic_vector(26 downto 0);
   begin
      b := std_logic_vector(to_unsigned(Softmap_NDS_MAINRAM_ADDR, 27) + (unsigned(a) & "00"));
      if bank(1) = '1' then
         b(26 downto 22) := "000" & not bank(0) & '1';
      end if;
      return b;
   end function;
   signal req9_pending  : std_logic := '0';
   signal req9_pair     : std_logic := '0';
   signal req9_line_left : unsigned(1 downto 0) := (others => '0');
   signal req9_line_next : std_logic := '0';
   signal serving_pair  : std_logic := '0';  -- the op in flight is a 64-bit read
   -- done64 for THIS op, not a straggler from the last one. done64 trails
   -- done32 by two clkMem cycles, and the controller can grant a new op inside
   -- that gap - so a pair read entering MR_WAIT can be handed the PREVIOUS
   -- burst's done64 and retire with its data. Every burst raises done32 before
   -- its own done64, so seeing ours first is what makes the later one ours.
   signal saw_done32    : std_logic := '0';
   signal req9_lock     : std_logic := '0';
   signal req9_rnw      : std_logic := '0';
   signal req9_addr     : std_logic_vector(21 downto 2) := (others => '0');
   signal req9_be       : std_logic_vector(3 downto 0)  := (others => '0');
   signal req9_din      : std_logic_vector(31 downto 0) := (others => '0');

   signal req7_pending  : std_logic := '0';
   signal req7_lock     : std_logic := '0';
   signal req7_rnw      : std_logic := '0';
   signal req7_addr     : std_logic_vector(21 downto 2) := (others => '0');
   signal req7_be       : std_logic_vector(3 downto 0)  := (others => '0');
   signal req7_din      : std_logic_vector(31 downto 0) := (others => '0');

   -- All-path router hold repair leaves these same-edge clk1x -> clkMem
   -- payload paths short in the integrated core (up to 66 ps). LCELLs keep
   -- their logical value and cycle unchanged while giving the fitter real
   -- buffer cells. Verify both setup and hold at every operating corner;
   -- do not infer a guaranteed physical delay from the functional model.
   signal hold_req9_din5, hold_req7_addr2, hold_req9_addr7 : std_logic_vector(1 downto 0);
   -- Explicit buffers also avoid long routing-only hold repairs on these
   -- two payload bits, which otherwise consumed their setup margin.
   signal hold_req9_din1, hold_req9_addr17 : std_logic_vector(1 downto 0);
   signal req9_din_timed : std_logic_vector(31 downto 0);
   signal req7_addr_timed, req9_addr_timed : std_logic_vector(21 downto 2);

   signal done9_6x      : std_logic := '0';  -- op completed, clk1x side must retire
   signal done7_6x      : std_logic := '0';
   signal readdata_6x   : std_logic_vector(31 downto 0) := (others => '0');
   signal readdata_hi_6x : std_logic_vector(31 downto 0) := (others => '0');

begin

   hold_din5_first : lcell port map(req9_din(5), hold_req9_din5(0));
   hold_din5_second : lcell port map(hold_req9_din5(0), hold_req9_din5(1));
   hold_addr2_first : lcell port map(req7_addr(2), hold_req7_addr2(0));
   hold_addr2_second : lcell port map(hold_req7_addr2(0), hold_req7_addr2(1));
   hold_addr7_first : lcell port map(req9_addr(7), hold_req9_addr7(0));
   hold_addr7_second : lcell port map(hold_req9_addr7(0), hold_req9_addr7(1));
   hold_din1_first : lcell port map(req9_din(1), hold_req9_din1(0));
   hold_din1_second : lcell port map(hold_req9_din1(0), hold_req9_din1(1));
   hold_addr17_first : lcell port map(req9_addr(17), hold_req9_addr17(0));
   hold_addr17_second : lcell port map(hold_req9_addr17(0), hold_req9_addr17(1));
   req9_din_timed <= req9_din(31 downto 6) & hold_req9_din5(1) & req9_din(4 downto 2) & hold_req9_din1(1) & req9_din(0);
   req7_addr_timed <= req7_addr(21 downto 3) & hold_req7_addr2(1);
   req9_addr_timed <= req9_addr(21 downto 18) & hold_req9_addr17(1) & req9_addr(16 downto 8) & hold_req9_addr7(1) & req9_addr(6 downto 2);

   -- D7FFFFC. Each CPU owns its nibble. The host must hold the request
   -- until both finish. Reset clears validity even if external RAM survived.
   checkpoint <= "101" & state_valid & slot_command & slot9 & slot7;
   slot_status <= checkpoint;
   process(clk1x)
   begin
      if rising_edge(clk1x) then
         if reset = '1' then
            slot7 <= x"0"; slot9 <= x"0"; state_valid <= '0';
         elsif slot_command = x"0" then
            slot7 <= x"0"; slot9 <= x"0";
         else
            if mem9_ena = '1' and mem9_slot = "11" and mem9_addr = x"FFFFF" and
               mem9_rnw = '0' and mem9_be = "1111" then
               slot9 <= mem9_writedata(3 downto 0);
            end if;
            if mem7_ena = '1' and mem7_slot = "11" and mem7_addr = x"FFFFF" and
               mem7_rnw = '0' and mem7_be = "1111" then
               slot7 <= mem7_writedata(3 downto 0);
            end if;
            if slot_command = x"1" then
               if slot9 = x"A" and slot7 = x"A" then
                  state_valid <= '1';
               elsif slot9 = x"2" or slot7 = x"2" then
                  state_valid <= '0';
               end if;
            end if;
         end if;
      end if;
   end process;
   mainram_active <= req9_pending or req9_line_next or req7_pending or lock_pair;
   mainram_busy   <= '1' when (state /= MR_IDLE) else '0';

   dbg_mr <= mainram_allow & lock_pair & serving7 & req7_pending & req9_pending &
             "0" & std_logic_vector(to_unsigned(tState'pos(state), 2));

   -- clk1x side: latch requests, retire completions (registered 6x->1x capture,
   -- same reasoning as gba_mem_ewram_sdram: keep the readmux cone off the
   -- cross-domain transfer)
   process (clk1x)
   begin
      if rising_edge(clk1x) then

         mem9_done <= '0';
         mem7_done <= '0';

         if (reset = '1') then
            req9_pending <= '0';
            req7_pending <= '0';
            req9_lock    <= '0';
            req7_lock    <= '0';
            req9_line_left <= (others => '0');
            req9_line_next <= '0';
         else

            if (mem9_ena = '1') then
               req9_pending <= '1';
               req9_lock    <= mem9_lock;
               req9_rnw     <= mem9_rnw;
               req9_addr    <= mem9_addr;
               req9_slot    <= mem9_slot;
               req9_be      <= mem9_be;
               req9_din     <= mem9_writedata;
               req9_pair    <= mem9_pair and mem9_rnw;   -- reads only
               req9_line_next <= '0';
               if (mem9_line = '1' and mem9_pair = '1' and
                   mem9_rnw = '1' and mem9_lock = '0') then
                  req9_line_left <= "11";
               else
                  req9_line_left <= "00";
               end if;
            elsif (req9_pending = '1' and done9_6x = '1') then
               req9_pending  <= '0';
               mem9_done     <= '1';
               if req9_slot = "11" and req9_addr = x"FFFFF" then
                  mem9_readdata <= x"534C" & checkpoint;
               else
                  mem9_readdata <= readdata_6x;
               end if;
               -- always retired, ignored by a non-pair caller
               mem9_readdata_hi <= readdata_hi_6x;
               if (req9_line_left /= 0) then
                  req9_line_left <= req9_line_left - 1;
                  req9_addr(4 downto 3) <= std_logic_vector(unsigned(req9_addr(4 downto 3)) + 1);
                  req9_line_next <= '1';
               end if;
            elsif (req9_line_next = '1' and done9_6x = '0') then
               -- Retain the existing four-phase completion handshake. Waiting
               -- for done to clear prevents replaying the previous pair and
               -- keeps each return stable across the related-clock bridge.
               req9_pending <= '1';
               req9_line_next <= '0';
            end if;

            if (mem7_ena = '1') then
               req7_pending <= '1';
               req7_lock    <= mem7_lock;
               req7_rnw     <= mem7_rnw;
               req7_addr    <= mem7_addr;
               req7_slot    <= mem7_slot;
               req7_be      <= mem7_be;
               req7_din     <= mem7_writedata;
            elsif (req7_pending = '1' and done7_6x = '1') then
               req7_pending  <= '0';
               mem7_done     <= '1';
               if req7_slot = "11" and req7_addr = x"FFFFF" then
                  mem7_readdata <= x"534C" & checkpoint;
               else
                  mem7_readdata <= readdata_6x;
               end if;
            end if;

         end if;
      end if;
   end process;

   -- clkMem side: arbitrate + issue
   process (clkMem)
      variable pick7 : std_logic;
   begin
      if rising_edge(clkMem) then

         mr_sdram_ena <= '0';

         case (state) is

            when MR_IDLE =>
               done9_6x <= '0';
               done7_6x <= '0';
               lock_pair   <= '0';
               lock_second <= '0';
               if (reset = '0' and (req9_pending = '1' or req7_pending = '1') and
                   clkMemIndex = 0 and mainram_allow = '1' and
                   done9_6x = '0' and done7_6x = '0') then

                  if (req9_pending = '1' and req7_pending = '1') then
                     pick7 := arm7_priority;
                  elsif (req7_pending = '1') then
                     pick7 := '1';
                  else
                     pick7 := '0';
                  end if;

                  serving7     <= pick7;
                  -- only the ARM9 has a pair port; a SWP never pairs
                  serving_pair <= (not pick7) and req9_pair and (not req9_lock);
                  saw_done32   <= '0';
                  if ((pick7 = '1' and req7_lock = '1') or
                      (pick7 = '0' and req9_lock = '1')) then
                     lock_pair <= '1';
                  end if;
                  mr_sdram_ena <= '1';
                  if (pick7 = '1') then
                     mr_sdram_rnw <= req7_rnw;
                     mr_sdram_Adr <= bank_addr(req7_addr_timed, req7_slot);
                     mr_sdram_Din <= req7_din;
                     mr_sdram_be  <= req7_be;
                  else
                     mr_sdram_rnw <= req9_rnw;
                     mr_sdram_Adr <= bank_addr(req9_addr_timed, req9_slot);
                     mr_sdram_Din <= req9_din_timed;
                     mr_sdram_be  <= req9_be;
                  end if;
                  state <= MR_WAIT;
               end if;

            -- A locked SWP is two distinct guest requests (read, then write).
            -- Keep ch2 and the winning CPU reserved across the short gap
            -- while the CPU consumes the read result and launches the write.
            when MR_LOCKWAIT =>
               if (reset = '1') then
                  lock_pair   <= '0';
                  lock_second <= '0';
                  state       <= MR_IDLE;
               elsif (clkMemIndex = 0 and
                      ((serving7 = '1' and req7_pending = '1') or
                       (serving7 = '0' and req9_pending = '1'))) then
                  mr_sdram_ena <= '1';
                  if (serving7 = '1') then
                     mr_sdram_rnw <= req7_rnw;
                     mr_sdram_Adr <= bank_addr(req7_addr_timed, req7_slot);
                     mr_sdram_Din <= req7_din;
                     mr_sdram_be  <= req7_be;
                  else
                     mr_sdram_rnw <= req9_rnw;
                     mr_sdram_Adr <= bank_addr(req9_addr_timed, req9_slot);
                     mr_sdram_Din <= req9_din_timed;
                     mr_sdram_be  <= req9_be;
                  end if;
                  state <= MR_WAIT;
               end if;

            -- drains even during reset, same as the EWRAM channel: the request
            -- bus stays owned until the controller consumed the op
            -- A pair read must retire on done64, NOT done32: done32 fires two
            -- clkMem cycles earlier, while the burst's upper half is still on
            -- the wire. Retiring early would hand back the PREVIOUS burst's
            -- high word - the same trap rtl/sdram.sv documents above ch1_ready.
            when MR_WAIT =>
               if (sdram_done32 = '1') then
                  saw_done32 <= '1';
               end if;
               if ((serving_pair = '0' and sdram_done32 = '1') or
                   (serving_pair = '1' and sdram_done64 = '1' and
                    (saw_done32 = '1' or sdram_done32 = '1'))) then
                  readdata_6x    <= sdram_Dout;
                  readdata_hi_6x <= sdram_Dout_hi;
                  if (reset = '1') then
                     lock_pair   <= '0';
                     lock_second <= '0';
                     state <= MR_IDLE;
                  else
                     if (serving7 = '1') then
                        done7_6x <= '1';
                     else
                        done9_6x <= '1';
                     end if;
                     state <= MR_DONE;
                  end if;
               end if;

            when MR_DONE =>
               if (reset = '1') then
                  lock_pair   <= '0';
                  lock_second <= '0';
                  state <= MR_IDLE;
               elsif (serving7 = '1' and req7_pending = '0') then
                  done7_6x <= '0';
                  if (lock_pair = '1' and lock_second = '0') then
                     lock_second <= '1';
                     state       <= MR_LOCKWAIT;
                  else
                     lock_pair   <= '0';
                     lock_second <= '0';
                     state       <= MR_IDLE;
                  end if;
               elsif (serving7 = '0' and req9_pending = '0') then
                  done9_6x <= '0';
                  if (lock_pair = '1' and lock_second = '0') then
                     lock_second <= '1';
                     state       <= MR_LOCKWAIT;
                  else
                     lock_pair   <= '0';
                     lock_second <= '0';
                     state       <= MR_IDLE;
                  end if;
               end if;

         end case;

      end if;
   end process;

end architecture;
