#define NDS4MISTER_H3D_TEST_INSTRUMENTATION 1
#include "replay/Hybrid3DAbi.h"
#include <vector>
#include <cassert>
#include <iostream>
using namespace nds4mister::h3d;
int main(){
 for(bool wc:{false,true}){
  Header h{};h.magic=Magic;h.fpga_session=h.accepted_session=h.quiesce_request=h.quiesce_ack=7;
  auto g=h;
  std::vector<uint32_t> a(FullFrameBankCount*FullFrameBankStride/4,0x76543210),b=a,t(PlanePixels,1),d(PlanePixels,3);
  FullFramePublisher x(h,a.data(),wc),y(g,b.data(),wc);
  std::array<uint64_t,PlaneHeight> ids {}; ids.fill(1);
  unsigned skips=0;
  for(unsigned f=0;f<256;f++){
   t[f*17%PlanePixels]^=31;
   if(f==22||f==40||f==128) {
     unsigned i=f==22?PlanePixels-1:f==40?0:PlanePixels/2;
     d[i]^=8;
     ids[i/PlaneWidth]=f;
   }
   if(f>=166){ unsigned y=(f*37)%PlaneHeight; ids[y]=f; d[y*PlaneWidth+17]^=32; }
   if(f==204)ids[100]=0;
   if(f==60||f==90||f==120){
    if(f==60){++h.quiesce_request;++h.quiesce_ack;}
    if(f==90){++h.accepted_session;++h.fpga_session;}
    if(f==120){h.frame_publish_sequence+=2;h.frame_ack_sequence+=2;}
    g=h;std::fill(a.begin(),a.end(),0x22222222);b=a;
   }
   if(f==145){
    full_frame_before_commit_test_hook=+[](Header* h){++h->quiesce_request;};
    assert(!x.publish(h.fpga_session,f,t.data(),d.data(),true));
    full_frame_before_commit_test_hook=nullptr;
    --h.quiesce_request;
    std::fill(a.begin(),a.end(),0x11111111);b=a;
   }
   const bool packed=f!=160;
   assert(x.publish(h.fpga_session,f,t.data(),d.data(),packed,&ids));
   assert(y.publish(g.fpga_session,f,t.data(),d.data(),packed));
   assert(a==b && h.frame.bank==g.frame.bank && h.frame_publish_sequence==g.frame_publish_sequence);
   if(x.last_store_count()<PlanePixels*2)skips++;
   assert(!x.publish(h.fpga_session,f,t.data(),d.data(),true));
   h.frame_ack_sequence=h.frame_publish_sequence;g.frame_ack_sequence=g.frame_publish_sequence;
  }
  assert(wc?skips>200:skips==0);
  std::cout<<"256 frames, wc="<<wc<<", skipped="<<skips<<", bank contents exact\n";
 }
}
