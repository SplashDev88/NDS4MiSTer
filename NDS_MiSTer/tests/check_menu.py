"""Check the stock Main configuration, bit allocation and button order."""
from pathlib import Path
import re

source = (Path(__file__).resolve().parents[1] / "GuardianDS.sv").read_text()
menu = ''.join(re.findall(r'"([^"]*)"', source.split('localparam CONF_STR = {', 1)[1].split('};', 1)[0]))
assert len(menu) < 10239 and all(len(part) <= 2048 for part in menu.split(';'))
name, state, *items = menu.split(';')
assert (name, state) == ("NDS", "SS26000000:401000")
assert [row for row in items if row.startswith("V,")] == ["V,NDS4MiSTer 2.0.1"]
assert [s for s in items if ',FPS Counter,' in s] == ['P1O[19:18],FPS Counter,Off,Simple,Detailed']
assert ".fps_sel(status[19:18]==3 ? 2'd0 : status[19:18])" in source
assert [s for s in items if ',Screen Gap,' in s] == ['P1O[42:40],Screen Gap,8 Pixels,None,16 Pixels,24 Pixels,48 Pixels']
# H2 and h2 expose mutually exclusive labels for the same enabled field.
order_rows = [s for s in items if ',Screen Order,' in s]
assert order_rows == ['H2P1O[14],Screen Order,Main First,Touch First',
                      'h2P1O[14],Screen Order,Normal,Swapped']
assert items[0] == 'D8FS1,NDS,Load *.NDS,28000000'
assert items[-3] == 'J1,A,B,X,Y,L,R,Select,Start,Touch,Screen Peek,Blow into Mic,Cycle Video Layout'
assert items[-2] == 'jn,A,B,X,Y,L,R,Select,Start,R3,L2,R2,L3'
assert len(items[-2].split(',')) == len(items[-3].split(','))
expected = [
    {'Load *.NDS', 'Boot DS firmware', 'Save state (Alt-F1)', 'Load state (F1)',
     'Save to SDCard', 'Digital Layout', 'Analog Screen', 'Display options', 'Touch Controls', 'Lid', 'Reset',
     'Load DS firmware', 'Load ARM9 BIOS', 'Load ARM7 BIOS'},
    {'Video Rotation', 'Touch Rotation', 'Screen Order', 'Screen Gap', 'Scaling',
     'FPS Counter', 'Direct Video Target', '3D Anti-aliasing', '3D Resolution', 'Pixel Grid'},
    {'Right Stick Range', 'Touchpad Sensitivity', 'Left Stick D-pad'}
]
pages = [set() for _ in expected]
bits = set()
files = set()
assert items[-4].startswith("I,Save error")
assert 'D7P1O[20],3D Anti-aliasing,On,Off' in items
for item in items[:-4]:
    if item in ('-', order_rows[1]):
        continue
    body = re.sub(r'^(?:[HhD][0-8])+', '', item)
    pg = int(body[1]) if body.startswith('P') and body[2] != ',' else 0
    if pg:
        body = body[2:]
    key, label, *choices = body.split(',')
    if key.startswith('F'):
        files.add(int(key[-1]))
        label = choices[0]
    elif not key.startswith('P'):
        hi, *rest = (int(n) for n in re.fullmatch(r'[OR]\[(\d+(?::\d+)?)\]', key)[1].split(':'))
        lo = rest[0] if rest else hi
        assert 0 <= lo <= hi < 128 and not bits.intersection(range(lo, hi+1))
        bits.update(range(lo, hi+1))
        if key.startswith('O'):
            assert 1 < len(choices) <= 2**(hi-lo+1), item
        else:
            assert lo == hi and not choices, item
    assert label not in pages[pg]
    pages[pg].add(label)
assert 'D4P1O[25:24],Pixel Grid,Off,Light,Medium,Strong' in items
assert [s for s in items if s.startswith('D4')] == ['D4P1O[25:24],Pixel Grid,Off,Light,Medium,Strong']
assert pages == expected and bits == (set(range(36)) - {3,15,16}) | {40,41,42} and files == {1,2,3,4}
assert not any(s.startswith("P3") for s in items)
lid = items.index('O[4],Lid,Open,Closed')
assert items[lid+1:lid+3] == ['-', 'R[0],Reset']
display = items.index('P1,Display options')
assert items[display-2:display] == [
    'O[10:8],Digital Layout,Top/bottom,Large Main,Large Touch,Main,Touch,Side-by-side',
    'O[11],Analog Screen,Main,Touch',
]
assert 'Touch cursor' not in menu and 'status[37:36]' not in source
assert 'wire cursor = cursor_visible;' in source
assert 'status[39:38]' not in source and 'status[3]' not in source

# Evaluate Main's hide-if-set Hn, hide-if-clear hn, and disable-if-set Dn.
# The second row always offers exactly one action, including on a fresh boot.
for mask in range(128):
    visible = []
    for item in items[1:5]:
        guards = re.findall(r'([HhD])([0-8])',item.split(',')[0])
        hidden = disabled = False
        for flag,bit in guards:
            active = bool(mask & (1 << int(bit)))
            if flag == 'D':
                disabled |= active
            else:
                hidden |= active == (flag == 'H')
        if not hidden:
            visible.append((re.sub(r'^(?:[HhD][0-8])+', '',item),disabled))
    want = ('FC4,BINROM,Load DS firmware' if not mask & 1 else
            'FC2,BINROM,Load ARM9 BIOS' if not mask & 32 else
            'FC3,BINROM,Load ARM7 BIOS' if not mask & 64 else
            'R[7],Boot DS firmware')
    assert visible == [(want,bool(mask & 8))], (mask,visible)
print(f"PASS NDS OSD, 3 pages, 12 mapped buttons, main layout rows, reset separator, 128 firmware mask cases")
