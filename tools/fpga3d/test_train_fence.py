from pathlib import Path
import sys,os,subprocess,tempfile
repo=Path(sys.argv[1]) if len(sys.argv)>1 else Path(__file__).resolve().parents[2]
src=repo/'src/replay'
s=(src/'Hybrid3DService.cpp').read_text()
h=(src/'Hybrid3DFramePacket.h').read_text()
en=h[h.index('enum class RecordKind'):].split('};',1)[0]+'};'
ge=s[s.index('    static bool geometry_record_kind('):].split('\n    }',1)[0]+'\n    }'
expr=s.split('if (map_rows_.count && !geometry_record_kind(kind) &&',1)[1].split('&&\n                !draw_pending_map_rows()',1)[0]
assert 'if (!frame_packet::valid_readback_fence(record) || packet_saw_swap_)' in s
assert 'return publish_gx_readback(session_, record.address_or_aux);' in s
reply=s.split('    bool publish_gx_readback(',1)[1].split('    bool publish_prefix_snapshot(',1)[0]
assert reply.index('advance_packet_geometry()')<reply.index('flush_pending_geometry();')<reply.index('gx_readback::capture(')<reply.index('gx_readback::publish(')
test=r'''
#include <cstdint>
#include <cassert>
#define NDS4MISTER_LOGIC_MARKERS 1
namespace frame_packet { @enum }
namespace fpga3d { bool spiritShadowStrips, sequelBands; }
struct { unsigned count; bool modelCapture; } map_rows_;
@geometry
int main(){
    using K=frame_packet::RecordKind;
    for(unsigned i=0;i<8192;++i){
        auto kind=K(i&255);
        map_rows_.count=(i&256)?((i&512)?190:1):0;
        map_rows_.modelCapture=i&1024;
        fpga3d::spiritShadowStrips=i&2048;
        fpga3d::sequelBands=i&4096;
        bool drain=map_rows_.count && !geometry_record_kind(kind) && @expr;
        bool expected=map_rows_.count && kind!=K::GxCommand && kind!=K::GxPacked && kind!=K::HBlank;
        if(kind==K::GxRegister) expected&=map_rows_.modelCapture;
        if(kind==K::GxReadbackFence) expected&=map_rows_.modelCapture && (!fpga3d::spiritShadowStrips || fpga3d::sequelBands);
        assert(drain==expected);
    }
}
'''
with tempfile.TemporaryDirectory() as d:
    exe=Path(d)/'test'
    subprocess.run([os.getenv('CXX','clang++'),'-O2','-std=c++17','-fsanitize=address,undefined','-fno-sanitize-recover=all','-x','c++','-','-o',exe],input=test.replace('@enum',en).replace('@geometry',ge).replace('@expr',expr).encode(),check=True)
    subprocess.run([exe],check=True)
    print('PASS 8192 drain boundary cases and ordered readback checks')
