# SPDX-License-Identifier: GPL-3.0-only
"""Execute the diagnostic wrapper against synthetic ARM/Thumb callbacks.

No game code or assets are required. Unicorn is an optional test dependency;
absence is an error for this explicit test, never a passing native receipt.
"""
import random
import struct
import unittest

from unicorn import Uc, UC_ARCH_ARM, UC_MODE_ARM, UC_HOOK_MEM_WRITE, UC_HOOK_CODE
from unicorn.arm_const import *

from mkds_logic_hook import COUNTER_OFFSET, MMIO, branch_link, wrapper


class WrapperTests(unittest.TestCase):
    def execute(self, patched, thumb, values, flags, counter=0, returns=True):
        u = Uc(UC_ARCH_ARM, UC_MODE_ARM)
        for address, size in [(0x01FF8000, 0x8000), (0x02000000, 0x2000),
                              (0x03000000, 0x1000), (0x04000000, 0x1000)]:
            u.mem_map(address, size)
        site, entry, callback = 0x02000000, 0x01FFFFA0, 0x02001000
        u.mem_write(entry, wrapper())
        u.mem_write(entry + COUNTER_OFFSET, struct.pack('<I', counter))
        u.mem_write(site, branch_link(site, entry) if patched else bytes.fromhex('32ff2fe1'))
        # Synthetic callbacks alter caller-saved registers and condition flags.
        # The callback return is replaced by an infinite branch in the final test.
        if thumb:
            code = bytes.fromhex('01304a400223a3427047' if returns else '01304a400223a342fee7')
        else:
            code = struct.pack('<5I', 0xE2800001, 0xE0222001, 0xE3A03002,
                               0xE1520003, 0xE12FFF1E if returns else 0xEAFFFFFE)
        u.mem_write(callback, code)
        registers = [UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3,
                     UC_ARM_REG_R4, UC_ARM_REG_R5, UC_ARM_REG_R6, UC_ARM_REG_R7,
                     UC_ARM_REG_R8, UC_ARM_REG_R9, UC_ARM_REG_R10, UC_ARM_REG_R11,
                     UC_ARM_REG_R12]
        u.reg_write(UC_ARM_REG_CPSR, 0x10 | flags)
        for reg, value in zip(registers, values):
            u.reg_write(reg, value)
        u.reg_write(UC_ARM_REG_R2, callback | int(thumb))
        u.reg_write(UC_ARM_REG_SP, 0x03000F80)
        u.reg_write(UC_ARM_REG_LR, 0xEEEEEEEE)
        writes, calls = [], []

        def write(uc, access, address, size, value, data):
            if MMIO <= address < MMIO + 16:
                writes.append((address - MMIO, size, value))

        def enter(uc, address, size, data):
            if address == callback:
                calls.append(([uc.reg_read(r) for r in registers],
                              uc.reg_read(UC_ARM_REG_SP) % 8))

        u.hook_add(UC_HOOK_MEM_WRITE, write)
        u.hook_add(UC_HOOK_CODE, enter)
        u.emu_start(site, site + 4, count=200)
        return (tuple(u.reg_read(r) for r in registers + [UC_ARM_REG_SP, UC_ARM_REG_LR]),
                u.reg_read(UC_ARM_REG_CPSR), writes, calls,
                struct.unpack('<I', u.mem_read(entry + COUNTER_OFFSET, 4))[0],
                u.reg_read(UC_ARM_REG_PC))

    def test_preserves_original_call_and_counts_only_returned_updates(self):
        rng = random.Random(20261202)
        for thumb in (False, True):
            for _ in range(128):
                values = [rng.getrandbits(32) for _ in range(13)]
                flags, counter = rng.randrange(16) << 28, rng.randrange(0xFFFFFFFE)
                reference = self.execute(False, thumb, values, flags, counter)
                result = self.execute(True, thumb, values, flags, counter)
                self.assertEqual(result[:2], reference[:2])
                self.assertEqual(result[3], reference[3])
                self.assertEqual(len(result[3]), 1)
                self.assertEqual(result[2], [(0, 4, counter + 1), (8, 4, values[1]),
                                            (12, 4, 0x02001000 | int(thumb)),
                                            (4, 4, counter + 1)])
                self.assertEqual(result[4], counter + 1)
                self.assertEqual(result[5], 0x02000004)

    def test_nonreturning_callback_has_no_completion_record(self):
        for thumb in (False, True):
            result = self.execute(True, thumb, list(range(13)), 0, returns=False)
            self.assertEqual([w[0] for w in result[2]], [0, 8, 12])
            self.assertNotEqual(result[5], 0x02000004)

    def test_wrap_is_explicit_zero_for_receiver_to_reject(self):
        result = self.execute(True, False, list(range(13)), 0, counter=0xFFFFFFFF)
        self.assertEqual(result[2][0], (0, 4, 0))
        self.assertEqual(result[2][-1], (4, 4, 0))

    def test_branch_bounds(self):
        for source, target in [(0, 1), (1, 0), (0, 0x02000008), (0x0200000C, 0)]:
            with self.assertRaises(ValueError):
                branch_link(source, target)


if __name__ == '__main__':
    unittest.main()
