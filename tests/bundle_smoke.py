"""Inspect a mounted local DMG candidate and smoke-test its bundled tools.

Usage: python3 tests/bundle_smoke.py [--release] /absolute/path/to/candidate.dmg
Requires a candidate built with DUMPTRUCK_CAMERA_HELPERS=1.
--release also requires a Developer ID signature, the hardened runtime on our
executables, a stapled notarization ticket, and Gatekeeper acceptance.
"""
from pathlib import Path
import hashlib,json,os,plistlib,shutil,subprocess,tempfile,sys,time
root=Path(__file__).resolve().parent.parent
args=sys.argv[1:];release='--release' in args;args=[a for a in args if a!='--release']
if len(args) != 1:
    raise SystemExit("Usage: python3 tests/bundle_smoke.py [--release] /path/to/candidate.dmg")
# The checks below are asserts, which -O and PYTHONOPTIMIZE strip, so a run there would pass blind.
if not __debug__:
    raise SystemExit("bundle_smoke.py relies on assert; run without -O and with PYTHONOPTIMIZE unset")
dmg=Path(args[0]).resolve()
def signature(path):
 return subprocess.run(['codesign','-dvvv',str(path)],capture_output=True,text=True).stderr
if release:
 subprocess.run(['xcrun','stapler','validate',str(dmg)],check=True,stdout=subprocess.DEVNULL)
 subprocess.run(['spctl','--assess','--type','open','--context','context:primary-signature',str(dmg)],check=True)
(root/".tmp_codex").mkdir(exist_ok=True)
mount=Path(tempfile.mkdtemp(prefix='candidate-mount-',dir=root/'.tmp_codex'))
work=Path(tempfile.mkdtemp(prefix='candidate-check-',dir=root/'.tmp_codex'))
subprocess.run(['hdiutil','attach','-readonly','-nobrowse','-mountpoint',str(mount),str(dmg)],check=True,stdout=subprocess.DEVNULL)
try:
 app=mount/'Dumptruck.app';engine=app/'Contents/Resources/engine';bin=engine/'.venv/bin';legal=app/'Contents/Resources/legal'
 subprocess.run(['codesign','--verify','--deep','--strict',str(app)],check=True)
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
  assert 'TEST BUILD FOR ARRI REVIEW ONLY' in (mount/'Read Me.txt').read_text(),('ARRI runtime in a public build before approval',arri[:3])
  print('ARRI runtime present: allowed only because this is the ARRI review build.')
 elif os.environ.get('DUMPTRUCK_ARRI_APPROVED')=='1':
  # Approval means ARRI is meant to ship. A build that lost it would still
  # say "bundled" in its Read Me, so check the files, not just the flag.
  assert (engine/'tools/arri-probe').is_file() and (engine/'tools/vendor/arri').is_dir() and 'bundled inside the app' in (mount/'Read Me.txt').read_text(),'DUMPTRUCK_ARRI_APPROVED=1 but this candidate has no ARRI runtime'
  print('ARRI runtime present with DUMPTRUCK_ARRI_APPROVED=1.')
 else:
  print('No ARRI runtime in this build.')
 records=json.loads((legal/'cameras/CAMERA_RUNTIME_SHA256.json').read_text())
 # Ad-hoc vendor files are re-signed with ours for notarization; every other vendor byte must match.
 resigned={'tools/vendor/arri/arriimagesdk_plugins/libjpegxs-lib.dylib'}
 for name,want in records.items():
  if name in resigned:subprocess.run(['codesign','--verify','--strict',str(engine/name)],check=True);continue
  assert hashlib.sha256((engine/name).read_bytes()).hexdigest()==want,name
 assert 'Apache License' in (legal/'LICENSE').read_text()
 assert len(list((app/'Contents/Resources/sfx').rglob('*.mp3')))==9
 assert (app/'Contents/Resources/AppIcon.icns').is_file()
 assert (engine/'legal/ffmpeg'/json.loads((engine/'legal/runtime-sources.json').read_text())['ffmpeg']['file']).is_file()
 assert (engine/'legal/python/LICENSE.zlib-ng.txt').is_file()
 forbidden={'.h','.hpp','.cpp','.a'}
 assert not any(p.suffix in forbidden for p in (engine/'tools').rglob('*'))
 ff=bin/'ffmpeg';probe=bin/'ffprobe';movie=work/'sample.mov';thumb=work/'sample.jpg'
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
 env=dict(os.environ,PATH=str(bin)+':/usr/bin:/bin:/usr/sbin:/sbin',PYTHONDONTWRITEBYTECODE='1')
 reported=subprocess.check_output([str(bin/'python'),'-m','dumptruck.cli','--version'],cwd=engine,env=env,text=True).split()[1]
 plist=subprocess.check_output(['defaults','read',str(app/'Contents/Info.plist'),'CFBundleShortVersionString'],text=True).strip()
 assert plist==reported,('Info.plist version',plist,'engine version',reported)
 # A public install must never consult a private release feed or external engine.
 assert 'DumptruckUpdateRepository' not in plistlib.loads((app/'Contents/Info.plist').read_bytes())
 assert not (app/'Contents/Resources/engine_root.txt').exists()
 channel=subprocess.check_output(['defaults','read',str(app/'Contents/Info.plist'),'DumptruckChannel'],text=True).strip()
 assert channel=='public',('Info.plist DumptruckChannel',channel)
 # The agent CLI ships in the engine and runs on the bundled Python. With no
 # app answering on the socket it must say so and exit 3. The path is short
 # because macOS caps socket paths at 103 bytes, which a deep checkout exceeds.
 ctl=subprocess.run([str(bin/'python'),str(engine/'dumptruck/ctl.py'),'--socket',f'/tmp/dumptruck-smoke-{os.getpid()}.sock','status'],env=env,capture_output=True,text=True)
 assert ctl.returncode==3 and 'not answering' in ctl.stderr,('dumptruck-ctl',ctl.returncode,ctl.stderr)
 # A bundled-only regression check. A Reference Tool fallback would hide
 # a broken display transform on older ALEXA Mini clips.
 sample=os.environ.get('DUMPTRUCK_ARRI_SAMPLE')
 if sample:
  preview=work/'arri-preview.jpg'
  meta=json.loads(subprocess.check_output([str(engine/'tools/arri-probe'),sample,str(preview)],env=env,timeout=180))
  assert meta['resolution']['width']>0 and meta['thumbnail']['width']>0
  assert preview.read_bytes().startswith(b'\xff\xd8') and preview.stat().st_size>1024
  print('Bundled ARRI helper produced a JPEG directly from the sample.')
 # Also check that the other helpers reject corrupt input.
 bad=work/'invalid.r3d';bad.write_bytes(b'not a camera clip\n'*256)
 for name,expected in [('r3d-probe',6),('braw-probe',5)]:
  result=subprocess.run([str(engine/'tools'/name),str(bad),str(work/(name+'.jpg'))],capture_output=True,text=True,env=env)
  assert result.returncode==expected,(name,result.returncode,result.stderr)
  print(name,'initialized and rejected corrupt input without crashing')
 print('Mounted DMG passed signatures, vendor hashes, artwork/sounds, offline notices, bundled Python, FFmpeg metadata and JPEG checks.')
 print('No real RED or BRAW clip was tested in this run.' if sample else 'No real RED/ARRI/BRAW clip decode was tested in this run.')
finally:
 # macOS can hold a new volume for a few seconds after the last file closes.
 for attempt in range(15):
  if subprocess.run(['hdiutil','detach',str(mount)],capture_output=attempt<14,check=attempt==14).returncode==0: break
  time.sleep(2)
 mount.rmdir()
 shutil.rmtree(work,ignore_errors=True)
