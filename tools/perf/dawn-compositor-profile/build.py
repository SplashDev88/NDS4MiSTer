"""Train a single ARM translation unit on live Dawn compositor workloads."""
from pathlib import Path
import importlib.util
import os
import shlex
import shutil
import subprocess
import sys
import tempfile

E = Path(__file__).resolve().parent
root = E.parent.parent
spec = importlib.util.spec_from_file_location('prior', E.with_name('dawn-arm-geometry-training-20261129')/'build.py')
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)
rig, b = prior.rig, prior.b
manifest = rig.load(rig.load(E/'parent.json')['manifest'])
work = Path('/tmp/nds-dawn-compositor-training-20261129')
kit = Path(rig.load(E/'parent.json')['kit'])
filename = 'GPU2D_Soft.cpp'
svc = 'CMakeFiles/nds_hybrid_3d_service.dir'

def prepare_baseline(roles=('control','training','trial')):
    prior.E, prior.work, prior.kit, prior.manifest = E, work, kit, manifest
    prior.name, prior.profile = filename, '/trial/compositor-profile'
    return prior.prepare_baseline(roles)

def build_recorder():
    prepare_baseline()
    prior.compile_raster('training', True)
    original = (work/'Hybrid3DService.cpp').read_text()
    source = prior.parent.once(original, 'namespace {', (E/'collector.inc').read_text()+'\nnamespace {') if original.count('namespace {')==1 else original.replace('namespace {',(E/'collector.inc').read_text()+'\nnamespace {',1)
    source = prior.parent.once(source, 'bool apply_replay_packet(const ReplayPacket& packet)\n    {',
                               'bool apply_replay_packet(const ReplayPacket& packet)\n    {\n        collectCompositorCounters();')
    (work/'training/Recorder.cpp').write_text(source)
    build = work/'training/build'
    lines = (build/svc/'flags.make').read_text().splitlines()
    options = [v for key in ('CXX_DEFINES','CXX_INCLUDES','CXX_FLAGS') for v in shlex.split(next(l.split(' = ',1)[1] for l in lines if l.startswith(key+' =')))]
    b.command('training',['arm-linux-gnueabihf-g++',*options,'-I/work/src/replay','-c','/trial/Recorder.cpp','-o','/trial/recorder.o'],'recorder-compile')
    args=shlex.split((build/svc/'link.txt').read_text())
    args[args.index(svc+'/src/replay/Hybrid3DService.cpp.o')]='/trial/recorder.o'
    args[args.index('-o')+1]='/trial/recorder-with-symbols'
    b.command('training',args+['-lgcov'],'recorder-link')
    b.command('training',['arm-linux-gnueabihf-strip','-o','/trial/recorder','/trial/recorder-with-symbols'],'strip-recorder')
    b.command('training',['/trial/recorder','--self-test'],'recorder-self-test')
    assert 'H3D_SERVICE_SELF_TEST_PASS' in (E/'training-recorder-self-test.log').read_text()
    rig.write(E/'RECORDER.json',dict(helper=rig.sha(work/'training/recorder'),parent_source=manifest['source'],collector=rig.sha(E/'collector.inc')))
    print('Built training collector',flush=True)

def build_candidate():
    prepare_baseline()
    out=work/'trial/compositor-profile'
    data=rig.load(E/'TRAINED.json')
    assert rig.sha(E/'compositor.gcda')==data['sha256']
    out.mkdir(exist_ok=True)
    shutil.copy2(E/'compositor.gcda',out/data['compiler_filename'])
    prior.compile_raster('trial',False)
    assert 'warning:' not in (E/'trial-raster-compile.log').read_text()
    b.command('trial',['cmake','--build','.','--target','nds_hybrid_3d_service','-j3'],'service')
    b.command('trial',['arm-linux-gnueabihf-strip','-o','/trial/helper','nds_hybrid_3d_service'],'strip')
    b.command('trial',['/trial/helper','--self-test'],'self-test')
    assert 'H3D_SERVICE_SELF_TEST_PASS' in (E/'trial-self-test.log').read_text()
    assert rig.sha(work/'trial/helper') not in [manifest['helper'],rig.load(E/'RECORDER.json')['helper']]
    recorded=['compositor.gcda','TRAINED.json','collector.inc','profile.inc','build.py','capture.py']
    with tempfile.TemporaryDirectory() as temporary:
        env=dict(os.environ,GIT_INDEX_FILE=str(Path(temporary)/'index'))
        git=prior.parent.git
        git('read-tree',manifest['source'],env=env)
        for name in recorded:
            blob=git('hash-object','-w','--stdin',input=(E/name).read_bytes()).decode().strip()
            git('update-index','--add','--cacheinfo','100644',blob,'tools/perf/dawn-compositor-profile/'+name,env=env)
        tree=git('write-tree',env=env,text=True).strip()
    ref='refs/heads/private/dawn-compositor-training-20261129'
    if subprocess.run(['git','-C',prior.parent.repo,'show-ref','--verify','--quiet',ref]).returncode:
        tip=git('commit-tree',tree,'-p',manifest['source'],'-m','Train the ARM compositor on live Dawn combat',text=True).strip()
        git('update-ref',ref,tip,'0'*40)
    else:
        tip=git('rev-parse',ref,text=True).strip()
        assert git('rev-parse',tip+'^{tree}',text=True).strip()==tree
    rig.write(E/'sources.json',dict(baseline=manifest['source'],candidate=tip))
    print(tip,rig.sha(work/'trial/helper'),flush=True)

if __name__=='__main__':
    {'recorder':build_recorder,'candidate':build_candidate}[sys.argv[1]]()
