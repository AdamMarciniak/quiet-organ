import json,pathlib,collections,argparse,xml.etree.ElementTree as ET
parser=argparse.ArgumentParser(description='Prepare a two-manual Cracow import from the extracted Hauptwerk definition and 7-Zip listing.')
parser.add_argument('--xml',type=pathlib.Path,required=True)
parser.add_argument('--listing',type=pathlib.Path,required=True)
parser.add_argument('--work',type=pathlib.Path,required=True)
args=parser.parse_args();args.work.mkdir(parents=True,exist_ok=True)
x={group.get('ObjectType'):[{c.tag:c.text for c in obj if c.text is not None} for obj in group] for group in ET.parse(args.xml).getroot()}
assert x['_General'][0]['Identification_UniqueOrganID']=='697', 'This converter only supports Cracow 697'
base='OrganInstallationPackages/000697/' 
def keyed(kind,key):return {o[key]:o for o in x[kind]}
samples=keyed('Sample','SampleID'); layers=keyed('Pipe_SoundEngine01_Layer','PipeID');attacks=keyed('Pipe_SoundEngine01_AttackSample','LayerID');sr=keyed('StopRank','StopID');sw=keyed('Switch','SwitchID');inst=keyed('ImageSetInstance','ImageSetInstanceID')
releases=collections.defaultdict(list)
for r in x['Pipe_SoundEngine01_ReleaseSample']:releases[r['LayerID']].append(r)
used={};files=set();stops=[];tunings=[]
def use(sid):
 s=samples[sid];assert s['InstallationPackageID']=='697' and s.get('LicenceSerialNumRequiredForSampleFile','0')=='0'
 path=base+s['SampleFilename'];used[sid]={'id':sid,'file':path};files.add(path);return sid
for st in x['Stop']:
 if st['DivisionID']=='4':continue
 rank=sr[st['StopID']];assert rank['ActionTypeCode']=='1' and rank['ActionEffectCode']=='1' and rank['MIDINoteNumIncrementFromDivisionToRank']=='0'
 pipes=[]
 for p in x['Pipe_SoundEngine01']:
  if p['RankID']!=rank['RankID']:continue
  l=layers[p['PipeID']];a=attacks[l['LayerID']];r=max(releases[l['LayerID']],key=lambda r:float(r['ReleaseSelCriteria_LatestKeyReleaseTimeMs']))
  assert r['LoadSampleRange_StartPositionTypeCode']=='4' and a['LoadSampleRange_StartPositionTypeCode']=='4'
  assert samples[a['SampleID']]['Pitch_SpecificationMethodCode']=='1'
  assert p['Pitch_Tempered_BaseTuningSchemeCode'] in ['1','3']
  pipe={'note':int(p['NormalMIDINoteNumber']),'attack':use(a['SampleID']),'release':use(r['SampleID']),'gain':10**(float(l['AmpLvl_LevelAdjustDecibels'])/20),'releaseFadeMs':float(r['ReleaseCrossfadeLengthMs'])}
  variants=sorted(releases[l['LayerID']],key=lambda item:float(item['ReleaseSelCriteria_LatestKeyReleaseTimeMs']))
  pipe['releases']=[{'sample':use(item['SampleID']),'maxMs':round(float(item['ReleaseSelCriteria_LatestKeyReleaseTimeMs'])),'fadeMs':round(float(item['ReleaseCrossfadeLengthMs']))} for item in variants[:-1]]
  pipe['_harmonic']=float(p['Pitch_Tempered_RankBasePitch64ftHarmonicNum']);pipe['_cents']=float(p.get('Pitch_Tempered_BaseTuningDeviation',0));pipes.append(pipe)
 s=sw[st['ControllingSwitchID']];img=inst[s['Disp_ImageSetInstanceID']]['ImageSetID'];images={i['ImageIndexWithinSet']:base+i['BitmapFilename'] for i in x['ImageSetElement'] if i['ImageSetID']==img}
 off=images[s['Disp_ImageSetIndexDisengaged']];on=images[s['Disp_ImageSetIndexEngaged']];files|={off,on}
 stops.append({'id':st['StopID'],'name':st['Name'],'division':{'1':2,'2':0,'3':1}[st['DivisionID']],'imageOff':off,'imageOn':on,'pipes':pipes})
files.add(base+'Info/Cracov st John Cantius.pdf')
listed=[]
for chunk in args.listing.read_text().split('\n\n'):
 d=dict(l.split(' = ',1) for l in chunk.splitlines() if ' = ' in l)
 if d.get('Folder')=='-' and d.get('Path') in files:listed.append(d)
assert {d['Path'] for d in listed}==files
(args.work/'cracow-selected.txt').write_text('\n'.join(d['Path'] for d in listed))
(args.work/'cracow-stream-list.tsv').write_text('\n'.join(d['Size']+'\t'+d['Path'] for d in listed)+'\n')
json.dump({'version':1,'id':'cracow-st-john-cantius-2manual','name':'Cracow · St. John Cantius (I + II + Pedals)','samples':list(used.values()),'stops':stops},open(args.work/'cracow-draft.json','w'),ensure_ascii=False)
print(len(stops),'stops',len(used),'samples',sum(len(s['pipes']) for s in stops),'pipes; original',sum(int(d['Size']) for d in listed)/1024**3,'GiB; converted ~',sum(int(d['Size']) for d in listed)*2/3/1024**3,'GiB')
