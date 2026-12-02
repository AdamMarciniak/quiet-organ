import json,pathlib,struct,math,argparse
parser=argparse.ArgumentParser(description='Finalize pitch metadata for a converted Cracow bank.')
parser.add_argument('--work',type=pathlib.Path,required=True)
parser.add_argument('--output',type=pathlib.Path,required=True)
args=parser.parse_args();base=args.output;o=json.load(open(args.work/'cracow-draft.json'));pitch={};bytes=0
for s in o['samples']:
 p=base/s['file'];d=p.read_bytes();i=12
 while i+8<=len(d):
  t=d[i:i+4];n=struct.unpack_from('<I',d,i+4)[0];v=i+8
  if t==b'smpl':pitch[s['id']]=struct.unpack_from('<I',d,v+12)[0]+struct.unpack_from('<I',d,v+16)[0]/2**32
  if t==b'data':bytes+=n
  i=v+n+(n&1)
ratios=[]
for s in o['stops']:
 for p in s['pipes']:
  target=p['note']+12*math.log2(p.pop('_harmonic')/8)+p.pop('_cents')/100
  ratio=2**((target-pitch[p['attack']])/12);assert .25<=ratio<=4
  p['pitchRatio']=ratio;ratios.append(ratio)
 for field in ['imageOff','imageOn']:assert (base/s[field]).exists()
(base/'organ.json').write_text(json.dumps(o,ensure_ascii=False,indent=2))
(base/'IMPORT-NOTES.txt').write_text('Cracow, St. John Cantius — Piotr Grabowski. Imported from your downloaded v1.03 Hauptwerk package for your personal use. Original manual included in OrganInstallationPackages/000697/Info.\n\n28 stops: manuals I and II plus pedals. Manual III (12 stops) is omitted as requested. Samples are stereo 16-bit at their original 48 kHz; sustain loops have a 5 ms offline crossfade. Source sample pitch metadata, stop amplitude settings and 100 ms release crossfades are applied. One full release tail per pipe is loaded; short/medium alternate releases, wind model, tremulants, acoustic swell filtering, couplers and mechanical noises are not implemented. Expression controls amplitude. This is not a complete Hauptwerk emulation.\n\nKeep the original downloaded RAR if you want to add the third manual or alternate releases later.\n')
print(f'Final manifest: {len(o["stops"])} stops, {len(ratios)} pipes, PCM {bytes/1024**3:.3f} GiB, pitch ratios {min(ratios):.5f}..{max(ratios):.5f}')
