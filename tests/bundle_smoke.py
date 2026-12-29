"""Inspect a mounted local DMG candidate and smoke-test its bundled tools.

By default the public candidate must include the camera helpers.
Use --without-camera-helpers for a build from the public source archive.
--release also requires a Developer ID signature, the hardened runtime on our
executables, a stapled notarization ticket, and Gatekeeper acceptance.
--match-source compares every engine module with the current source tree.
"""
from pathlib import Path
import argparse,hashlib,json,os,plistlib,shutil,subprocess,tempfile,time


def check_engine(engine, work, env, movie):
    """Use only the mounted interpreter, packaged modules and scratch media."""
    def cli(*args, expected=0):
        result = subprocess.run([engine / '.venv/bin/python', '-m', 'dumptruck.cli', *args, '--json'],
                                cwd=engine, env=env, capture_output=True, text=True, timeout=120)
        assert result.returncode == expected, (args, result.stderr, result.stdout[-1500:])
        return [json.loads(line) for line in result.stdout.splitlines()]

    source = work / 'Card'
    targets = [work / 'West' / 'Raws', work / 'East' / 'Raws']
    for folder in [source / 'DCIM', *targets]:
        folder.mkdir(parents=True)
    shutil.copyfile(movie, source / 'DCIM' / 'Sample 01.mov')
    (source / 'DCIM' / 'Sample 01.xml').write_bytes(b'<sidecar/>')
    events = cli('offload', source, *targets, '--label', 'S001', '--no-report')
    final = events[-1]
    assert final['event'] == 'offload_complete' and final['ok'] and final['fully_verified'], final
    assert final['safe_to_wipe_source'] is False, final
    att = next(e for e in reversed(events) if e['event'] == 'attestation')
    assert att['source_scope'] == 'folder' and att['distinct_physical_devices'] < 2, att
    assert not att['eligible_for_approval'] and not att['safe_to_wipe_source'], att
    assert all(att[k] is True for k in ('source_fd_nocache', 'write_fd_nocache',
                                       'verify_fd_nocache', 'destination_readback')), att
    saved = next(e for e in events if e['event'] == 'report_written')['receipt_paths']
    assert len(set(saved)) == 3 and len({Path(p).read_bytes() for p in saved}) == 1, saved
    receipt = json.loads(Path(saved[0]).read_bytes())
    assert receipt['files_total'] == 2 and receipt['attestation']['safe_to_wipe_source'] is False
    for target in targets:
        roll = target / 'S001'
        for item in (source / 'DCIM').iterdir():
            assert item.read_bytes() == (roll / 'DCIM' / item.name).read_bytes()
        checked, = cli('verify', roll)
        assert checked['passed'] == 2 and checked['f_nocache'] is True, checked
    # Same path, size and modification time. A real verify must still find this.
    broken = targets[0] / 'S001' / 'DCIM' / 'Sample 01.mov'
    before = broken.stat()
    data = broken.read_bytes()
    broken.write_bytes(bytes([data[0] ^ 1]) + data[1:])
    os.utime(broken, ns=(before.st_atime_ns, before.st_mtime_ns))
    failed, = cli('verify', targets[0] / 'S001', expected=1)
    assert failed['failed'] == ['DCIM/Sample 01.mov'], failed
    print('Bundled offload matched both copies, wrote three identical receipts, '
          'held the card and detected a same-size rewrite.')


def check_camera_terms(engine, cameras, env):
    terms = (cameras / 'CAMERA_COMPONENT_TERMS.txt').read_bytes()
    assert terms.strip() and terms == (mount / 'Camera component terms.txt').read_bytes()
    if match_source:
        assert terms == (root / 'legal/CAMERA_COMPONENT_TERMS.txt').read_bytes()
    assert (cameras / 'Blackmagic-Third-Party-Licenses.txt').read_text().strip()
    arri = engine / 'tools/arri-probe'
    if arri.exists():
        assert (cameras / 'ARRI_COMPONENT_NOTICES.txt').read_text().strip()
        assert (cameras / 'ARRI_VERSION.txt').read_text().strip() == subprocess.check_output(
            [arri, '--version'], text=True, env=env, timeout=10).strip()
    # A packaging flag must not authorize a direct launch of the embedded CLI.
    child = dict(env, DUMPTRUCK_CAMERA_HELPERS='1')
    child.pop('DUMPTRUCK_CAMERA_TERMS_SHA256', None)
    check = 'from dumptruck.media import camera_helpers_enabled; print(camera_helpers_enabled())'
    for answer in (None, 'stale'):
        if answer:
            child['DUMPTRUCK_CAMERA_TERMS_SHA256'] = answer
        result = subprocess.check_output([engine / '.venv/bin/python', '-c', check],
                                         env=child, cwd=engine, text=True, timeout=15)
        assert result.strip() == 'False', 'Embedded CLI enabled helpers without current terms'
    print('Camera terms, notices, About credit and disabled-by-default helpers checked.')


def check_camera_samples(engine, work, env):
    # Call the helpers directly. An external application must not mask a bad bundle.
    for helper in ('arri', 'r3d', 'braw'):
        key = f'DUMPTRUCK_{helper.upper()}_SAMPLE'
        sample = env.get(key)
        if not sample:
            print(f'Skipped real {helper.upper()} decode. Set {key} to a local sample.')
            continue
        preview = work / f'{helper}-preview.jpg'
        meta = json.loads(subprocess.check_output(
            [engine / 'tools' / f'{helper}-probe', sample, preview], env=env, timeout=180))
        assert meta['resolution']['width'] > 0 and meta['resolution']['height'] > 0, meta
        assert meta['fps'] > 0 and meta.get('frame_count', meta.get('frames', 0)) > 0, meta
        assert preview.read_bytes().startswith(b'\xff\xd8') and preview.stat().st_size > 1024
        # A JPEG header alone is not proof of a decodable image.
        subprocess.run([engine / '.venv/bin/ffmpeg', '-v', 'error', '-xerror', '-i', preview,
                        '-frames:v', '1', '-f', 'null', '-'], check=True, env=env, timeout=30)
        print(f'Bundled {helper.upper()} helper decoded a real frame and returned clip metadata.')


root=Path(__file__).resolve().parent.parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--release', action='store_true')
parser.add_argument('--match-source', action='store_true')
parser.add_argument('--without-camera-helpers', action='store_true')
parser.add_argument('dmg', type=Path)
args = parser.parse_args()
release, match_source = args.release, args.match_source
helpers = not args.without_camera_helpers
if not helpers and os.environ.get('DUMPTRUCK_ARRI_APPROVED') == '1':
    parser.error('Unset DUMPTRUCK_ARRI_APPROVED for a build without camera helpers.')
# The checks below are asserts, which -O and PYTHONOPTIMIZE strip, so a run there would pass blind.
if not __debug__:
    raise SystemExit("bundle_smoke.py relies on assert; run without -O and with PYTHONOPTIMIZE unset")
dmg=args.dmg.resolve(strict=True)
def signature(path):
 return subprocess.run(['codesign','-dvvv',str(path)],capture_output=True,text=True).stderr
if release:
 subprocess.run(['codesign','--verify','--strict',str(dmg)],check=True)
 signed_image=signature(dmg)
 assert 'Authority=Developer ID Application:' in signed_image and 'Timestamp=' in signed_image
 subprocess.run(['xcrun','stapler','validate',str(dmg)],check=True,stdout=subprocess.DEVNULL)
 subprocess.run(['spctl','--assess','--type','open','--context','context:primary-signature',str(dmg)],check=True)
(root/".tmp_codex").mkdir(exist_ok=True)
# macOS may refuse to mount a disk image inside a checkout on an external
# volume. Keep the mount local even when the build and test media live there.
mount=Path(tempfile.mkdtemp(prefix='dumptruck-mount-'))
work=Path(tempfile.mkdtemp(prefix='candidate-check-',dir=root/'.tmp_codex'))
attached=False
try:
 subprocess.run(['hdiutil','attach','-readonly','-nobrowse','-mountpoint',str(mount),str(dmg)],check=True,stdout=subprocess.DEVNULL)
 attached=True
 app=mount/'Dumptruck.app';engine=app/'Contents/Resources/engine';bin=engine/'.venv/bin';legal=app/'Contents/Resources/legal'
 subprocess.run(['codesign','--verify','--deep','--strict',str(app)],check=True)
 if match_source:
  expected={p.name:p.read_bytes() for p in (root/'dumptruck').glob('*.py')}
  actual={p.name:p.read_bytes() for p in (engine/'dumptruck').glob('*.py')}
  assert actual==expected,('Bundled engine differs from checkout', [p for p in expected.keys() | actual.keys() if expected.get(p)!=actual.get(p)])
  print('All bundled engine modules match this checkout.')
 if release:
  subprocess.run(['spctl','--assess','--type','execute',str(app)],check=True)
  # The app carries its own ticket: Homebrew and a drag to Applications
  # both leave the DMG's ticket behind.
  subprocess.run(['xcrun','stapler','validate',str(app)],check=True,stdout=subprocess.DEVNULL)
  ours=[app,engine/'python/bin/python3.13',bin/'ffmpeg',bin/'ffprobe',bin/'prores-check']+[p for p in (engine/'tools').glob('*-probe')]
  for path in ours:
   info=signature(path)
   assert 'Authority=Developer ID Application:' in info,(path,'not Developer ID signed')
   assert 'runtime' in info.split('flags=')[1].split()[0],(path,'no hardened runtime')
   assert 'Timestamp=' in info,(path,'no secure timestamp')
  print('Developer ID, hardened runtime, timestamps, stapled ticket and Gatekeeper checks passed.')
 # ARRI's runtime may ship publicly only after ARRI approves the Licensed
 # Product (Partner Program section 3.3). Before that, only the build marked
 # for ARRI's review may carry it. Checked for every candidate, not only releases.
 arri=[p for p in (engine/'tools').rglob('*') if 'arri' in p.name.lower()]
 if arri and os.environ.get('DUMPTRUCK_ARRI_APPROVED')!='1':
  assert not release, 'An ARRI review build cannot pass public release checks'
  assert 'TEST BUILD FOR ARRI REVIEW ONLY' in (mount/'Read Me.txt').read_text(),('ARRI runtime in a public build before approval',arri[:3])
  print('ARRI runtime present: allowed only because this is the ARRI review build.')
 elif os.environ.get('DUMPTRUCK_ARRI_APPROVED')=='1':
  # Approval means ARRI is meant to ship. A build that lost it would still
  # say "bundled" in its Read Me, so check the files, not just the flag.
  assert (engine/'tools/arri-probe').is_file() and (engine/'tools/vendor/arri').is_dir() and 'bundled inside the app' in (mount/'Read Me.txt').read_text(),'DUMPTRUCK_ARRI_APPROVED=1 but this candidate has no ARRI runtime'
  print('ARRI runtime present with DUMPTRUCK_ARRI_APPROVED=1.')
 else:
  print('No ARRI runtime in this build.')
 if helpers:
  records=json.loads((legal/'cameras/CAMERA_RUNTIME_SHA256.json').read_text())
  assert records and (mount/'Camera component terms.txt').is_file()
 else:
  records={}
  assert not (engine/'tools').exists(), 'Open core includes camera helpers or vendor runtimes'
  assert not (legal/'cameras').exists() and not (mount/'Camera component terms.txt').exists()
  print('Open core has no proprietary camera helpers or runtimes.')
 # Ad-hoc vendor files are re-signed with ours for notarization; every other vendor byte must match.
 resigned={'tools/vendor/arri/arriimagesdk_plugins/libjpegxs-lib.dylib'}
 for name,want in records.items():
  if name in resigned:subprocess.run(['codesign','--verify','--strict',str(engine/name)],check=True);continue
  assert hashlib.sha256((engine/name).read_bytes()).hexdigest()==want,name
 assert 'Apache License' in (legal/'LICENSE').read_text()
 assert len(list((app/'Contents/Resources/sfx').rglob('*.mp3')))==9
 assert (app/'Contents/Resources/AppIcon.icns').is_file()
 ffsource=json.loads((engine/'legal/runtime-sources.json').read_text())['ffmpeg']
 assert hashlib.sha256((engine/'legal/ffmpeg'/ffsource['file']).read_bytes()).hexdigest()==ffsource['sha256']
 assert (engine/'legal/python/LICENSE.zlib-ng.txt').is_file()
 forbidden={'.h','.hpp','.cpp','.a'}
 assert not any(p.suffix in forbidden for p in (engine/'tools').rglob('*'))
 ff=bin/'ffmpeg';probe=bin/'ffprobe';movie=work/'sample.mov';thumb=work/'sample.jpg'
 flags=subprocess.check_output([str(ff),'-hide_banner','-buildconf'],text=True).split()
 assert {'--disable-gpl','--disable-nonfree','--disable-version3','--disable-network'} <= set(flags),flags
 assert not {'--enable-gpl','--enable-nonfree','--enable-version3','--enable-network'}.intersection(flags),flags
 subprocess.run([str(ff),'-v','error','-f','lavfi','-i','color=c=orange:s=320x240:r=24','-t','0.5','-c:v','mpeg4',str(movie)],check=True)
 info=json.loads(subprocess.check_output([str(probe),'-v','quiet','-print_format','json','-show_streams',str(movie)]))
 assert info['streams'][0]['width']==320
 subprocess.run([str(ff),'-v','error','-i',str(movie),'-frames:v','1',str(thumb)],check=True)
 assert thumb.stat().st_size>0
 # PNG video and OpenEXR need zlib, which --disable-autodetect can silently drop.
 for codec,suffix in [('png','mov'),('prores_ks','mov'),('exr','exr')]:
  sample=work/(codec+'.'+suffix);preview=work/(codec+'-preview.jpg')
  subprocess.run([str(ff),'-v','error','-f','lavfi','-i','color=c=orange:s=320x240:r=24','-frames:v','1','-c:v',codec,str(sample)],check=True)
  subprocess.run([str(ff),'-v','error','-i',str(sample),'-frames:v','1',str(preview)],check=True)
  assert preview.stat().st_size>0,codec
 # The ProRes bit check ships beside ffmpeg and must run on this bundle's build.
 sample=work/'prores_ks.mov'
 copied=subprocess.run([str(ff),'-v','error','-i',str(sample),'-map','0:v','-c','copy','-f','data','pipe:1','-map','0:v','-c','copy','-f','framecrc',str(work/'packets')],stdout=subprocess.PIPE,check=True).stdout
 walked=subprocess.run([str(bin/'prores-check')],input=copied,stdout=subprocess.PIPE,check=True).stdout.decode()
 assert walked==f'ok 0\ndone {len(copied)}\n',walked
 assert (work/'packets').stat().st_size>0
 assert 'videotoolbox' in subprocess.check_output([str(ff),'-hide_banner','-hwaccels'],text=True)
 env=dict(os.environ,PATH=str(bin)+':/usr/bin:/bin:/usr/sbin:/sbin',PYTHONDONTWRITEBYTECODE='1',
          PYTHONNOUSERSITE='1',DUMPTRUCK_HOME=str(work/'support'),HOME=str(work))
 for key in ('PYTHONHOME','PYTHONPATH','DUMPTRUCK_ENGINE_ROOT'):env.pop(key,None)
 reported=subprocess.check_output([str(bin/'python'),'-m','dumptruck.cli','--version'],cwd=engine,env=env,text=True).split()[1]
 plist=subprocess.check_output(['defaults','read',str(app/'Contents/Info.plist'),'CFBundleShortVersionString'],text=True).strip()
 assert plist==reported,('Info.plist version',plist,'engine version',reported)
 major,minor,patch=map(int,reported.split('.'))
 assert plistlib.loads((app/'Contents/Info.plist').read_bytes())['CFBundleVersion']==str(major*10000+minor*100+patch)
 # A public install must never consult a private release feed or external engine.
 assert 'DumptruckUpdateRepository' not in plistlib.loads((app/'Contents/Info.plist').read_bytes())
 assert not (app/'Contents/Resources/engine_root.txt').exists()
 channel=subprocess.check_output(['defaults','read',str(app/'Contents/Info.plist'),'DumptruckChannel'],text=True).strip()
 assert channel=='public',('Info.plist DumptruckChannel',channel)
 # The agent CLI ships in the engine and runs on the bundled Python. With no
 # app answering on the socket it must say so and exit 3. The path is short
 # because macOS caps socket paths at 103 bytes, which a deep checkout exceeds.
 launcher=app/'Contents/Resources/bin/dumptruck-ctl'
 if match_source:
  assert launcher.read_bytes()==(Path(__file__).resolve().parents[1]/'packaging/dumptruck-ctl').read_bytes()
 alias=work/'Dumptruck control'
 alias.symlink_to(launcher)
 commands=subprocess.check_output([str(alias),'--help'],cwd=work,env=env,text=True)
 assert 'events' in commands and 'backup' in commands, 'The launcher did not find the bundled controls'
 ctl=subprocess.run([str(launcher),'--socket',f'/tmp/dumptruck-smoke-{os.getpid()}.sock','status'],env=env,capture_output=True,text=True)
 assert ctl.returncode==3 and 'not answering' in ctl.stderr,('dumptruck-ctl',ctl.returncode,ctl.stderr)
 check_engine(engine,work,env,movie)
 if helpers:
  check_camera_terms(engine,legal/'cameras',env)
  check_camera_samples(engine,work,env)
  # Also check that the other helpers reject corrupt input.
  bad=work/'invalid.r3d';bad.write_bytes(b'not a camera clip\n'*256)
  for name,expected in [('r3d-probe',6),('braw-probe',5)]:
   result=subprocess.run([str(engine/'tools'/name),str(bad),str(work/(name+'.jpg'))],capture_output=True,text=True,env=env)
   assert result.returncode==expected,(name,result.returncode,result.stderr)
   print(name,'initialized and rejected corrupt input without crashing')
 print('Mounted DMG passed signatures, vendor hashes, artwork/sounds, offline notices, bundled Python, FFmpeg metadata and JPEG checks.')
finally:
 # macOS can hold a new volume for a few seconds after the last file closes.
 if attached:
  for attempt in range(15):
   if subprocess.run(['hdiutil','detach',str(mount)],capture_output=attempt<14,check=attempt==14).returncode==0: break
   time.sleep(2)
 mount.rmdir()
 shutil.rmtree(work,ignore_errors=True)
