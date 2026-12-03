# SPDX-License-Identifier: GPL-3.0-only
"""Generate disabled diagnostic recipes from exact, locally owned MKDS ROMs.

Writes addresses/patch bytes and validation metadata only, never ROM images.
The ordinary guest catalog is not edited. These recipes are NOT native
qualified and require the diagnostic marker receiver before hardware use.
"""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import struct
import sys
import zlib

HERE = Path(__file__).resolve().parent
FMV = HERE.parent / 'tools/standalone_host/fmv'
sys.path.insert(0, str(FMV))
from ndspy import code, codeCompression
from guest_byte_patch import assemble, extend_relocated_itcm
from prepare import Source, require
from mkds_logic_hook import wrapper, branch_link


IDENTITIES = {
    '0ea8a91a0ae3e9db26337c25a6a8568f6737fa36c1e0761988c0fa0ecbf210ed': ('AMCE', 0),
    'd1dd7a96e6c8c912faac2e4accb83682de0f42bac34f1ad5313d6cb78fb8d225': ('AMCP', 0),
    'dc20205921af99f6b3bfd36a50d9bb0077799a1c432432cc984594d2da0c31ec': ('AMCJ', 0x24),
}


def prepare(source, catalog):
    digest = source.sha256()
    require(digest in IDENTITIES, 'Unreviewed ROM identity: no marker recipe')
    game, shift = IDENTITIES[digest]
    matches = [e for e in catalog['entries'] if e['manifest'].get('rom_sha256') == digest]
    require(len(matches) == 1, 'Missing or ambiguous private.3 base recipe')
    entry = copy.deepcopy(matches[0])
    manifest = entry['manifest']
    require(manifest['game_code'] == game and manifest['revision'] == 0 and
            manifest['delivery'] == 'relocated_arm9' and len(manifest['patches']) == 1,
            'Unexpected base patch delivery')
    recipe = manifest['patches'][0]
    require(recipe['id'] == 'figure8-frame-budget', 'Unexpected base patch')
    header = source.read(0, 512)
    offset, _, base, size = struct.unpack_from('<4I', header, 0x20)
    original = source.read(offset, size)
    require(hashlib.sha256(original).hexdigest() == manifest['arm9_sha256'], 'ARM9 identity differs')
    decoded = bytearray(codeCompression.decompress(original))
    arm = code.MainCodeFile(original, base)
    require(base == 0x02000000 and arm.codeSettingsOffs == 0xB4C and
            len(arm.sections) == 3 and arm.sections[1].ramAddress == 0x01FF8000 and
            len(arm.sections[1].data) == 0x7FA0 and arm.sections[1].bssSize == 0,
            'Reviewed ARM9/ITCM layout differs')
    # Both update_fn calls (+4) are distinct from the two vblank_fn calls (+0xc).
    contexts = [
        (0x48D4C + shift, '042099e5000052e30300000a001094e50a00a0e1e41091e532ff2fe1', 24),
        (0x4918C + shift, '042099e5000052e30400000a' +
         ('40169fe5' if game == 'AMCJ' else '1c169fe5') +
         '0000a0e3001091e5e41091e532ff2fe1', 28),
    ]
    guards = []
    for at, expected, call_offset in contexts:
        expected = bytes.fromhex(expected)
        require(decoded[at:at+len(expected)] == expected, 'Scene update callback context differs')
        site = at + call_offset
        recipe['edits'].append(dict(offset=site, before='32ff2fe1',
                                    after=branch_link(base+site, 0x01FFFFA0).hex()))
        guards.append(dict(address=f'0x{base+at:08x}', original=expected.hex(),
                           call_address=f'0x{base+site:08x}', role='SceneInfo.update_fn'))
    for at, call_offset in [(0x48EEC + shift, 24), (0x49308 + shift, 28)]:
        require(decoded[at:at+4] == bytes.fromhex('0c2099e5') and
                decoded[at+call_offset:at+call_offset+4] == bytes.fromhex('32ff2fe1'),
                'VBlank callback exclusion differs')
    table = struct.unpack_from('<I', decoded, 0xB4C)[0] - base
    extension = dict(settings_offset=0xB4C, arena_offset=0xF028, entry_address=0x01FFFFA0,
                     table_before=decoded[table:table+24].hex(), text=wrapper().hex())
    for edit in recipe['edits']:
        at, before, after = edit['offset'], bytes.fromhex(edit['before']), bytes.fromhex(edit['after'])
        require(len(before) == len(after) and decoded[at:at+len(before)] == before,
                'Original base/marker instructions differ')
        decoded[at:at+len(after)] = after
    require(struct.unpack_from('<I', decoded, recipe['settings_word'])[0] == base+size,
            'Original compression settings differ')
    struct.pack_into('<I', decoded, recipe['settings_word'], 0)
    decoded = extend_relocated_itcm(decoded, base, extension)
    rebuilt = code.MainCodeFile(decoded, base)
    require(len(rebuilt.sections) == 3 and rebuilt.sections[1].data == arm.sections[1].data + wrapper()
            and rebuilt.sections[2].data == arm.sections[2].data
            and rebuilt.sections[2].ramAddress == arm.sections[2].ramAddress,
            'Autoload reconstruction changed another section')
    recipe.update(id='figure8-frame-budget-with-logic-markers-diagnostic', enabled=False,
                  itcm_extension=extension, output_sha256=hashlib.sha256(decoded).hexdigest(),
                  notes='Diagnostic update begin/end wrapper; retains private.3 wait patch. '
                        'Native validation and overhead unknown. Never a performance patch.',
                  scratch_bytes=88, hook='0x01ffffa0')
    entry['patch_ids'] = [recipe['id']]
    manifest['scope'] = 'Disabled diagnostic recipe. Explicit isolated kit only; no native qualification.'
    image, report = assemble(source, manifest, entry['patch_ids'])
    require(report['state'] == 'applied_to_virtual_image', 'Diagnostic recipe rejected: '+str(report))
    changed_header = b''.join(image.blocks(0, 512))
    output_offset, _, output_base, output_size = struct.unpack_from('<4I', changed_header, 0x20)
    delivered = b''.join(image.blocks(output_offset, output_offset+output_size))
    require(output_base == base and delivered == decoded, 'Virtual delivery differs from decoded proof')
    original_image, disabled = assemble(source, manifest, [])
    require(disabled['state'] == 'unchanged' and not original_image.patches, 'Disabled path changes ROM')
    source.unchanged()
    proof = dict(game_code=game, revision=0, source_sha256=digest,
                 source_header_crc32=f'{zlib.crc32(header[:352]):08x}',
                 prepared_header_crc32=f'{zlib.crc32(changed_header[:352]):08x}',
                 prepared_arm9_sha256=recipe['output_sha256'], wrapper_sha256=hashlib.sha256(wrapper()).hexdigest(),
                 wrapper_bytes=len(wrapper()), remaining_itcm_arena_bytes=8,
                 contexts=guards, vblank_callbacks_unchanged=True,
                 native_validated=False, measured_gain=None, default_enabled=False,
                 limitation='No gameplay/cup/battle, marker receiver, physical-frame association or observer-overhead validation.')
    return entry, proof


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rom', type=Path, action='append', required=True)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    require(not args.out.exists(), 'Output already exists')
    catalog = json.loads((FMV/'guest_catalog.json').read_text())
    entries, proofs = [], []
    for path in args.rom:
        with path.open('rb') as f:
            entry, proof = prepare(Source(f.fileno()), catalog)
        require(proof['game_code'] not in [p['game_code'] for p in proofs], 'Duplicate game code')
        entries.append(entry)
        proofs.append(proof)
    args.out.mkdir(parents=True)
    for entry, proof in zip(entries, proofs):
        (args.out/(proof['game_code']+'.json')).write_text(json.dumps(entry, indent=2)+'\n')
    (args.out/'catalog.json').write_text(json.dumps(dict(catalog_version=catalog['catalog_version'], entries=entries), indent=2)+'\n')
    (args.out/'VALIDATION.json').write_text(json.dumps(proofs, indent=2)+'\n')
    print(json.dumps(proofs, indent=2))


if __name__ == '__main__':
    main()
