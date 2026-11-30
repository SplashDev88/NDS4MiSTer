"""Collect isolated counter images and merge both valid combat routes."""
import fcntl
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import uuid
from build import E, work, root, manifest, b, rig, prepare_baseline

prepare_baseline()
cfg=rig.config()
assert os.environ['NDS_PROFILE_SSH_TARGET'] in cfg['ssh']
training=work/'training/recorder'
recorder=rig.load(E/'RECORDER.json')
assert rig.sha(training)==recorder['helper']
rig.STATE=E/'collector-state'
rig.STATE.mkdir(exist_ok=True)
if not (rig.STATE/'registry.json').exists():
    with rig.lock('registry'):
        base=rig.import_package(manifest['zip'],'Compositor training parent')
        rig.write(rig.STATE/'registry.json',dict(frozen=base['id'],rolling=base['id'],history=[]))
assert rig.bundle(rig.registry()['rolling'])['helper_sha256']==manifest['helper']
with rig.lock('registry'):
    if (E/'recorder-bundle.json').exists():
        target=rig.bundle(rig.load(E/'recorder-bundle.json')['id'])
    else:
        target=rig.register_helper(training,manifest['source'],'Instrumented compositor collector only')
        rig.write(E/'recorder-bundle.json',dict(id=target['id'],helper=target['helper_sha256']))
assert target['helper_sha256']==recorder['helper']
prior=E.with_name('dawn-arm-geometry-training-20261129')/'rig-state/runs'
template=rig.load(next(prior.glob('*/board-job.json')))
source=(rig.HERE/'board.py').read_text().split("if __name__ == '__main__':")[0]
rooms={}
for room in ('fight','bat'):
    receipt=E/(room+'-training.json')
    if not receipt.exists():
        job=dict(template,id='dawn-compositor-pgo-'+room+'-'+uuid.uuid4().hex[:9],
                 order=['A'],variants={'A':target},scene=cfg['scenes'][room])
        remote=source+'\nJOB='+repr(job)+'\n'+(E/'profile.inc').read_text()
        with (rig.HERE/'state/hardware.lock').open('a') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX)
            rig.prepare(cfg,[target],E)
            proc=subprocess.run(rig.ssh_args(cfg)+[shlex.join(['python3','-c',remote])],
                                check=True,capture_output=True,timeout=340)
            import json
            result=json.loads(proc.stdout)
            if result['status']!='COMPLETE' or not result['restored']:
                rig.write(E/(room+'-failed-'+job['id']+'.json'),result)
                raise RuntimeError(result)
            t=result['trials'][0]
            gcda=subprocess.check_output(rig.ssh_args(cfg)+[shlex.join(['cat',t['profile_path']])],timeout=45)
        assert t['scene_valid'] and t['clean_stop'] and t['zero_faults'] and t['helper_sha256']==recorder['helper']
        assert rig.digest(gcda)==t['profile_sha256']
        (E/(room+'.gcda')).write_bytes(gcda)
        rig.write(receipt,result)
    t=rig.load(receipt)['trials'][0]
    name=t['profile_filename']
    assert name==Path(name).name and name.endswith('GPU2D_Soft.cpp.gcda')
    assert rig.sha(E/(room+'.gcda'))==t['profile_sha256']
    folder=work/'training'/('profile-'+room)
    folder.mkdir(exist_ok=True)
    shutil.copy2(E/(room+'.gcda'),folder/name)
    rooms[room]=dict(sha256=t['profile_sha256'],seconds=t['seconds'],filename=name,
                     seed=t['seed_sha256'],frame_start=t['before']['frame'],frame_end=t['after']['frame'])
    print(room,t['profile_bytes'],'bytes',t['seconds'],'seconds',flush=True)
assert len({v['filename'] for v in rooms.values()})==1 and len({v['sha256'] for v in rooms.values()})==2
b.command('training',['arm-linux-gnueabihf-gcov-tool','merge','/trial/profile-fight','/trial/profile-bat','-o','/trial/merged'],'merge-profiles')
merged=work/'training/merged'/name
b.command('training',['arm-linux-gnueabihf-gcov-dump','-l','/trial/merged/'+name],'dump-merged')
dump=(E/'training-dump-merged.log').read_text()
assert 'runs=2' in dump and 'COUNTERS arcs' in dump and merged.read_bytes()[:4]==b'adcg'
shutil.copy2(merged,E/'compositor.gcda')
rig.write(E/'TRAINED.json',dict(sha256=rig.sha(merged),compiler_filename=name,rooms=rooms,
         source=manifest['source'],recorder=recorder['helper'],compiler_image=b.IMAGE))
