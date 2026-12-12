#!/usr/bin/env python3
"""Read account limits only. Never starts a model turn or reads conversation content."""
import contextlib, io, json, math, os, pathlib, selectors, shutil, subprocess, sys, time, tempfile, urllib.request, urllib.error
from datetime import datetime
ROOT = pathlib.Path.home() / 'Library/Application Support/Pulse'

def normalize(windows, now=None):
    now = time.time() if now is None else now
    valid = []
    for label, raw in windows:
        if not isinstance(raw, dict): continue
        used = raw.get('usedPercent', raw.get('used_percentage'))
        reset = raw.get('resetsAt', raw.get('resets_at'))
        if isinstance(used, bool) or not isinstance(used, (int, float)) or not math.isfinite(used) or not 0 <= used <= 100: continue
        if not isinstance(reset, (int, float)) or not math.isfinite(reset) or reset <= now: continue
        valid.append({'label':label, 'usedPercent':used, 'resetsAt':reset})
    return {'updatedAt':now, 'windows':valid}

def save(provider, data):
    ROOT.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=ROOT, prefix='usage-')
    try:
        with os.fdopen(fd, 'w') as f: json.dump(data, f)
        os.replace(tmp, ROOT / (provider + '-usage.json'))
    finally:
        if os.path.exists(tmp): os.unlink(tmp)

def codex():
    candidates = [
        '/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex',
        '/Applications/Codex.app/Contents/Resources/codex',
        '/opt/homebrew/bin/codex', str(pathlib.Path.home()/'.local/bin/codex')]
    executable = next((p for p in candidates if os.access(p, os.X_OK)), None)
    if not executable: return
    p = subprocess.Popen([executable,'app-server','--stdio'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    selector = selectors.DefaultSelector(); selector.register(p.stdout, selectors.EVENT_READ)
    def send(obj): p.stdin.write((json.dumps(obj)+'\n').encode()); p.stdin.flush()
    try:
        send({'id':0,'method':'initialize','params':{'clientInfo':{'name':'pulse_usage','title':'Pulse','version':'1.2'}}})
        end = time.monotonic()+20; buffer=b''
        while time.monotonic()<end:
            if not selector.select(timeout=1): continue
            chunk=os.read(p.stdout.fileno(),65536)
            if not chunk: break
            buffer+=chunk
            if len(buffer)>1048576: break
            while b'\n' in buffer:
                line,buffer=buffer.split(b'\n',1)
                try: msg=json.loads(line)
                except ValueError: continue
                if '--debug' in sys.argv: print(json.dumps({'id':msg.get('id'),'method':msg.get('method'),'error':msg.get('error')}),file=sys.stderr)
                if msg.get('id')==0:
                    if 'error' in msg: return
                    send({'method':'initialized','params':{}})
                    send({'id':1,'method':'account/rateLimits/read'})
                elif msg.get('id')==1:
                    result=msg.get('result',{})
                    limit=(result.get('rateLimitsByLimitId') or {}).get('codex') or result.get('rateLimits') or {}
                    windows=[]
                    for key in ('primary','secondary'):
                        raw=limit.get(key)
                        if isinstance(raw,dict):
                            mins=raw.get('windowDurationMins')
                            label='Weekly' if mins==10080 else '5 hour' if mins==300 else f'{mins} min'
                            windows.append((label,raw))
                    data=normalize(windows); save('codex',data)
                    print(json.dumps(data)); return
    finally:
        selector.close()
        p.terminate()
        try: p.wait(timeout=2)
        except subprocess.TimeoutExpired: p.kill(); p.wait()

def parse_time(value):
    # Python 3.9 fromisoformat needs +00:00 instead of Z and 6 fractional digits.
    if not isinstance(value,str): return None
    try:
        head,_,zone=value.replace('Z','+00:00').partition('+')
        if '.' in head: head=head.split('.')[0]+'.'+head.split('.')[1][:6].ljust(6,'0')
        return datetime.fromisoformat(head+('+'+zone if zone else '+00:00')).timestamp()
    except ValueError: return None

def claude_api():
    """Exact 5-hour/weekly % (as /usage shows), read-only with Claude Code's saved login.
    The token is only sent to Anthropic, never stored, printed, or refreshed.
    Returns None when the login is missing, expired, or rejected."""
    out=subprocess.run(['/usr/bin/security','find-generic-password','-s','Claude Code-credentials','-w'],
                       capture_output=True,text=True,timeout=10)
    if out.returncode: return None
    oauth=json.loads(out.stdout).get('claudeAiOauth') or {}
    token,expires=oauth.get('accessToken'),oauth.get('expiresAt')
    if not token or (isinstance(expires,(int,float)) and 0<expires/1000<=time.time()): return None
    req=urllib.request.Request('https://api.anthropic.com/api/oauth/usage',headers={
        'Authorization':'Bearer '+token,'anthropic-beta':'oauth-2025-04-20','Accept':'application/json'})
    with urllib.request.urlopen(req,timeout=15) as r: body=json.load(r)
    windows=[]
    for key,label in [('five_hour','5 hour'),('seven_day','Weekly'),('seven_day_opus','Weekly Opus'),('seven_day_sonnet','Weekly Sonnet')]:
        raw=body.get(key)
        if isinstance(raw,dict):
            windows.append((label,{'usedPercent':raw.get('utilization'),'resetsAt':parse_time(raw.get('resets_at'))}))
    return normalize(windows)

FIVE_H, WEEK = 5*3600, 7*86400
CALIBRATION = ROOT/'claude-calibration.json'

def claude_events(now=None, root=None):
    """(timestamp, tokens) for each Claude Code response in the last 8 days, from its local
    session logs. Desktop and Terminal sessions, no login. Only usage numbers are read."""
    now=time.time() if now is None else now
    root=pathlib.Path(root) if root else pathlib.Path.home()/'.claude/projects'
    since,seen,events=now-8*86400,set(),[]
    for f in root.rglob('*.jsonl'):
        try:
            if f.stat().st_mtime<since: continue  # Skip old sessions without opening them.
            lines=open(f,errors='ignore')
        except OSError: continue
        with lines:
            for line in lines:
                if '"usage"' not in line: continue  # Cheap filter before parsing JSON.
                try: d=json.loads(line)
                except ValueError: continue
                m=d.get('message')
                u=m.get('usage') if isinstance(m,dict) else None
                t=parse_time(d.get('timestamp'))
                key=(m.get('id') if isinstance(m,dict) else None) or d.get('requestId')
                if not isinstance(u,dict) or t is None or t<since or key in seen: continue
                seen.add(key)  # One API response can be logged on several lines.
                events.append((t,sum(u.get(k) or 0 for k in ('input_tokens','cache_creation_input_tokens','output_tokens') if isinstance(u.get(k),int))))
    return sorted(events)

def tokens_since(events, start): return sum(n for t,n in events if t>=start)

def five_hour_window(events, now):
    """Claude's 5-hour window opens with the first message after the previous one ended.
    Returns (start, reset) for the window that's open now, or None."""
    start=None
    for t,_ in events:
        if start is None or t>=start+FIVE_H: start=t
    return (start, start+FIVE_H) if start is not None and now<start+FIVE_H else None

def claude_local(now=None, root=None, events=None):
    """Token counts for the open 5-hour window (with its reset time) and the last 7 days."""
    now=time.time() if now is None else now
    events=claude_events(now,root) if events is None else events
    window=five_hour_window(events,now)
    data={'fiveHourTokens':tokens_since(events,now-FIVE_H),'weekTokens':tokens_since(events,now-WEEK)}
    if window: data.update(windowTokens=tokens_since(events,window[0]),windowResetsAt=window[1])
    return data

def calibrate(windows, events, path=CALIBRATION):
    """From an exact reading, learn how many tokens 1% of each window is, for estimates later."""
    try: cal=json.loads(pathlib.Path(path).read_text())
    except (OSError, ValueError): cal={}
    for w in windows:
        key,span={'5 hour':('five',FIVE_H),'Weekly':('week',WEEK)}.get(w['label'],(None,0))
        if not key: continue
        if key=='week': cal['weekResetsAt']=w['resetsAt']
        if w['usedPercent']<3: continue  # too little use to measure reliably
        per=tokens_since(events,w['resetsAt']-span)/w['usedPercent']
        if per>0: cal[key]=per if not cal.get(key) else 0.5*cal[key]+0.5*per  # smooth across readings
    pathlib.Path(path).parent.mkdir(parents=True,exist_ok=True)
    pathlib.Path(path).write_text(json.dumps(cal))

def estimate(events, now, path=CALIBRATION):
    """Estimated % for each window, using the learned tokens-per-percent. Empty until calibrated."""
    try: cal=json.loads(pathlib.Path(path).read_text())
    except (OSError, ValueError): return []
    out=[]
    window=five_hour_window(events,now)
    if window and cal.get('five'):
        out.append({'label':'5 hour','usedPercent':round(min(100,tokens_since(events,window[0])/cal['five']),1),'resetsAt':window[1],'estimated':True})
    reset=cal.get('weekResetsAt')
    if cal.get('week') and isinstance(reset,(int,float)):
        while reset<=now: reset+=WEEK  # weekly windows repeat on the same schedule
        out.append({'label':'Weekly','usedPercent':round(min(100,tokens_since(events,reset-WEEK)/cal['week']),1),'resetsAt':reset,'estimated':True})
    return out

def claude_refresh():
    now=time.time(); events=claude_events(now); data=None
    try: data=claude_api()
    except (OSError, ValueError, subprocess.SubprocessError): pass
    if data and data['windows']:
        calibrate(data['windows'],events)
    else:
        # No exact % right now: estimate from Claude Code's own logs so Claude never shows blank.
        est=estimate(events,now)
        data={'updatedAt':now,'windows':est,'local':claude_local(now,events=events),
              'note':'Estimated from Claude Code use · Connect for exact %' if est else 'Connect Claude for exact % · until then, tokens used'}
    save('claude',data); print(json.dumps(data))

def claude():
    data=json.load(sys.stdin)
    rate=data.get('rate_limits') or {}
    result=normalize([(label,rate.get(key)) for key,label in [('five_hour','5 hour'),('seven_day','Weekly'),('spend_limit','Spend limit')]])
    save('claude',result)
    parts=[f"{w['label']}: {w['usedPercent']:.0f}% used" for w in result['windows']]
    print('Pulse · '+(' | '.join(parts) if parts else 'usage not reported yet'))

def clear(provider):
    # A provider that isn't set up shouldn't leave an old tile behind.
    try: (ROOT/(provider+'-usage.json')).unlink()
    except FileNotFoundError: pass

def keychain(service):
    """Admin API key that Pulse saved in the Keychain (Pulse → Add)."""
    out=subprocess.run(['/usr/bin/security','find-generic-password','-s',service,'-w'],capture_output=True,text=True,timeout=10)
    return out.stdout.strip() if out.returncode==0 and out.stdout.strip() else None

def month_start(now):
    t=time.gmtime(now); return int(time.mktime((t.tm_year,t.tm_mon,1,0,0,0,0,0,0))-time.timezone)

def spend_record(usd):
    return {'updatedAt':time.time(),'windows':[],'spend':{'usd':round(usd,2),'label':'This month'}}

def get_json(url,headers):
    with urllib.request.urlopen(urllib.request.Request(url,headers=headers),timeout=20) as r: return json.load(r)

def openai_api():
    """Month-to-date spend from OpenAI's Costs API (admin key, amount.value is USD)."""
    key=keychain('Pulse: openai-admin-key')
    if not key: return clear('openai-api')
    body=get_json(f'https://api.openai.com/v1/organization/costs?start_time={month_start(time.time())}&limit=31',
                  {'Authorization':'Bearer '+key})
    usd=sum(float((r.get('amount') or {}).get('value') or 0) for b in body.get('data',[]) for r in b.get('results',[]))
    save('openai-api',spend_record(usd))

def anthropic_api():
    """Month-to-date spend from Anthropic's Cost API (admin key, amounts are cents as decimal strings)."""
    key=keychain('Pulse: anthropic-admin-key')
    if not key: return clear('anthropic-api')
    start=time.strftime('%Y-%m-%dT00:00:00Z',time.gmtime(month_start(time.time())))
    body=get_json(f'https://api.anthropic.com/v1/organizations/cost_report?starting_at={start}&limit=31',
                  {'x-api-key':key,'anthropic-version':'2023-06-01','User-Agent':'Pulse (https://github.com/123-Cheese-Online-LLC/pulse)'})
    cents=sum(float(r.get('amount') or 0) for b in body.get('data',[]) for r in b.get('results',[]))
    save('anthropic-api',spend_record(cents/100))

def copilot():
    """Monthly chat/completions/premium quotas via the GitHub CLI's own login (unofficial endpoint)."""
    gh=next((p for p in ['/opt/homebrew/bin/gh','/usr/local/bin/gh'] if os.access(p,os.X_OK)),None)
    if not gh: return clear('copilot')
    out=subprocess.run([gh,'api','/copilot_internal/user'],capture_output=True,text=True,timeout=20)
    if out.returncode: return clear('copilot')
    d=json.loads(out.stdout); reset=parse_time(d.get('quota_reset_date_utc')) or parse_time((d.get('quota_reset_date') or '')+'T00:00:00Z')
    windows=[]
    for key,label in [('premium_interactions','Premium'),('chat','Chat'),('completions','Completions')]:
        q=(d.get('quota_snapshots') or {}).get(key) or {}
        if q.get('unlimited') or not q.get('entitlement'): continue  # Skip quotas this plan doesn't have.
        windows.append((label,{'usedPercent':100-float(q.get('percent_remaining',100)),'resetsAt':reset}))
    # Every GitHub account gets Copilot Free; only show it once it has actually been used.
    if not any(w[1]['usedPercent']>0 for w in windows):
        clear('copilot'); return 'not used yet'  # status shows why there's no tile
    save('copilot',normalize(windows))

def cursor():
    """Cursor's monthly included usage %, using the Cursor app's own sign-in (read-only; unofficial endpoint)."""
    import sqlite3, base64
    db=pathlib.Path.home()/'Library/Application Support/Cursor/User/globalStorage/state.vscdb'
    if not db.exists(): return clear('cursor')
    try:
        con=sqlite3.connect(f'file:{db}?mode=ro',uri=True)
        row=con.execute("select value from ItemTable where key='cursorAuth/accessToken'").fetchone(); con.close()
    except sqlite3.Error: return 'could not read Cursor sign-in'
    if not row or not row[0]: clear('cursor'); return 'not signed in'
    token=row[0]
    if token.startswith('cursor-safe-storage:'):
        # Since Nov 2026 Cursor encrypts its sign-in with Electron safeStorage (key in Cursor's Keychain entry).
        # Pulse passes that key on stdin only after you click Connect in + Add; it is never stored.
        if not CURSOR_KEY:
            # Only the app has the key; a Terminal run keeps the app's last reading (it goes stale on its own).
            return None if (ROOT/'cursor-usage.json').exists() else 'needs Connect in Pulse → + Add (Cursor encrypts its sign-in now)'
        token=cursor_decrypt(token,CURSOR_KEY)
        if not token: clear('cursor'); return "couldn't unlock Cursor's sign-in"
    try:
        part=token.split('.')[1]; part+='='*(-len(part)%4)
        user=json.loads(base64.urlsafe_b64decode(part))['sub'].split('|')[-1]
    except (IndexError,KeyError,ValueError): clear('cursor'); return "can't read Cursor's sign-in (Cursor changed it in Nov 2026)"
    # The dashboard's own endpoint; /api/usage-summary still reports the old monthly plan as 0%.
    req=urllib.request.Request('https://cursor.com/api/dashboard/get-current-period-usage',data=b'{}',method='POST',
        headers={'Cookie':f'WorkosCursorSessionToken={user}%3A%3A{token}','User-Agent':'Pulse',
                 'Content-Type':'application/json','Origin':'https://cursor.com'})
    try: d=json.load(urllib.request.urlopen(req,timeout=20))
    except Exception:
        # Since Nov 2026 Cursor's saved sign-in no longer works outside Cursor; drop the old reading rather than show it.
        clear('cursor'); return "can't read Cursor's sign-in (Cursor changed it in Nov 2026)"
    window=cursor_window(d)
    if not window: clear('cursor'); return 'no usage limit on this plan'
    save('cursor',normalize([window]))

CURSOR_KEY=None  # Cursor Safe Storage password, given on stdin by the app for one refresh

def cursor_decrypt(value,password):
    """Electron safeStorage 'v10' on macOS: AES-128-CBC, key PBKDF2-SHA1(password, 'saltysalt', 1003), IV of spaces."""
    import base64, hashlib
    if not password: return None
    try: blob=base64.b64decode(value.split(':',2)[2])
    except (IndexError,ValueError): return None
    if blob[:3]!=b'v10': return None
    key=hashlib.pbkdf2_hmac('sha1',password.encode(),b'saltysalt',1003,16)
    out=subprocess.run(['/usr/bin/openssl','enc','-d','-aes-128-cbc','-K',key.hex(),'-iv','20'*16],input=blob[3:],capture_output=True,timeout=10)
    return out.stdout.decode(errors='ignore').strip() if out.returncode==0 else None

def cursor_window(d):
    """(label, window) from Cursor's current-period usage; the period length decides weekly vs monthly."""
    pct=(d.get('planUsage') or {}).get('totalPercentUsed')
    try: start,end=float(d['billingCycleStart'])/1000,float(d['billingCycleEnd'])/1000
    except (KeyError,TypeError,ValueError): return None
    if not isinstance(pct,(int,float)) or d.get('enabled') is False: return None
    return ('Weekly' if end-start<10*86400 else 'Monthly',{'usedPercent':pct,'resetsAt':end})

def pb_fields(b):
    """Minimal protobuf reader: [(field, wiretype, value)]; raises ValueError on bad data."""
    out,i=[],0
    def varint():
        nonlocal i
        v=s=0
        while True:
            if i>=len(b): raise ValueError('truncated')
            c=b[i]; i+=1; v|=(c&0x7f)<<s; s+=7
            if c<0x80: return v
    while i<len(b):
        key=varint(); f,w=key>>3,key&7
        if w==0: v=varint()
        elif w==2: n=varint(); v=b[i:i+n]; i+=n
        elif w==5: v=b[i:i+4]; i+=4
        elif w==1: v=b[i:i+8]; i+=8
        else: raise ValueError('wire type')
        out.append((f,w,v))
    return out

def antigravity_windows(status):
    """Per-model limits from Antigravity's UserStatus: cascadeModelConfigData(33).clientModelConfigs(1)
    {label(1), quotaInfo(15){remainingFraction(1) float, resetTime(2){seconds(1)}}}. Returns the most-used model."""
    import struct
    best=None
    for f,w,v in pb_fields(status):
        if f!=33 or w!=2: continue
        for f2,w2,cfg in pb_fields(v):
            if f2!=1 or w2!=2: continue
            label=remaining=reset=None
            for f3,w3,x in pb_fields(cfg):
                if f3==1 and w3==2: label=x.decode(errors='ignore')
                if f3==15 and w3==2:
                    for f4,w4,y in pb_fields(x):
                        if f4==1 and w4==5: remaining=struct.unpack('<f',y)[0]
                        if f4==2 and w4==2: reset=next((z for f5,w5,z in pb_fields(y) if f5==1 and w5==0),None)
            if label and remaining is not None:
                used=round((1-remaining)*100,1)
                if best is None or used>best[1]['usedPercent']: best=(label,{'usedPercent':used,'resetsAt':reset})
    return [best] if best else []

def antigravity_cli_windows(payload):
    """Parse `agy usage --json` output into Pulse (label, {usedPercent, resetsAt}) windows."""
    if not isinstance(payload,dict): return []
    groups=((payload.get('command') or {}).get('data') or {}).get('groups')
    if not isinstance(groups,list): return []
    win_names={'5h':'5 hour','weekly':'Weekly'}
    short_names={'5h':'5h','weekly':'wk'}
    active_groups=[]
    for g in groups:
        if not isinstance(g,dict): continue
        gname=str(g.get('name') or '').strip()
        items=[]
        for b in g.get('buckets') or []:
            if not isinstance(b,dict): continue
            rem=b.get('remaining_fraction')
            reset=parse_time(b.get('reset_time'))
            if isinstance(rem,bool) or not isinstance(rem,(int,float)) or reset is None: continue
            used=round(min(100,max(0,(1-rem)*100)),1)
            wkey=str(b.get('window') or '').lower()
            items.append((wkey,str(b.get('name') or wkey or 'Limit'),used,reset))
        if items: active_groups.append((gname,items))
    multi=len(active_groups)>1
    out,seen=[],set()
    for gname,items in active_groups:
        prefix=(gname.split()[0] if gname else 'Model')
        for wkey,bname,used,reset in items:
            if multi:
                label=f"{prefix} {short_names.get(wkey,bname)}"
            else:
                label=win_names.get(wkey,bname)
            if label in seen: continue
            seen.add(label)
            out.append((label,{'usedPercent':used,'resetsAt':reset}))
    return out

def antigravity():
    """Antigravity model limits: prefers the official Antigravity CLI (`agy usage --json`, which shares
    the desktop app's login silently), falling back to Antigravity IDE's local settings database."""
    candidates=[
        str(pathlib.Path.home()/'.local/bin/agy'),
        '/opt/homebrew/bin/agy','/usr/local/bin/agy',
        shutil.which('agy') or '']
    executable=next((p for p in candidates if p and os.access(p,os.X_OK)),None)
    if executable:
        try:
            res=subprocess.run([executable,'usage','--json'],stdin=subprocess.DEVNULL,
                               capture_output=True,text=True,timeout=15)
            if res.returncode==0 and res.stdout.strip():
                windows=antigravity_cli_windows(json.loads(res.stdout))
                if windows:
                    save('antigravity',normalize(windows))
                    return
        except (OSError,subprocess.SubprocessError,ValueError):
            pass
    import sqlite3, base64
    db=pathlib.Path.home()/'Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb'
    if not db.exists(): return clear('antigravity') if not executable else 'no active limits'
    try:
        con=sqlite3.connect(f'file:{db}?mode=ro',uri=True)
        row=con.execute("select value from ItemTable where key='antigravityUnifiedStateSync.userStatus'").fetchone(); con.close()
        outer=pb_fields(base64.b64decode(row[0]))
        inner=next(v for f,w,v in pb_fields(next(v for f,w,v in outer if f==1 and w==2)) if f==2 and w==2)
        status=base64.b64decode(next(v for f,w,v in pb_fields(inner) if f==1 and w==2))
        windows=antigravity_windows(status)
    except (sqlite3.Error,TypeError,ValueError,StopIteration): return 'no saved limits (install agy CLI or open Antigravity IDE)'
    if not windows: return 'no saved limits (install agy CLI or open Antigravity IDE)'
    data=normalize(windows)
    data['updatedAt']=db.stat().st_mtime  # as fresh as the IDE's last save, never "now"
    save('antigravity',data)

NEON_FREE_ACTIVE_SECONDS=100*3600  # Free plan: 100 compute hours a month per project (neon.com docs, Dec 2026)

def neon_window(projects, free_plan):
    """The project closest to its compute limit: its own quota if one is set, else the Free plan's 100 hours.
    Paid plans without a quota have no limit, so no window (never a made-up %)."""
    best=None
    for pr in projects:
        quota=((pr.get('settings') or {}).get('quota') or {})
        used,limit=pr.get('active_time_seconds'),quota.get('active_time_seconds')
        if not limit and quota.get('compute_time_seconds'): used,limit=pr.get('compute_time_seconds'),quota['compute_time_seconds']
        if not limit and free_plan: limit=NEON_FREE_ACTIVE_SECONDS
        reset=parse_time(pr.get('consumption_period_end'))
        if not isinstance(used,(int,float)) or not limit or reset is None: continue
        pct=min(used/limit*100,100)
        if best is None or pct>best[1]['usedPercent']: best=('Compute',{'usedPercent':round(pct,1),'resetsAt':reset})
    return [best] if best else []

def neon():
    """Neon compute hours vs your limit, with a Neon API key saved in Pulse → + Add."""
    key=keychain('Pulse: neon-admin-key')
    if not key: return clear('neon')
    h={'Authorization':'Bearer '+key,'Accept':'application/json'}
    me=get_json('https://console.neon.tech/api/v2/users/me',h)
    ids=[pr['id'] for pr in get_json('https://console.neon.tech/api/v2/projects?limit=100',h).get('projects',[]) if pr.get('id')]
    projects=[get_json(f'https://console.neon.tech/api/v2/projects/{i}',h).get('project',{}) for i in ids[:20]]
    windows=neon_window(projects,str(me.get('plan','')).startswith('free'))
    if not windows: clear('neon'); return 'no compute limit on this plan'
    save('neon',normalize(windows))

def gemini(now=None, root=None):
    """Gemini CLI tokens in the last 5 hours / 7 days from its local session files (no login)."""
    now,real=(time.time() if now is None else now),root is None
    root=pathlib.Path.home()/'.gemini/tmp' if real else pathlib.Path(root)
    if not root.is_dir(): return clear('gemini') if real else None
    week_start,by_id=now-7*86400,{}
    def take(m):
        if isinstance(m,dict) and isinstance(m.get('tokens'),dict) and m.get('id'): by_id[m['id']]=m  # Later records win.
    for f in list(root.glob('*/chats/*.json'))+list(root.glob('*/chats/*.jsonl')):
        try:
            if f.stat().st_mtime<week_start: continue
            text=f.read_text(errors='ignore')
        except OSError: continue
        if f.suffix=='.json':
            try: [take(m) for m in json.loads(text).get('messages',[])]
            except (ValueError,AttributeError): pass
            continue
        for line in text.splitlines():
            try: r=json.loads(line)
            except ValueError: continue
            if not isinstance(r,dict): continue
            take(r); [take(m) for m in ((r.get('$set') or {}).get('messages') or r.get('messages') or [])]
    five=week=0
    for m in by_id.values():
        t,k=parse_time(m.get('timestamp')),m['tokens']
        if t is None or t<week_start: continue
        # Same convention as Claude: fresh input + output + thinking; cached input excluded.
        n=max(0,(k.get('input') or 0)-(k.get('cached') or 0))+(k.get('output') or 0)+(k.get('thoughts') or 0)
        week+=n; five+=n if t>=now-5*3600 else 0
    data={'updatedAt':time.time(),'windows':[],'local':{'fiveHourTokens':five,'weekTokens':week}}
    if real: save('gemini',data)
    return data

# ---- API-equivalent cost of Claude Code usage (pulse tokens) ----
# USD per million tokens: (input, 5m cache write, 1h cache write, cache read, output).
# From platform.claude.com/docs/en/about-claude/pricing, checked 2026-10-14.
PRICES={
    'claude-fable-5-1':(10,12.5,20,0.25,50), 'claude-mythos-5-1':(10,12.5,20,0.25,50),
    'claude-fable-5':(10,12.5,20,1,50), 'claude-mythos-5':(10,12.5,20,1,50),
    'claude-opus-5-5':(4,5,8,0.20,20), 'claude-opus-5':(5,6.25,10,0.50,25),
    'claude-opus-4-8':(5,6.25,10,0.50,25), 'claude-opus-4-7':(5,6.25,10,0.50,25),
    'claude-opus-4-6':(5,6.25,10,0.50,25), 'claude-opus-4-5':(5,6.25,10,0.50,25),
    'claude-opus-4-1':(15,18.75,30,1.50,75), 'claude-opus-4':(15,18.75,30,1.50,75),
    'claude-sonnet-5-5':(2,2.5,4,0.10,10), 'claude-sonnet-5':(2,2.5,4,0.20,10),
    'claude-sonnet-4-6':(3,3.75,6,0.30,15), 'claude-sonnet-4-5':(3,3.75,6,0.30,15), 'claude-sonnet-4':(3,3.75,6,0.30,15),
    'claude-haiku-4-5':(1,1.25,2,0.10,5), 'claude-3-5-haiku':(0.8,1,1.6,0.08,4),
}
WEB_SEARCH=10/1000  # USD per search

def price_for(model):
    # Longest prefix wins, so claude-opus-4-8 isn't priced as claude-opus-4.
    for key in sorted(PRICES,key=len,reverse=True):
        if isinstance(model,str) and model.startswith(key): return PRICES[key]
    return None

def claude_spend(root=None):
    """Every Claude Code response in the local logs, priced at API rates.
    Returns [(time, model, tokens dict, usd or None)]. Usage numbers only; no message content."""
    root=pathlib.Path(root) if root else pathlib.Path.home()/'.claude/projects'
    seen,rows=set(),[]
    for f in root.rglob('*.jsonl'):
        try: lines=open(f,errors='ignore')
        except OSError: continue
        with lines:
            for line in lines:
                if '"usage"' not in line: continue
                try: d=json.loads(line)
                except ValueError: continue
                m=d.get('message'); u=m.get('usage') if isinstance(m,dict) else None
                t=parse_time(d.get('timestamp')); model=m.get('model') if isinstance(m,dict) else None
                key=(m.get('id') if isinstance(m,dict) else None) or d.get('requestId')
                if not isinstance(u,dict) or t is None or key in seen or model=='<synthetic>': continue
                seen.add(key)
                num=lambda v: v if isinstance(v,int) else 0
                cc=u.get('cache_creation') if isinstance(u.get('cache_creation'),dict) else {}
                w1h=num(cc.get('ephemeral_1h_input_tokens'))
                w5m=num(cc.get('ephemeral_5m_input_tokens')) if cc else num(u.get('cache_creation_input_tokens'))
                tok={'input':num(u.get('input_tokens')),'write5m':w5m,'write1h':w1h,
                     'read':num(u.get('cache_read_input_tokens')),'output':num(u.get('output_tokens')),
                     'searches':num((u.get('server_tool_use') or {}).get('web_search_requests'))}
                p=price_for(model)
                usd=None
                if p:
                    usd=(tok['input']*p[0]+tok['write5m']*p[1]+tok['write1h']*p[2]+tok['read']*p[3]+tok['output']*p[4])/1e6+tok['searches']*WEB_SEARCH
                    if u.get('inference_geo')=='us': usd*=1.1  # US-only routing costs 1.1x
                rows.append((t,model,tok,usd))
    return sorted(rows,key=lambda r:r[0])

# OpenAI USD per million tokens: (input, cached input, output); cache writes are 1.25x input.
# From developers.openai.com/api/docs/pricing and model pages, checked 2026-10-14. Where a page
# lists no cached rate, 10% of input (OpenAI's usual discount) is assumed.
OPENAI_PRICES={
    'gpt-6.1-sol':(2,0.10,10), 'gpt-6-astra':(10,1,50), 'gpt-6-sol':(2,0.20,10), 'gpt-6-luna':(0.10,0.01,0.50),
    'gpt-5.6-sol':(4,0.40,20), 'gpt-5.6-terra':(2,0.20,12), 'gpt-5.6-luna':(0.20,0.02,1.20), 'gpt-5.5':(5,0.50,30),
    'gpt-5.3-codex':(1.75,0.175,14), 'gpt-5.2-codex':(1.75,0.175,14),
    'gpt-5.1-codex-max':(1.25,0.125,10), 'gpt-5-codex':(1.25,0.125,10),
}

def codex_spend(root=None):
    """Every Codex model call in the local session logs, priced at OpenAI API rates.
    Resumed sessions copy earlier events, so each call is keyed by (time, running total)."""
    root=pathlib.Path(root) if root else pathlib.Path.home()/'.codex/sessions'
    seen,rows=set(),[]
    for f in root.rglob('*.jsonl'):
        model,prev=None,None
        try: lines=open(f,'rb')
        except OSError: continue
        with lines:
            for line in lines:
                if b'"turn_context"' in line:
                    try: model=json.loads(line).get('payload',{}).get('model') or model
                    except ValueError: pass
                    continue
                if b'"token_count"' not in line: continue
                try: d=json.loads(line)
                except ValueError: continue
                info=(d.get('payload') or {}).get('info') or {}
                total,last=info.get('total_token_usage'),info.get('last_token_usage')
                t=parse_time(d.get('timestamp'))
                if not isinstance(last,dict) or not isinstance(total,dict) or t is None: continue
                key=(d.get('timestamp'),total.get('total_tokens'))
                if total==prev or key in seen: continue  # repeated event, or copied from a resumed session
                prev=total; seen.add(key)
                num=lambda v: v if isinstance(v,int) else 0
                cached,write=num(last.get('cached_input_tokens')),num(last.get('cache_write_input_tokens'))
                tok={'input':max(num(last.get('input_tokens'))-cached-write,0),'write5m':write,'write1h':0,
                     'read':cached,'output':num(last.get('output_tokens')),'searches':0}
                p=next((OPENAI_PRICES[k] for k in sorted(OPENAI_PRICES,key=len,reverse=True) if isinstance(model,str) and model.startswith(k)),None)
                usd=(tok['input']*p[0]+write*p[0]*1.25+cached*p[1]+tok['output']*p[2])/1e6 if p else None
                rows.append((t,model or 'unknown',tok,usd))
    return sorted(rows,key=lambda r:r[0])

def spend_summary(rows, now=None):
    now=time.time() if now is None else now
    lt=time.localtime(now); month_start=time.mktime((lt.tm_year,lt.tm_mon,1,0,0,0,0,0,-1))
    def total(since):
        sel=[r for r in rows if r[0]>=since]
        tok={k:sum(r[2][k] for r in sel) for k in ('input','write5m','write1h','read','output','searches')}
        by={}
        for _,model,t,usd in sel:
            b=by.setdefault(model,{'usd':0.0,'tokens':0,'unpriced':0})
            b['tokens']+=t['input']+t['write5m']+t['write1h']+t['read']+t['output']
            if usd is None: b['unpriced']+=1
            else: b['usd']+=usd
        return {'usd':sum(r[3] or 0 for r in sel),'tokens':tok,'responses':len(sel),'byModel':by}
    first=rows[0][0] if rows else now
    allt=total(0)
    months=max((now-first)/86400/30.44,1/30.44)
    return {'since':first,'thisMonth':total(month_start),'last30':total(now-30*86400),'all':allt,
            'perMonthAverage':allt['usd']/months if months>=1 else None}

def tokens_report(as_json=False):
    claude,codex=claude_spend(),codex_spend()
    if as_json: print(json.dumps({'claude':spend_summary(claude),'codex':spend_summary(codex)})); return
    if claude: print_spend('Claude Code usage, priced at Anthropic API rates',spend_summary(claude))
    if codex: print_spend('Codex usage, priced at OpenAI API rates',spend_summary(codex))
    print('Local logs only: Claude Code and Codex on this Mac, not claude.ai or ChatGPT chats.')
    print('Standard API rates; batch discounts and fast mode not applied. Compare "last 30 days" with your plan price.')

def print_spend(title,s):
    fmt=lambda n: f"{n/1e9:.2f}B" if n>=1e9 else f"{n/1e6:.1f}M" if n>=1e6 else f"{n/1e3:.0f}K" if n>=1e3 else str(n)
    def line(label,t):
        k=t['tokens']; total=k['input']+k['write5m']+k['write1h']+k['read']+k['output']
        return f"{label:<14}{fmt(total):>8} tokens   ${t['usd']:>9,.2f}   ({t['responses']:,} responses)"
    print(title+'\n')
    print(line('this month',s['thisMonth'])); print(line('last 30 days',s['last30']))
    print(line('all time',s['all'])+f"   since {time.strftime('%b %-d, %Y',time.localtime(s['since']))}")
    if s['perMonthAverage'] is not None: print(f"{'avg / month':<14}{'':>8}          ${s['perMonthAverage']:>9,.2f}")
    k=s['last30']['tokens']
    print(f"\nlast 30 days: {fmt(k['input'])} input · {fmt(k['write5m']+k['write1h'])} cache writes · {fmt(k['read'])} cache reads · {fmt(k['output'])} output")
    print('\nby model, last 30 days:')
    for model,b in sorted(s['last30']['byModel'].items(),key=lambda kv:-kv[1]['usd']):
        if not b["tokens"]: continue
        print(f"  {model:<28}{fmt(b['tokens']):>8}   ${b['usd']:>9,.2f}"+(f"   ({b['unpriced']} unpriced)" if b['unpriced'] else ''))
    print()

PROVIDERS={'codex':codex,'claude':claude_refresh,'gemini':gemini,'copilot':copilot,'cursor':cursor,'antigravity':antigravity,'neon':neon,'openai-api':openai_api,'anthropic-api':anthropic_api}

def status(show_all=False):
    """Self-test: run every provider and say what each one found. Prints no secrets.
    Tools that aren't set up are hidden unless show_all (status -a)."""
    for name,job in PROVIDERS.items():
        reason=None
        try:
            with contextlib.redirect_stdout(io.StringIO()): reason=job()
            err=None
        except Exception as e: err=type(e).__name__+(f' {e.code}' if hasattr(e,'code') else '')
        try: d=json.loads((ROOT/(name+'-usage.json')).read_text())
        except (OSError,ValueError): d=None
        if err: line='error · '+err
        elif not d:
            if not show_all: continue
            line=reason if isinstance(reason,str) else 'not set up'
        elif d.get('windows'): line=', '.join(f"{w['label']} {'~' if w.get('estimated') else ''}{w['usedPercent']:.0f}%" for w in d['windows'])+(' (estimated)' if d['windows'][0].get('estimated') else '')
        elif d.get('spend'): line=f"${d['spend']['usd']:.2f} this month"
        elif d.get('local') and d['local'].get('windowResetsAt'): line=f"{d['local']['windowTokens']:,} tokens this 5h window, resets {time.strftime('%-I:%M %p',time.localtime(d['local']['windowResetsAt']))} · {d['local']['weekTokens']:,} this week"
        elif d.get('local'): line=f"no open 5h window · {d['local']['weekTokens']:,} tokens this week"
        else: line='no reading'
        print(f'{name:14} {line}')

if __name__=='__main__':
    mode=sys.argv[1] if len(sys.argv)>1 else ''
    if mode=='status': status('-a' in sys.argv or '--all' in sys.argv); sys.exit()
    if mode=='tokens': tokens_report('--json' in sys.argv); sys.exit()
    if mode in ('refresh','cursor') and not sys.stdin.isatty():
        with contextlib.suppress(ValueError): CURSOR_KEY=(json.loads(sys.stdin.read() or '{}').get('cursorKey') or None)
    # 'refresh' polls every provider; one failing must not block the others.
    jobs={'claude':[claude],'claude-api':[claude_refresh],'refresh':list(PROVIDERS.values())}.get(mode) or ([PROVIDERS[mode]] if mode in PROVIDERS else [])
    for job in jobs:
        try: job()
        except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError):
            pass # Preserve the previous reading; never present a failure as zero usage.
