"""Retrain only the current software rasterizer with play-scene captures."""
from pathlib import Path
import importlib.util
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile

E=Path(__file__).resolve().parent
root=E.parent.parent
sys.path.insert(0,str(root/'testing-rig/perf'))
import dawn_replay
import nds_perf as rig
parent_path=E.with_name('dawn-arm-remap-pages-20261129')/'build.py'
spec=importlib.util.spec_from_file_location('parent',parent_path)
parent=importlib.util.module_from_spec(spec);spec.loader.exec_module(parent)
b=parent.b
work=Path('/tmp/nds-dawn-raster-training-20261129')
selection=rig.load(E/'parent.json')
manifest=rig.load(selection['manifest'])
kit=Path(selection['kit'])
unit='third_party/melonDS/src'
object_dir='CMakeFiles/core.dir'
name='GPU3D_Soft.cpp'
flags_path=Path(unit)/object_dir/'flags.make'
profile='/trial/dawn-training'

def prepare_baseline():
    assert rig.sha(kit/'helper')==manifest['helper'] and rig.sha(manifest['zip'])==manifest['sha256']
    assert (kit/'melonds'/name).read_bytes()==parent.git('show',manifest['source']+':'+unit+'/'+name)
    work.mkdir(exist_ok=True)
    for role in ('control','training','trial'):
        if not (work/role).exists():subprocess.run(['cp','-cR',kit,work/role],check=True)
    service=kit.parent/'Hybrid3DService.cpp'
    assert service.read_bytes()==parent.git('show',manifest['source']+':src/replay/Hybrid3DService.cpp')
    shutil.copy2(service,work/'Hybrid3DService.cpp')
    assert rig.sha(work/'control/helper')==manifest['helper']
    b.E,b.W=E,work
    return manifest

def compile_raster(role, training):
    build=work/role/'build'
    lines=(build/flags_path).read_text().splitlines()
    options=[]
    for key in ('CXX_DEFINES','CXX_INCLUDES','CXX_FLAGS'):
        options.extend(shlex.split(next(l.split(' = ',1)[1] for l in lines if l.startswith(key+' ='))))
    assert '-fprofile-use=/tmp/nds-portrait-combo3-pgo' in options
    options=[s for s in options if not s.startswith(('-fprofile-','-Wno-error=coverage-mismatch'))]
    # The absolute translation-unit and object paths match between training and use.
    options+=['-fprofile-generate='+profile,'-fprofile-update=atomic'] if training else [
        '-fprofile-use='+profile,'-fprofile-correction','-fprofile-partial-training','-Werror=coverage-mismatch']
    compiler=['/usr/bin/arm-linux-gnueabihf-g++',*options,'-o',object_dir+'/'+name+'.o','-c','/work/'+unit+'/'+name]
    script='cd '+shlex.quote('/work/build-armhf/'+unit)+' && '+shlex.join(compiler)
    b.command(role,['sh','-ec',script],'raster-compile')
    b.command(role,['cmake','--build','.','--target','core','-j3'],'archive')

def training():
    out=work/'training'
    (out/'dawn-training').mkdir(exist_ok=True)
    if (E/'TRAINED.json').exists():
        t=rig.load(E/'TRAINED.json')
        assert t['source']==manifest['source'] and rig.sha(E/t['profile_name'])==t['sha256']
        return t
    assert not list((out/'dawn-training').glob('*.gcda')), 'Unverified prior counters'
    compile_raster('training',True)
    # Compile the small workload using the same target flags as the regular oracle.
    target='CMakeFiles/nds_approx_factor_snapshot_test.dir'
    opts=(out/'build'/target/'flags.make').read_text().splitlines()
    flags=[v for k in ('CXX_DEFINES','CXX_INCLUDES','CXX_FLAGS') for v in shlex.split(next(s.split(' = ',1)[1] for s in opts if s.startswith(k+' =')))]
    b.command('training',['arm-linux-gnueabihf-g++',*flags,'-fno-access-control','-c','/audit/probe.cpp','-o','/trial/trainer.o'],'probe-compile')
    args=shlex.split((out/'build'/target/'link.txt').read_text())
    args[args.index(target+'/tools/test_approx_factor_snapshot.cpp.o')]='/trial/trainer.o'
    args[args.index(target+'/src/melonds/HeadlessPlatform.cpp.o')]='CMakeFiles/nds_hybrid_3d_service.dir/src/melonds/HeadlessPlatform.cpp.o'
    args[args.index('-o')+1]='/trial/trainer'
    b.command('training',args+['-lgcov'],'trainer-link')
    cmds=['set -eu'];inputs=[]
    for room in ('fight','bat'):
        # The fight capture sequence switches to empty geometry after state 16.
        # Use six distinct populated captures from each room for moving-raster training.
        indices=(2,4,8,10,12,16) if room=='fight' else (4,8,12,16,20,24)
        for seq,i in enumerate(indices):
            fixture=Path('castlevania-row-reuse-performance-20261016')/('C9_'+room.upper()+'_SEQUENCE')/f'{i:02d}.gpu'
            dual=seq%2
            inputs.append(dict(room=room,capture=i,sha=rig.sha(root/'evidence'/fixture),dual=dual,frames=24))
            cmds.append(shlex.join(['/trial/trainer','/fixtures/'+str(fixture),'24','0',str(dual)]))
    (E/'train.sh').write_text('\n'.join(cmds)+'\n')
    b.command('training',['sh','/audit/train.sh'],'room-training',environment=dawn_replay.RASTER_ENV)
    log=(E/'training-room-training.log').read_text()
    assert 'profiling error' not in log and len([l for l in log.splitlines() if l.startswith('R ')])==12
    counters=list((out/'dawn-training').glob('*.gcda'))
    assert len(counters)==1 and counters[0].name.endswith('GPU3D_Soft.cpp.gcda') and counters[0].stat().st_size>8192
    dst=E/'raster.gcda';shutil.copy2(counters[0],dst)
    b.command('training',['arm-linux-gnueabihf-gcov-dump','-l',profile+'/'+counters[0].name],'profile-dump')
    t=dict(source=manifest['source'],source_sha256=rig.sha(kit/'melonds'/name),compiler_image=b.IMAGE,sha256=rig.sha(dst),
           bytes=dst.stat().st_size,profile_name=dst.name,compiler_filename=counters[0].name,inputs=inputs)
    rig.write(E/'TRAINED.json',t)
    return t

def build():
    prepare_baseline()
    t=training()
    profiles=work/'trial/dawn-training'
    profiles.mkdir(exist_ok=True)
    shutil.copy2(E/t['profile_name'],profiles/t['compiler_filename'])
    compile_raster('trial',False)
    b.command('trial',['cmake','--build','.','--target','nds_hybrid_3d_service','-j3'],'service')
    b.command('trial',['arm-linux-gnueabihf-strip','-o','/trial/helper','nds_hybrid_3d_service'],'strip')
    b.command('trial',['/trial/helper','--self-test'],'self-test')
    assert 'H3D_SERVICE_SELF_TEST_PASS' in (E/'trial-self-test.log').read_text()
    assert rig.sha(work/'trial/helper')!=manifest['helper']
    record_inputs(t)

def record_inputs(t):
    assert 'H3D_SERVICE_SELF_TEST_PASS' in (E/'trial-self-test.log').read_text()
    assert rig.sha(work/'trial/helper')!=manifest['helper'] and rig.sha(E/t['profile_name'])==t['sha256']
    # Record the private compiler inputs under their own git revision.
    rev=manifest['source']
    names={'tools/perf/dawn-raster-profile/'+n:(E/n).read_bytes() for n in ('TRAINED.json','raster.gcda','build.py','probe.cpp','workload.inc')}
    with tempfile.TemporaryDirectory() as scratch:
        env=dict(os.environ,GIT_INDEX_FILE=str(Path(scratch)/'index'))
        parent.git('read-tree',rev,env=env)
        for n,data in names.items():
            blob=parent.git('hash-object','-w','--stdin',input=data).decode().strip()
            parent.git('update-index','--add','--cacheinfo','100644',blob,n,env=env)
        tree=parent.git('write-tree',env=env,text=True).strip()
    ref='refs/heads/private/dawn-raster-training-20261129'
    if subprocess.run(['git','-C',parent.repo,'show-ref','--verify','--quiet',ref]).returncode:
        tip=parent.git('commit-tree',tree,'-p',rev,'-m','Train Dawn ARM software rasterizer on moving gameplay captures',text=True).strip()
        parent.git('update-ref',ref,tip,'0'*40)
    else:
        tip=parent.git('rev-parse',ref,text=True).strip()
        assert parent.git('rev-parse',tip+'^{tree}',text=True).strip()==tree
    rig.write(E/'sources.json',dict(baseline=rev,candidate=tip))
    print(tip,t['bytes'],rig.sha(work/'trial/helper'),flush=True)
if __name__=='__main__':build()
