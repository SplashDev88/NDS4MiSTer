from pathlib import Path
import os,sys,subprocess,tempfile
repo=Path(sys.argv[1]) if len(sys.argv)>1 else Path(__file__).resolve().parents[2]
s=(repo/'src/replay/Hybrid3DService.cpp').read_text()
row=s[s.index('    struct PendingMapRows {'):s.index('    } map_rows_;')]+'};'
test=r'''
#include <cassert>
#include <cstdint>
#include <algorithm>
#include <vector>
namespace fpga3d { constexpr bool unovaIndexedTextures=false; }
@rows
int main(){
  using P = PendingMapRows;
  constexpr unsigned race=0x40011c05u;
  for(unsigned n:{0u,128u,129u,2048u,2049u})for(unsigned flags=0;flags<32;flags++) {
    bool ok=n>128 && n<=2048 && !(flags&17u);
    assert(P::kartScene(0x1f108u,race,race,0x1d,n,flags)==ok);
    assert(!P::kartScene(0,race,race,0x1d,n,flags));
    assert(!P::kartScene(0x1f108u,race^1,race,0x1d,n,flags));
    assert(!P::kartScene(0x1f108u,race,race,0x0d,n,flags));
  }
  for (int d=0;d<2;d++) {
    unsigned ctrl=d?0x80330010u:0x80320010u, dest=d?8u:4u, display=d?0x19118u:0x11118u;
    for(unsigned bank=0;bank<16;bank++)for(unsigned f=0;f<32;f++)
    for(unsigned n:{0u,1u,17u,127u,128u,2048u,2049u})for(unsigned mode:{0x5a9u,0x5b9u,0x5a8u,0u}){
      bool ok=(dest&bank)&& (f&4u)&&!(f&16u)&&(n>=128||(n&&f==5u))&&n<=2048&&(mode==0x5a9||mode==0x5b9);
      assert(P::trainScene(ctrl,bank,display,0x40211835,mode,n,f)==ok);
      assert(!P::trainScene(ctrl^0x10000,bank,display,0x40211835,mode,n,f));
      assert(!P::trainScene(ctrl,bank,display^0x8000,0x40211835,mode,n,f));
      assert(!P::trainScene(ctrl,bank,display,0x40211834,mode,n,f));
    }
  }
  for(unsigned n=1;n<=191;n++)for(unsigned fail=0;fail<=n;fail++){
     P x; x.frame=0xffffffffu; x.count=n; x.modelCapture=true;
     assert(!x.accepts(0,n) && !x.accepts(x.frame,n+1) && x.accepts(x.frame,n)==(n<191));
     unsigned begun=1,done=0;
     bool ok=x.drain([&](unsigned l,unsigned f){assert(l==begun && done==begun && f==x.frame);begun++;return true;},
                     [&](unsigned l,unsigned f){assert(l==done && l+1==begun && f==x.frame);done++;return l!=fail;});
     assert(!x.count && ok==(fail==n) && done==std::min(n,fail+1));
  }
}
'''
with tempfile.TemporaryDirectory() as d:
    exe=Path(d)/'test'
    subprocess.run([os.getenv('CXX','clang++'),'-O2','-std=c++17','-fsanitize=address,undefined','-fno-sanitize-recover=all','-x','c++','-','-o',exe],input=test.replace('@rows',row).encode(),check=True)
    subprocess.run([exe],check=True)
    print('PASS Kart race guards, 28672 camera cases plus wrong bank, display and layer controls and all row drains')
