#!/usr/bin/env python3
r"""Audit translations and check approved character spellings.
Summary: Audit translations and check approved character spellings.
Description: Uses Jellyfin subtitle files to produce Quality reports and backups-v6.
Offline, evidence-limited quality audit and conservative auto-correction of WhisperSubs SRTs.
Never contacts Ollama, Docker or Jellyfin APIs. Reads files under --library, writes reports
under --state. --apply-safe permits ONLY exact spelling 'Limuru Tempest' -> 'Rimuru Tempest'
on files belonging to the configured series, using source-hash concurrency check, backup,
atomic write, and structural roundtrip. Ambiguous honorifics/pronouns are report-only.
Name: CheckSpellingV6.py
Component: WhisperSubs-Quality
Maintainer: HomeLab
Execution: Python 3.13
Trigger: RunQuality.ps1
Parameters: --library = pathlib.Path('D:\\Services\\Jellyfin\\Data\\metadata\\library'), --state = pathlib.Path('D:\\Docker\\Automation\\WhisperSubs-Quality'), --apply-safe = off
Dependencies: Python 3.13 standard library
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Jellyfin subtitle files
Outputs: Quality reports and backups-v6
Logging: scheduler.log
ExitCodes: See worker output and scheduler result
SideEffects: Apply selected corrections only when requested
Recovery: Restore affected subtitles from the pre-edit backups
Example: python CheckSpellingV6.py --help
"""
import argparse, csv, datetime as dt, hashlib, json, os, pathlib, re, shutil, sys, tempfile
from bisect import bisect_left, bisect_right

try:
    from whisper_alignment import aligned_count
except ModuleNotFoundError as exc:
    if exc.name != 'whisper_alignment':
        raise
    aligned_count = None


def count_aligned(cues, references):
    if not references:
        return 0
    source = [(cue['start'], cue['end']) for cue in cues]
    target = [(cue['start'], cue['end']) for cue in references]
    if aligned_count is not None:
        return aligned_count(source, target)
    # Positive durations let us subtract intervals already over from those started.
    starts = sorted(start for start, _ in target)
    ends = sorted(end for _, end in target)
    return sum(bisect_left(starts, end) > bisect_right(ends, start) for start, end in source)

SERIES='That Time I Got Reincarnated as a Slime'
EN_SUFFIXES=('.en.WhisperSubs.translated.srt','.en.WhisperSubs.srt')
JA_RE=re.compile(r'\.((?:ja|jpn|japanese))\.(?:WhisperSubs\.)?srt$',re.I)
TIMING=re.compile(r'^(\d{2,}):(\d{2}):(\d{2}),(\d{3})\s+-->\s+(\d{2,}):(\d{2}):(\d{2}),(\d{3})(.*)$')
NAME_BAD=re.compile(r'(?<!\w)Limuru\s+Tempest(?!\w)',re.I)
HONORIFIC_BAD=re.compile(r'(?<!\w)Lady\s+Rimuru(?!\w)',re.I)
PRONOUN=re.compile(r'\b(?:she|her|hers|he|him|his)\b',re.I)

def sha(b): return hashlib.sha256(b).hexdigest()
def millis(v): return (((int(v[0])*60+int(v[1]))*60+int(v[2]))*1000+int(v[3]))
def parse(text):
    # Don't normalize timestamps, numbering, or source file in-place.
    blocks=[x for x in re.split(r'\n\s*\n', text.replace('\r\n','\n').replace('\r','\n').strip('\n\ufeff')) if x.strip()]
    cues=[]
    for i,b in enumerate(blocks):
        lines=b.split('\n')
        if len(lines)<3 or not lines[0].strip().isdigit(): raise ValueError(f'Invalid cue structure at block {i+1}')
        m=TIMING.fullmatch(lines[1].strip())
        if not m: raise ValueError(f'Invalid timing at block {i+1}')
        v=list(map(int,m.groups()[:8]))
        if any(v[j]>=60 for j in (1,2,5,6)) or v[3]>999 or v[7]>999: raise ValueError(f'Invalid clock at block {i+1}')
        start=millis(v[:4]); end=millis(v[4:8])
        if end<=start: raise ValueError(f'Nonpositive duration at block {i+1}')
        cues.append({'id':int(lines[0]),'timing':lines[1],'start':start,'end':end,'lines':lines[2:],'text':' '.join(lines[2:])})
    if not cues: raise ValueError('Empty SRT')
    return cues

def candidate_files(library):
    for p in sorted(library.rglob('*.srt')):
        if SERIES.lower() in p.name.lower() and p.name.lower().endswith(tuple(s.lower() for s in EN_SUFFIXES)):
            yield p

def same_episode_sidecars(file):
    base=re.sub(r'\.en\.WhisperSubs(?:\.translated)?\.srt$','',file.name,flags=re.I)
    matches=[]
    for q in file.parent.iterdir():
        if q.is_file() and q.name.startswith(base+'.') and JA_RE.search(q.name): matches.append(q)
    return matches

def report_for(path):
    data=path.read_bytes()
    if data.startswith(b'\xef\xbb\xbf'): encoding='utf-8-sig'
    else: encoding='utf-8'
    content=data.decode(encoding)
    cues=parse(content)
    findings=[]; prev_end=None; overlaps=0; high_cps=0; very_long=0; very_short=0; bad_order=0; longest=0
    for idx,c in enumerate(cues):
        t=c['text']; d=(c['end']-c['start'])/1000; longest=max(longest,d)
        if idx and c['id']<=cues[idx-1]['id']: bad_order+=1
        if prev_end is not None and c['start']<prev_end: overlaps+=1
        prev_end=c['end']
        if d>12: very_long+=1
        if d<0.35: very_short+=1
        chars=len(re.sub(r'\s+','',t)); cps=round(chars/d,1)
        if cps>25 and chars>=15: high_cps+=1
        for m in NAME_BAD.finditer(t): findings.append({'cue':c['id'],'kind':'safe_name_typo','quote':m.group(0),'proposed':'Rimuru Tempest','auto_eligible':True})
        for m in HONORIFIC_BAD.finditer(t): findings.append({'cue':c['id'],'kind':'honorific_context','quote':m.group(0),'proposed':'Lord Rimuru','auto_eligible':False})
    ja=same_episode_sidecars(path)
    ja_cues=[]; ja_parse_errors=[]
    for side in ja:
        try: ja_cues.extend(parse(side.read_text(encoding='utf-8-sig')))
        except Exception as e: ja_parse_errors.append({'file':str(side),'error':str(e)})
    # Pairing by overlapping timestamps is indicative ONLY, not evidence of translation correctness.
    aligned = count_aligned(cues, ja_cues)
    warnings=[]
    if overlaps: warnings.append('overlapping_cues')
    if high_cps: warnings.append('high_reading_speed')
    if very_long: warnings.append('long_display_duration')
    if bad_order: warnings.append('non_monotonic_cue_ids')
    if ja_parse_errors: warnings.append('japanese_parse_error')
    if not ja: warnings.append('no_japanese_sidecar')
    return {'file':str(path),'sha256':sha(data),'type':'translation' if '.translated.' in path.name.lower() else 'english_transcription',
            'cues':len(cues),'overlaps':overlaps,'longer_than_12s':very_long,'shorter_than_0_35s':very_short,
            'over_25_cps':high_cps,'non_monotonic_ids':bad_order,'longest_seconds':round(longest,2),
            'pronoun_bearing_cues':sum(bool(PRONOUN.search(c['text'])) for c in cues),
            'glossary_flags':len(findings),'safe_name_typo':sum(f['auto_eligible'] for f in findings),
            'japanese_sidecars':len(ja),'japanese_cues':len(ja_cues),'timestamp_overlapping_japanese_cues':aligned,
            'japanese_parse_errors':ja_parse_errors,'warnings':warnings,'findings':findings,
            '_data':data,'_text':content,'_encoding':encoding,'_cues':cues}

def apply_safe(path,r,backups):
    if not r['safe_name_typo']: return {'changed':False}
    old=r['_text']; updated, count=NAME_BAD.subn('Rimuru Tempest',old)
    if count!=r['safe_name_typo']: raise ValueError('Replacement count changed')
    before=r['_cues']; after=parse(updated)
    if len(before)!=len(after): raise ValueError('Cue count changed')
    for a,b in zip(before,after):
        if (a['id'],a['timing'],a['start'],a['end'])!=(b['id'],b['timing'],b['start'],b['end']):
            raise ValueError('Cue identity or timing changed')
        expect=NAME_BAD.sub('Rimuru Tempest','\n'.join(a['lines']))
        if expect!='\n'.join(b['lines']): raise ValueError('Unexpected dialogue modification')
    result=updated.encode(r['_encoding'])
    if sha(path.read_bytes())!=r['sha256']: raise ValueError('Concurrent modification detected')
    backups.mkdir(parents=True,exist_ok=True)
    backup=backups/(r['sha256']+'-'+path.name+'.bak')
    if not backup.exists():
        # Copy the exact original bytes before changing anything.
        shutil.copy2(path,backup)
    if sha(backup.read_bytes())!=r['sha256']: raise ValueError('Backup integrity failed')
    fd,temp=tempfile.mkstemp(prefix='.whispersubs-v6-',suffix='.tmp',dir=str(path.parent))
    try:
        with os.fdopen(fd,'wb') as f:
            f.write(result);f.flush();os.fsync(f.fileno())
        if sha(path.read_bytes())!=r['sha256']: raise ValueError('Concurrent modification before atomic replace')
        os.replace(temp,path)
    finally:
        if os.path.exists(temp): os.unlink(temp)
    if sha(path.read_bytes())!=sha(result):
        shutil.copy2(backup,path)
        raise ValueError('Postwrite verification failed; restored from backup')
    return {'changed':True,'backup':str(backup),'replacements':count,'new_sha256':sha(result)}

def run(args):
    if not args.library.is_dir(): raise ValueError('Library directory does not exist')
    state=args.state
    out=state/'quality-v6'
    out.mkdir(parents=True,exist_ok=True)
    files=list(candidate_files(args.library))
    rows=[]; details=[]; errors=[]; modified=[]
    for path in files:
        try:
            r=report_for(path)
            modification={'changed':False}
            if args.apply_safe:
                modification=apply_safe(path,r,state/'backups-v6'/dt.datetime.now().strftime('%Y%m%d'))
                if modification['changed']: modified.append({'file':str(path),**modification})
            r['modification']=modification
            details.append({k:v for k,v in r.items() if not k.startswith('_')})
            rows.append({k:r[k] for k in ('file','type','cues','overlaps','over_25_cps','longer_than_12s','shorter_than_0_35s','non_monotonic_ids','pronoun_bearing_cues','glossary_flags','safe_name_typo','japanese_sidecars','japanese_cues','timestamp_overlapping_japanese_cues')})
        except Exception as e: errors.append({'file':str(path),'error':type(e).__name__+': '+str(e)})
    with (out/'latest.csv').open('w',newline='',encoding='utf-8-sig') as f:
        fields=['file','type','cues','overlaps','over_25_cps','longer_than_12s','shorter_than_0_35s','non_monotonic_ids','pronoun_bearing_cues','glossary_flags','safe_name_typo','japanese_sidecars','japanese_cues','timestamp_overlapping_japanese_cues']
        writer=csv.DictWriter(f,fieldnames=fields);writer.writeheader();writer.writerows(rows)
    summary={'mode':'SAFE_AUTO' if args.apply_safe else 'READ_ONLY','files':len(files),'success':len(rows),'errors':len(errors),'english_transcriptions':sum(x['type']=='english_transcription' for x in rows),'translations':sum(x['type']=='translation' for x in rows),
             'total_cues':sum(x['cues'] for x in rows),'overlap_flags':sum(x['overlaps'] for x in rows),'fast_cue_flags':sum(x['over_25_cps'] for x in rows),
             'long_cue_flags':sum(x['longer_than_12s'] for x in rows),'glossary_flags':sum(x['glossary_flags'] for x in rows),'safe_spelling_candidates':sum(x['safe_name_typo'] for x in rows),
             'japanese_sidecar_episodes':sum(x['japanese_sidecars']>0 for x in rows),'modified_files':len(modified),'actual_edits':sum(x.get('replacements',0) for x in modified),
             'csv':str(out/'latest.csv'),'json':str(out/'latest.json')}
    payload={'generated_utc':dt.datetime.now(dt.timezone.utc).isoformat(),'summary':summary,'files':details,'errors':errors,'modified':modified,
             'interpretation':{'reading_speed':'>25 non-whitespace characters/second is a screening threshold, not a validated quality score',
                'timestamp_overlap':'Overlap is not automatically wrong, e.g. overlapping speakers',
                'japanese_alignment':'Timestamp intersection alone does not verify Japanese meaning or speaker identity',
                'full_transcript':'English audio transcriptions are not translations of Japanese audio',
                'auto_policy':'Only the exact spelling Limuru Tempest => Rimuru Tempest is authorized. Pronouns and honorifics are report-only.',
                'model_access':'No Ollama request, no changes to GPU residency, context, models, or containers.'}}
    tmp=out/'latest.json.tmp'
    tmp.write_text(json.dumps(payload,ensure_ascii=False,indent=2),encoding='utf-8')
    os.replace(tmp,out/'latest.json')
    print(json.dumps(summary,indent=2))
    return 2 if errors else 0

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--library',type=pathlib.Path,default=pathlib.Path(r'D:\Services\Jellyfin\Data\metadata\library'))
    p.add_argument('--state',type=pathlib.Path,default=pathlib.Path(r'D:\Docker\Automation\WhisperSubs-Quality'))
    p.add_argument('--apply-safe',action='store_true')
    args=p.parse_args()
    try: return run(args)
    except Exception as e:
        print('FATAL:',type(e).__name__,str(e),file=sys.stderr);return 1
if __name__=='__main__': sys.exit(main())
