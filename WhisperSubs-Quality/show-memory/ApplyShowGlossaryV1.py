#!/usr/bin/env python3
r"""Check show-specific phrases using the local glossary.
Summary: Check show-specific phrases using the local glossary.
Description: Uses Show glossary and eligible subtitles to produce Show reports and backup ZIPs.
Show-scoped subtitle terminology memory and conservative post-generation normalization.

Standard library only. No model calls, frame extraction, service changes or scheduled tasks.
Default: preview. --apply requires explicit confirmation and makes a complete ZIP backup.
Name: ApplyShowGlossaryV1.py
Component: WhisperSubs-Quality
Maintainer: HomeLab
Execution: Python 3.13
Trigger: RunQuality.ps1
Parameters: --self-test = off, --context = off, --show = SHOW, --text = '', --root = ROOT, --memory-dir = MEMORY_DIR, --report = REPORT, --min-age-seconds = 180, --apply = off, --confirm = '', --install-memory = off
Dependencies: Python 3.13 standard library
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Show glossary and eligible subtitles
Outputs: Show reports and backup ZIPs
Logging: scheduler.log
ExitCodes: See worker output and scheduler result
SideEffects: Apply selected corrections only when requested
Recovery: Restore affected subtitles from the pre-edit backups
Example: python ApplyShowGlossaryV1.py --help
"""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile
import zipfile

SHOW = 'That Time I Got Reincarnated as a Slime'
ROOT = Path(r'D:\Services\Jellyfin\Data\metadata\library')
MEMORY_DIR = Path(r'D:\Docker\Automation\WhisperSubs-Quality\show-memory')
REPORT = Path.home()/'Desktop'/'WhisperSubs-Show-Memory-V1'
MEMORY_FILE = 'slime.json'
SHOW_ALIASES = (SHOW.lower(),)
RULES = (
    (re.compile(r'(?<![\w])Lady([ \t]+)Rimuru(?!\w)',re.I), lambda m: ('LORD' if m.group(0).startswith('LADY') else ('Lord' if m.group(0)[:1].isupper() else 'lord'))+m.group(1)+('RIMURU' if m.group(0).endswith('RIMURU') else 'Rimuru'), 'rimuru_title'),
    (re.compile(r'(?<![\w])Gazzel([ \t]+)King(?!\w)',re.I), lambda m: 'King'+m.group(1)+'Gazzel', 'gazzel_title_order'),
)
# Do not auto-correct gendered pronouns. Referent must be established using dialogue, audio, or video.

def show_memory():
    return {
      'schema_version':1, 'show':SHOW, 'status':'user_approved_conventions',
      'facts':[
        {'id':'rimuru_name','name':'Rimuru','note':'Character is male per user-approved English terminology. Use he/him only when Rimuru is the verified referent; do not alter pronouns of other speakers.','triggers':['rimuru','lady rimuru','lord rimuru','he','she'],'confidence':'user_confirmed','enforcement':'review_only_for_pronouns'},
        {'id':'rimuru_title','preferred':'Lord Rimuru','avoid':'Lady Rimuru','note':'English localization honorific convention; Japanese -sama does not itself encode gender.','triggers':['rimuru','lady rimuru','lord rimuru'],'confidence':'user_approved','enforcement':'exact_phrase_only'},
        {'id':'gazzel_title','preferred':'King Gazzel','avoid':'Gazzel King','note':'Preserve two Zs: Gazzel. Fix order only, not spelling.','triggers':['gazzel','king gazzel'],'confidence':'user_confirmed','enforcement':'exact_phrase_only'}
      ],
      'visual_policy':'Image/video frames may suggest identity but never automatically establish a pronoun or character name. Require reliable time alignment and corroboration by dialogue or other references. No frame processing is installed.',
      'scope':'Only this show. No global substitution. Memory should be injected only when matching this show and relevant tokens.'
    }

def sha(b):return hashlib.sha256(b).hexdigest()
def relevant(name):return SHOW.casefold() in name.casefold() and name.lower().endswith('.srt') and '.en.whispersubs' in name.casefold()
def replace_text(text):
    # Preserve all line endings, cue numbers, timestamps and other characters.
    counts = {}
    for pattern, replacement, label in RULES:
        text, count = pattern.subn(replacement,text)
        if count: counts[label]=count
    return text,counts

def read_text(blob):
    if blob.startswith(b'\xef\xbb\xbf'): return blob.decode('utf-8-sig'),'utf-8-sig'
    return blob.decode('utf-8'),'utf-8'
def encode_text(text,encoding):
    return (b'\xef\xbb\xbf'+text.encode('utf-8')) if encoding=='utf-8-sig' else text.encode('utf-8')

def cue_blocks(text):
    blocks = [b for b in re.split(r'\r?\n[ \t]*\r?\n',text.strip()) if b.strip()]
    regex=re.compile(r'^\d{2,}:\d{2}:\d{2},\d{3}[ \t]*-->[ \t]*\d{2,}:\d{2}:\d{2},\d{3}(?:[ \t]+.*)?$')
    for idx,b in enumerate(blocks):
        lines=b.splitlines()
        if len(lines)<3 or not lines[0].strip().isdigit() or not regex.fullmatch(lines[1].strip()):
            raise ValueError(f'Invalid SRT cue {idx+1}')
    if not blocks:raise ValueError('Empty SRT')
    return blocks

def scan(root,minimum_age):
    if not root.is_dir():raise FileNotFoundError(f'Library missing: {root}')
    now=dt.datetime.now().timestamp()
    entries=[]
    for p in root.rglob('*.srt'):
        if not relevant(p.name):continue
        if now-p.stat().st_mtime<minimum_age:continue
        original=p.read_bytes()
        before,encoding=read_text(original)
        old_blocks=cue_blocks(before)
        after,counts=replace_text(before)
        if not counts:continue
        if len(cue_blocks(after))!=len(old_blocks):raise ValueError(f'Cue count changed: {p}')
        for ob,nb in zip(old_blocks,cue_blocks(after)):
            a=ob.splitlines();b=nb.splitlines()
            if a[:2]!=b[:2]:raise ValueError(f'Timing changed: {p}')
        edited=encode_text(after,encoding)
        entries.append({'path':p,'relative':str(p.relative_to(root)).replace('\\','/'),
                        'before_hash':sha(original),'after_hash':sha(edited),'before':original,
                        'after':edited,'counts':counts})
    return entries

def write_json_atomic(path,obj):
    path.parent.mkdir(parents=True,exist_ok=True)
    data=json.dumps(obj,ensure_ascii=False,indent=2).encode('utf-8')
    with tempfile.NamedTemporaryFile(dir=path.parent,prefix='.ws-',suffix='.tmp',delete=False) as f:
        f.write(data);f.flush();os.fsync(f.fileno());tmp=Path(f.name)
    try:os.replace(tmp,path)
    finally:tmp.unlink(missing_ok=True)

def make_report(entries,root,report,mode,backup=None):
    report.mkdir(parents=True,exist_ok=True)
    summary={'mode':mode,'show':SHOW,'files_changed_or_ready':len(entries),
       'rimuru_title':sum(e['counts'].get('rimuru_title',0) for e in entries),
       'gazzel_title_order':sum(e['counts'].get('gazzel_title_order',0) for e in entries),
       'library':str(root),'backup_zip':str(backup) if backup else None,
       'subtitle_files_modified':len(entries) if mode=='APPLY' else 0}
    details=[{'relative':e['relative'],'before_sha256':e['before_hash'],'after_sha256':e['after_hash'], 'counts':e['counts']} for e in entries]
    write_json_atomic(report/'summary.json',summary)
    write_json_atomic(report/'edits.json',details)
    write_json_atomic(report/'slime-memory.json',show_memory())
    with zipfile.ZipFile(report.with_suffix('.zip'),'w',compression=zipfile.ZIP_DEFLATED) as z:
        for n in ('summary.json','edits.json','slime-memory.json'):z.write(report/n,n)
    return summary

def apply(entries,root,report):
    if not entries:return None
    report.mkdir(parents=True,exist_ok=True)
    date=dt.datetime.now().strftime('%Y%m%d-%H%M%S')
    backup=report/f'pre-change-backup-{date}.zip'
    if backup.exists():raise FileExistsError(f'Backup already exists {backup}')
    # Before any edits, verify every file is unmodified; save backup with metadata.
    for e in entries:
        if not e['path'].is_file() or sha(e['path'].read_bytes())!=e['before_hash']:
            raise RuntimeError(f'Source changed since scan: {e["path"]}')
    with zipfile.ZipFile(backup,'x',zipfile.ZIP_DEFLATED) as z:
        for e in entries:z.writestr('originals/'+e['relative'],e['before'])
        z.writestr('manifest.json',json.dumps([{'path':e['relative'],'sha256':e['before_hash']} for e in entries],indent=2))
    with zipfile.ZipFile(backup) as z:
        if z.testzip() is not None:raise RuntimeError('Backup ZIP failed integrity test')
        for e in entries:
            if sha(z.read('originals/'+e['relative']))!=e['before_hash']:
                raise RuntimeError('Backup hash validation failed')
    changed=[]
    try:
        for e in entries:
            p=e['path']
            if sha(p.read_bytes())!=e['before_hash']:
                raise RuntimeError(f'Concurrent edit detected: {p}')
            with tempfile.NamedTemporaryFile(dir=p.parent,prefix='.ws-',suffix='.tmp',delete=False) as f:
                f.write(e['after']);f.flush();os.fsync(f.fileno());tmp=Path(f.name)
            try:os.replace(tmp,p)
            finally:tmp.unlink(missing_ok=True)
            changed.append(e)
            if sha(p.read_bytes())!=e['after_hash']:
                raise RuntimeError(f'Post-write verification failed: {p}')
    except Exception:
        for e in reversed(changed):
            e['path'].write_bytes(e['before'])
        raise
    return backup

def get_context(memory_path,show,text):
    if show.casefold()!=SHOW.casefold() and SHOW.casefold() not in show.casefold():return {'matched_show':False,'context':''}
    memory=json.loads(memory_path.read_text(encoding='utf-8')) if memory_path.is_file() else show_memory()
    s=text.casefold()
    matches=[]
    for fact in memory['facts']:
        # pronoun alone is too ambiguous; only inject referent fact when Rimuru appears.
        triggers=[t for t in fact['triggers'] if t not in ('he','she')]
        if any(t in s for t in triggers):matches.append(fact)
    parts=[]
    for f in matches:
        if f['id']=='rimuru_name':parts.append('Rimuru: use he/him only if Rimuru is the verified referent, never by guessing.')
        elif f['id']=='rimuru_title':parts.append('Preferred English honorific: Lord Rimuru, not Lady Rimuru. Japanese -sama is gender-neutral.')
        elif f['id']=='gazzel_title':parts.append('Correct title order: King Gazzel, not Gazzel King. Keep the spelling Gazzel.')
    return {'matched_show':True,'facts_loaded':len(matches),'context':' '.join(parts)}

def test():
    s='1\n00:00:01,000 --> 00:00:02,000\nLady Rimuru, meet Gazzel King.\n\n2\n00:00:03,000 --> 00:00:05,000\nShe thanked Lady Milim.\n'
    a,c=replace_text(s);assert 'Lord Rimuru, meet King Gazzel.' in a and c=={'rimuru_title':1,'gazzel_title_order':1}
    assert 'She thanked Lady Milim' in a and len(cue_blocks(a))==len(cue_blocks(s))
    for x in ['The Lady Rimuruko','Gazzel Kingdom','Lady Milim']:assert replace_text(x)[0]==x
    assert not relevant('some_other_show.en.WhisperSubs.srt')
    assert get_context(Path('/nonexistent'),SHOW,'Rimuru meets Gazzel')['facts_loaded']==3
    assert get_context(Path('/nonexistent'),SHOW,'A storm is coming')['facts_loaded']==0
    print('PASS: show scoping, exact phrase edits, preserved timestamps and spelling, no cross-character pronoun edits, selective memory.')

def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--self-test',action='store_true')
    ap.add_argument('--context',action='store_true',help='Print compact show-specific prompt context; useful for generation integration')
    ap.add_argument('--show',default=SHOW)
    ap.add_argument('--text',default='')
    ap.add_argument('--root',type=Path,default=ROOT)
    ap.add_argument('--memory-dir',type=Path,default=MEMORY_DIR)
    ap.add_argument('--report',type=Path,default=REPORT)
    ap.add_argument('--min-age-seconds',type=int,default=180)
    ap.add_argument('--apply',action='store_true')
    ap.add_argument('--confirm',default='')
    ap.add_argument('--install-memory',action='store_true')
    args=ap.parse_args()
    if args.self_test:test();return
    if args.context:
        print(json.dumps(get_context(args.memory_dir/MEMORY_FILE,args.show,args.text),ensure_ascii=False,indent=2));return
    if args.apply and args.confirm!='APPLY-SHOW-GLOSSARY':
        raise SystemExit('Refusing apply: requires --confirm APPLY-SHOW-GLOSSARY')
    if args.min_age_seconds<0:raise SystemExit('Minimum age must not be negative')
    entries=scan(args.root,args.min_age_seconds)
    backup=apply(entries,args.root,args.report) if args.apply else None
    if args.install_memory or args.apply:
        dest=args.memory_dir/MEMORY_FILE
        if dest.is_file():
            existing=json.loads(dest.read_text(encoding='utf-8-sig'))
            if existing.get('show')!=SHOW or not isinstance(existing.get('facts'),list):
                raise RuntimeError('Existing memory has an incompatible format; refusing overwrite')
            # Preserve any previously verified show facts. Never erase learned entries.
        else:
            write_json_atomic(dest,show_memory())
    result=make_report(entries,args.root,args.report,'APPLY' if args.apply else 'PREVIEW',backup)
    result['memory_installed']=bool(args.install_memory or args.apply)
    result['memory_path']=str(args.memory_dir/MEMORY_FILE)
    result['report_zip']=str(args.report.with_suffix('.zip'))
    print(json.dumps(result,ensure_ascii=False,indent=2))

if __name__=='__main__':main()
