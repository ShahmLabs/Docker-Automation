#!/usr/bin/env python3
r"""Review eligible subtitle files and record local quality checks.
Summary: Review eligible subtitle files and record local quality checks.
Description: Uses Jellyfin metadata library to produce Review history and latest CSV.
Conservative local WhisperSubs quality reviewer. Python stdlib only.
Auto applies only a fixed allowlist of exact, named-entity corrections approved by local model.
Pronouns/ambiguous references are report-only. All modifications are atomic and reversible.
Name: ReviewSubtitles.py
Component: WhisperSubs-Quality
Maintainer: HomeLab
Execution: Python 3.13
Trigger: RunQuality.ps1
Parameters: --library = DEFAULT_ROOT, --state = DEFAULT_STATE, --ollama = 'http://127.0.0.1:11434', --model = 'qwen3.5:4b-q4_K_M', --apply = off, --no-model = off, --limit = 30, --min-age-seconds = 180, --max-edits-per-file = 3, --max-file-kb = 400
Dependencies: Python 3.13 standard library
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Jellyfin metadata library
Outputs: Review history and latest CSV
Logging: scheduler.log
ExitCodes: See worker output and scheduler result
SideEffects: Apply selected corrections only when requested
Recovery: Restore affected subtitles from the pre-edit backups
Example: python ReviewSubtitles.py --help
"""
import argparse, csv, datetime as dt, hashlib, json, os, pathlib, re, shutil, sys, tempfile, time, urllib.request, urllib.error

DEFAULT_ROOT = r'D:\Services\Jellyfin\Data\metadata\library'
DEFAULT_STATE = r'D:\Docker\Automation\WhisperSubs-Quality'
GLOSSARY = {
 'series': 'That Time I Got Reincarnated as a Slime',
 'match_filename': 'That Time I Got Reincarnated as a Slime',
 'characters': [
  {'name':'Rimuru Tempest','honorific':'Lord Rimuru','note':'Do not infer gendered pronouns from voice. Rimuru identity/pronouns are context dependent.'},
  {'name':'Milim Nava'}, {'name':'Benimaru'}, {'name':'Shuna'}, {'name':'Shion'}, {'name':'Diablo'},
 ],
 'allowlisted_exact_replacements': [
  {'old':'Lady Rimuru','new':'Lord Rimuru', 'reason':'Approved English honorific for Rimuru in this series'},
  {'old':'Limuru Tempest','new':'Rimuru Tempest', 'reason':'Canonical character name spelling'},
 ],
}
SRT_TIMING = re.compile(r'^(\d{2,}):(\d{2}):(\d{2}),(\d{3})\s+-->\s+(\d{2,}):(\d{2}):(\d{2}),(\d{3})(.*)$')
PRONOUN_RE = re.compile(r'\b(she|her|hers|he|him|his|lady|lord|miss|sir|ma.am)\b',re.I)

def sha(b): return hashlib.sha256(b).hexdigest()
def utc(): return dt.datetime.now(dt.timezone.utc).isoformat()
def parse_srt(s):
    normalized=s.replace('\r\n','\n').replace('\r','\n')
    blocks=[b for b in re.split(r'\n\s*\n',normalized.strip('\n\ufeff')) if b.strip()]
    result=[]
    for b in blocks:
        lines=b.split('\n')
        if len(lines)<3 or not lines[0].strip().isdigit(): raise ValueError('Unexpected SRT block format')
        m=SRT_TIMING.fullmatch(lines[1].strip())
        if not m: raise ValueError('Invalid SRT timing')
        v=list(map(int,m.groups()[:8]))
        if v[1]>59 or v[2]>59 or v[3]>999 or v[5]>59 or v[6]>59 or v[7]>999: raise ValueError('Invalid time field')
        start=(((v[0]*60+v[1])*60+v[2])*1000+v[3])
        end=(((v[4]*60+v[5])*60+v[6])*1000+v[7])
        if end<=start: raise ValueError('Non-positive cue duration')
        result.append({'idx':int(lines[0].strip()),'timing':lines[1], 'lines':lines[2:], 'start':start,'end':end})
    if not result: raise ValueError('No subtitle cues')
    return result

def decode_source(blob):
    # Preserve input encoding and BOM; fail closed for undecodable content.
    if blob.startswith(b'\xef\xbb\xbf'): return blob.decode('utf-8-sig'),'utf-8-sig'
    return blob.decode('utf-8'),'utf-8'

def get_json(url,payload,timeout=90):
    req=urllib.request.Request(url,data=json.dumps(payload).encode(),headers={'Content-Type':'application/json'},method='POST')
    with urllib.request.urlopen(req,timeout=timeout) as resp:
        if resp.status!=200: raise RuntimeError('Ollama HTTP '+str(resp.status))
        return json.loads(resp.read(2000000))

def query_model(endpoint,model,cue,nearby,allowed):
    # WHISPERSUBS_4B_RESIDENCY_PREFLIGHT_V2
    # Do not let this review load another model or alter the residency setup.
    if model != 'qwen3.5:4b-q4_K_M':
        raise RuntimeError('Reviewer model mismatch; inference blocked')
    ps_request = urllib.request.Request(endpoint.rstrip('/') + '/api/ps', headers={'Accept': 'application/json'})
    with urllib.request.urlopen(ps_request, timeout=10) as ps_response:
        ps_data = json.loads(ps_response.read(1048576))
    loaded = [entry for entry in ps_data.get('models', [])
              if (entry.get('name') or entry.get('model')) == model]
    if len(loaded) != 1 or loaded[0].get('context_length') != 32768:
        raise RuntimeError('4B is not ready at 32768 context; inference blocked')
    active = loaded[0]
    device = active.get('device')
    if isinstance(device, str) and re.fullmatch(r'Vulkan[0-9]+', device):
        timeout = 900
    elif device == 'CUDA0' or (device is None and active.get('size') == active.get('size_vram')):
        timeout = 90
    else:
        raise RuntimeError('4B is not on an approved inference device; inference blocked')
    schema={'type':'object','properties':{'approved':{'type':'boolean'},'reason':{'type':'string'},'uncertain_pronoun':{'type':'boolean'}},'required':['approved','reason','uncertain_pronoun'],'additionalProperties':False}
    msg={'role':'user','content':json.dumps({'series':GLOSSARY['series'],'characters':GLOSSARY['characters'],
      'candidate_exact_change':allowed,'cue':cue,'nearby_cues':nearby,
      'instruction':'Approve only if the named entity explicitly refers to the glossary character. Reject ambiguous contexts. Flag uncertain pronouns without editing them.'},ensure_ascii=False)}
    payload={'model':model,'stream':False,'format':schema,'messages':[
     {'role':'system','content':'You are a cautious subtitle copy editor. Never invent context. You can only approve the EXACT suggested named-entity edit, not general rewriting. Use false when not certain. Return JSON only.'},msg],
     'think':False,'options':{'temperature':0,'seed':42,'num_ctx':32768,'num_predict':120},'keep_alive':-1}
    raw=get_json(endpoint.rstrip('/')+'/api/chat',payload,timeout=timeout)
    doc=json.loads(raw['message']['content'])
    if type(doc.get('approved')) is not bool or type(doc.get('uncertain_pronoun')) is not bool or not isinstance(doc.get('reason'),str):
        raise ValueError('Invalid model response')
    return doc

def lock_directory(state):
    p=state/'.reviewer.lock'
    try: p.mkdir()
    except FileExistsError: raise RuntimeError('Another reviewer run is active. Remove stale lock only after checking for active processes.')
    return p

def safe_write_json(path,value):
    path.parent.mkdir(parents=True,exist_ok=True)
    tmp=path.with_name(path.name+'.tmp-'+str(os.getpid()))
    try:
        tmp.write_text(json.dumps(value,indent=2,ensure_ascii=False),encoding='utf-8')
        os.replace(tmp,path)
    finally:
        if tmp.exists(): tmp.unlink()

def review_file(path,state,args,history,rows):
    source=path.read_bytes()
    original_hash=sha(source)
    key=str(path.resolve()).lower()
    if history.get(key,{}).get('sha256')==original_hash:
        return 'unchanged'
    if time.time()-path.stat().st_mtime < args.min_age_seconds: return 'too_new'
    if len(source)>args.max_file_kb*1024: return 'too_large'
    content,encoding=decode_source(source)
    cues=parse_srt(content)
    proposed=[]
    for i,cue in enumerate(cues):
        lines=cue['lines']
        text='\n'.join(lines)
        for allowed in GLOSSARY['allowlisted_exact_replacements']:
            old=allowed['old']; new=allowed['new']
            # Whole phrase only, prevent replacements inside other words
            pattern=re.compile(r'(?<!\w)'+re.escape(old)+r'(?!\w)',re.I)
            for m in list(pattern.finditer(text)):
                if len(proposed)>=args.max_edits_per_file: break
                context=[' '.join(x['lines'])[:300] for x in cues[max(0,i-3):min(len(cues),i+4)]]
                model=query_model(args.ollama,args.model,text,context,allowed) if not args.no_model else {'approved':False,'reason':'Model skipped','uncertain_pronoun':True}
                proposed.append({'cue':cue['idx'],'cue_pos':i,'old':m.group(),'new':new,'reason':model['reason'][:300],
                   'approved':model['approved'],'uncertain_pronoun':model['uncertain_pronoun']})
        if len(proposed)>=args.max_edits_per_file: break
    # Report all pronoun-bearing cues without modifying them.
    pronouns=[{'cue':c['idx'],'text':' '.join(c['lines'])[:400]} for c in cues if PRONOUN_RE.search(' '.join(c['lines']))]
    report={'source':str(path),'sha256':original_hash,'utc':utc(),'cue_count':len(cues),'proposals':proposed,'pronoun_review':pronouns[:200], 'applied':[]}
    target=content.replace('\r\n','\n').replace('\r','\n')
    accepted=[p for p in proposed if p['approved']]
    for p in accepted:
        # Scope replacement to cue text only, preserving timing, numbering and unrelated cues
        cue=cues[p['cue_pos']]
        old='\n'.join(cue['lines'])
        pat=re.compile(r'(?<!\w)'+re.escape(p['old'])+r'(?!\w)')
        new,n=pat.subn(lambda _:p['new'],old,count=1)
        if n!=1: raise ValueError('Model proposal exact-match check failed')
        # Replace only this unique block, including sequence and timing
        prior=str(cue['idx'])+'\n'+cue['timing']+'\n'+old
        after=str(cue['idx'])+'\n'+cue['timing']+'\n'+new
        if target.count(prior)!=1: raise ValueError('Cue uniqueness check failed')
        target=target.replace(prior,after,1)
        cue['lines']=new.split('\n')
        report['applied'].append(p)
    # Round-trip restrictions: same cue count, indices, timings, total text changes only allowlisted
    if target!=content.replace('\r\n','\n').replace('\r','\n'):
        after_cues=parse_srt(target)
        baseline_cues=parse_srt(content)
        if len(after_cues)!=len(baseline_cues): raise ValueError('Cue count changed')
        for before,after in zip(baseline_cues,after_cues):
            if (before['idx'],before['timing'])!=(after['idx'],after['timing']): raise ValueError('Timing/number altered')
        if args.apply:
            # Race guard: do not overwrite files modified since start
            if sha(path.read_bytes())!=original_hash: raise ValueError('Concurrent file modification, skipped')
            backups=state/'backups'/dt.datetime.now().strftime('%Y%m%d')
            backups.mkdir(parents=True,exist_ok=True)
            archive=backups/(original_hash+'-'+path.name+'.bak')
            if not archive.exists(): shutil.copy2(path,archive)
            output=target.replace('\n','\r\n') if '\r\n' in content else target
            updated=output.encode(encoding)
            handle,tmp=tempfile.mkstemp(prefix='.whispersubs-',suffix='.tmp',dir=str(path.parent))
            try:
                with os.fdopen(handle,'wb') as f:
                    f.write(updated);f.flush();os.fsync(f.fileno())
                os.replace(tmp,path)
            finally:
                if os.path.exists(tmp): os.unlink(tmp)
            report['backup']=str(archive)
            report['new_sha256']=sha(updated)
            history[key]={'sha256':sha(updated),'reviewed_utc':utc(),'changes':len(report['applied'])}
        else:
            report['applied']=[]
    else: history[key]={'sha256':original_hash,'reviewed_utc':utc(),'changes':0}
    reports=state/'reports'
    reports.mkdir(parents=True,exist_ok=True)
    safe_write_json(reports/(original_hash+'-'+path.stem+'.json'),report)
    rows.append({'file':str(path),'cues':len(cues),'candidates':len(proposed),'auto_approved':len(accepted),'applied':len(report['applied']),'pronoun_flags':len(pronouns)})
    return 'reviewed'

def run(args):
    root=pathlib.Path(args.library)
    state=pathlib.Path(args.state)
    if not root.is_dir(): raise RuntimeError('Jellyfin metadata root not found: '+str(root))
    state.mkdir(parents=True,exist_ok=True)
    lock=lock_directory(state)
    try:
        history_file=state/'history.json'
        history=json.loads(history_file.read_text(encoding='utf-8')) if history_file.exists() else {}
        rows=[]; summary={'reviewed':0,'unchanged':0,'too_new':0,'too_large':0,'errors':0}
        candidates=sorted(p for p in root.rglob('*.en.WhisperSubs.translated.srt') if GLOSSARY['match_filename'].lower() in p.name.lower())
        processed_new=0
        for path in candidates:
            if processed_new>=args.limit or summary['errors']>=2: break
            try:
                status=review_file(path,state,args,history,rows)
                summary[status]+=1
                if status=='reviewed': processed_new+=1
            except Exception as e:
                summary['errors']+=1
                print('ERROR',path.name, type(e).__name__, str(e)[:240],file=sys.stderr)
                # Failed file is never marked reviewed
        if args.apply: safe_write_json(history_file,history)
        report_file=state/'latest.csv'
        with report_file.open('w',newline='',encoding='utf-8-sig') as f:
            writer=csv.DictWriter(f,fieldnames=['file','cues','candidates','auto_approved','applied','pronoun_flags'])
            writer.writeheader();writer.writerows(rows)
        print(json.dumps({'mode':'APPLY' if args.apply else 'AUDIT','summary':summary,'files_matched':len(candidates),'report':str(report_file)},indent=2))
        if summary['errors']: sys.exit(2)
    finally: lock.rmdir()

if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--library',default=DEFAULT_ROOT)
    parser.add_argument('--state',default=DEFAULT_STATE)
    parser.add_argument('--ollama',default='http://127.0.0.1:11434')
    parser.add_argument('--model',default='qwen3.5:4b-q4_K_M')
    parser.add_argument('--apply',action='store_true')
    parser.add_argument('--no-model',action='store_true',help='Offline report-only test; never auto-approves changes')
    parser.add_argument('--limit',type=int,default=30)
    parser.add_argument('--min-age-seconds',type=int,default=180)
    parser.add_argument('--max-edits-per-file',type=int,default=3)
    parser.add_argument('--max-file-kb',type=int,default=400)
    a=parser.parse_args()
    try: run(a)
    except Exception as exc:
        print('FATAL:',type(exc).__name__,str(exc),file=sys.stderr);sys.exit(1)
