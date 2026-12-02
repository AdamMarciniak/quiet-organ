#!/usr/bin/env python3
"""Local personal-use converter for Jeuxdorgues2 organ 801131 only. No general HW support."""
import json, pathlib, shutil, struct, sys, xml.etree.ElementTree as ET
src, dst = map(pathlib.Path, sys.argv[1:3])
root=ET.parse(src/'OrganDefinitions/Jeuxdorgues2-StiehrMockers.Organ.Hauptwerk.xml').getroot()
g={x.get('ObjectType'):[{c.tag:c.text for c in o} for o in x] for x in root}
assert g['_General'][0]['Identification_UniqueOrganID']=='801131'
dst.mkdir(parents=True,exist_ok=True)
package=pathlib.Path('OrganInstallationPackages/001131')
shutil.copytree(src/package,dst/package,dirs_exist_ok=True)
shutil.copy2(src/'License.rtf',dst/'License.rtf')
def keyed(kind,key='a'):return {x[key]:x for x in g[kind]}
samples=keyed('Sample'); layers=keyed('Pipe_SoundEngine01_Layer','b'); attacks=keyed('Pipe_SoundEngine01_AttackSample','b'); releases=keyed('Pipe_SoundEngine01_ReleaseSample','b'); ranks=keyed('StopRank'); instances=keyed('ImageSetInstance')
used={}; cues={}
def sample(sid):
 if sid in used:return sid
 s=samples[sid]; assert s['b']=='1131'
 path=package/pathlib.PureWindowsPath(s['c']).as_posix();data=(dst/path).read_bytes();pos=12;cue=None;frames=None;loop=None;markers=[]
 while pos+8<=len(data):
  tag=data[pos:pos+4];n=struct.unpack_from('<I',data,pos+4)[0];p=pos+8
  if tag==b'fmt ': block=struct.unpack_from('<H',data,p+12)[0]
  if tag==b'data': frames=n//block
  if tag==b'cue ': markers=[struct.unpack_from('<I',data,p+24+i*24)[0] for i in range(struct.unpack_from('<I',data,p)[0])]
  if tag==b'smpl':
   assert struct.unpack_from('<I',data,p+28)[0]>=1
   start,end=struct.unpack_from('<II',data,p+44);loop=(start,end+1)
  pos=p+n+(n&1)
 cue=next((c for c in markers if loop and c>=loop[0] and c>0),None)
 assert cue is not None and loop and loop[0]<=cue<frames,(sid,loop,cue,frames)
 used[sid]={'id':sid,'file':str(path)};cues[sid]=cue
 return sid
stops=[]
for st in g['Stop']:
 rid=ranks[st['a']]['d'];pipes=[]
 for p in g['Pipe_SoundEngine01']:
  if p['b']!=rid:continue
  layer=layers[p['a']];a=attacks[layer['a']];r=releases[layer['a']]
  sid=sample(a['c']);rel=sample(r['c'])
  note=int(p.get('d',60));assert note==int(samples[sid].get('f',60))
  assert not layer.get('t') and not p.get('g')
  pipes.append({'note':note,'attack':sid,'release':rel,'releaseStart':cues[rel],'gain':10**(float(layer.get('h',0))/20)})
 assert pipes
 # Compact source omits NormalMIDINoteNumber at its default (middle C, 60).
 sw=next((s for s in g['Switch'] if s.get('b')=='CustPg1_Stop '+st['a']),None)
 if not sw:sw=next(s for s in g['Switch'] if s.get('b')=='CustPg2_Stop '+st['a'])
 imageSet=instances[sw['k']]['c']
 images={i.get('b','1'):str(package/pathlib.PureWindowsPath(i['d']).as_posix()) for i in g['ImageSetElement'] if i['a']==imageSet}
 for path in images.values():assert (dst/path).is_file()
 name=st['b'];name=name.removeprefix('Ped').removeprefix('GO').removeprefix('Pos')
 stops.append({'id':st['a'],'name':name,'division':{'1':2,'2':0,'3':1}[st['c']], 'imageOff':images[sw['m']],'imageOn':images[sw['l']],'pipes':pipes})
bank={'version':1,'id':'jeuxdorgues2-stiehr-mockers','name':'Stiehr-Mockers — Jeux d’orgues 2','samples':list(used.values()),'stops':stops}
(dst/'organ.json').write_text(json.dumps(bank,ensure_ascii=False,indent=2))
(dst/'IMPORT-NOTES.txt').write_text('Personal-use import of Jeux d’orgues 2, Joseph Basquin; Hauptwerk adaptation and graphics by Graham Goode. Original license is included. Do not publish or redistribute without the owner’s permission.\n27 source stops, including extended and split trumpet stops. Lower = Grand Orgue, upper = Positif, pedals = Pedale. Embedded loops and release cues, per-pipe amplitude and stop images imported. Wind model, tremulant, couplers, voicing filters and acoustic enclosure effects are not reproduced. Expression controls amplitude.\n')
print(f'Imported {len(stops)} stops, {len(used)} sample references, {sum(len(s["pipes"]) for s in stops)} pipes to {dst}')
