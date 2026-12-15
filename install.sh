#!/data/data/com.termux/files/usr/bin/bash
set -eu
: "${PREFIX:?Run in Termux}"
command -v python >/dev/null || pkg install -y python
command -v curl >/dev/null || pkg install -y curl
if ! python -c 'from PIL import Image' 2>/dev/null; then
    pkg install -y python-pillow || echo 'Image mode unavailable. Process checks still work.'
fi
umask 077
stage=$(mktemp -d "$PREFIX/bin/.luxin.XXXXXX")
trap 'rm -f "$stage/app" "$stage/run"; rmdir "$stage"' EXIT
cat > "$stage/app" <<'PYTHON'
import os, json, subprocess, re, shlex, time, io, fcntl
from pathlib import Path
from urllib.parse import urlsplit, parse_qs
from getpass import getpass

HOME = Path.home() / ".luxin"
CONF = HOME / "config.json"

def target(s):
    if re.fullmatch(r"[1-9][0-9]*", s):
        return "roblox://placeId=" + s
    url = urlsplit(s)
    if url.scheme != "https" or url.netloc not in ("roblox.com","www.roblox.com"):
        raise ValueError("Use a Place ID or HTTPS Roblox server link")
    q = parse_qs(url.query)
    def code(k):
        v = q.get(k, [""])[0]
        if not re.fullmatch(r"[a-zA-Z0-9_-]+", v):
            raise ValueError("Invalid server code")
        return v
    if url.path.rstrip("/") == "/share" and q.get("type") == ["Server"]:
        return "https://www.roblox.com/share?code=" + code("code") + "&type=Server"
    m = re.match(r"/games/([1-9][0-9]*)(?:/|$)",url.path)
    if m:
        return target(m[1]) + "&linkCode=" + code("privateServerLinkCode")
    raise ValueError("Unsupported server URL")

ROOT=None
ERRORS=(OSError,RuntimeError,subprocess.TimeoutExpired)
def probe(cmd):
    try: return root(cmd).strip()
    except ERRORS: return ""

def profile(count):
    try:
        mem=int(re.search(r"MemAvailable:\s+(\d+)",Path("/proc/meminfo").read_text())[1])//1024
    except (OSError,TypeError,ValueError):
        mem=0
    cpus=os.cpu_count() or 1
    slow=mem<1200 or cpus<=2 or count>=4
    return (40 if slow else 20),mem,cpus

def processes():
    for command in ("ps -A -o ARGS","ps -A","ps"):
        rows=probe(command).splitlines()
        names={row.split()[0 if command.endswith("ARGS") else -1] for row in rows if row.strip()}
        if "system_server" in names: return names
    raise RuntimeError("Process visibility restricted")

def root(cmd, binary=False):
    r = subprocess.run((["su","-c",cmd] if ROOT else shlex.split(cmd)), stdin=subprocess.DEVNULL, start_new_session=True, capture_output=True,timeout=20)
    if r.returncode:
        raise RuntimeError("Root command failed: " + cmd.split()[0])
    return r.stdout if binary else (r.stdout+r.stderr).decode(errors="replace")

def launch(p,c,window=False):
    uri = target(c["input"])
    out = root("am start "+("--windowingMode 5 " if window else "")+"-a android.intent.action.VIEW -p "+shlex.quote(p)+" -d "+shlex.quote(uri))
    if re.search("Error:|Exception|unable to resolve|denied",out,re.I):
        raise RuntimeError("Cannot open link in "+p)
    print(p,"Launch requested; verify server on screen")

def screen():
    from PIL import Image
    return Image.open(io.BytesIO(root("screencap -p",True))).convert("RGB")

def sample(im,box):
    return list(im.crop(box).resize((32,12)).tobytes())

def match(im,ref):
    if list(im.size)!=ref["size"]:
        print("Screen size changed. Image check skipped. Recalibrate.")
        return False
    a=sample(im,ref["box"])
    return sum(abs(x-y) for x,y in zip(a,ref["pixels"]))/len(a)<8


import sys, shutil, threading, queue, urllib.request
from collections import defaultdict
OPT=HOME/"options.json"
opt={}
cfg={}
apps=set()
stats=defaultdict(int)
events=queue.Queue(8)
worker=None
notice=""

def write(path,data):
    tmp=path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data),encoding="utf8")
    tmp.replace(path)

def scan():
    global ROOT,apps
    ROOT=True
    ROOT=probe("id -u")=="0"
    apps=set(re.findall(r"^package:([a-zA-Z][\w.]+)$",probe("pm list packages"),re.M))

def names():
    return sorted(set(cfg)|{p for p in apps if "roblox" in p.lower()})

def listing():
    for i,p in enumerate(names(),1):
        c=cfg.get(p,{})
        s=c.get("input","")
        print(f"{i:2} {p} {'?' if p not in apps else ''}")
        print("   ID",c.get("uid","-"),"|",s if s.isdigit() else "Private" if s else "Unset",
              "| Image" if "ref" in c else "", "| Attempts",stats[p])

def pick():
    listing()
    n=input("App number / package > ").strip()
    if n.isdigit() and 0<int(n)<=len(names()):
        return names()[int(n)-1]
    if re.fullmatch(r"[A-Za-z][\w]*(?:\.[A-Za-z0-9_]+)+",n):
        return n
    raise ValueError("Invalid package")

def color(s,n=91):
    return f"\033[1;{n}m{s}\033[0m" if sys.stdout.isatty() else s

def header():
    if sys.stdout.isatty(): print("\033[2J\033[H",end="")
    if shutil.get_terminal_size().columns>=32:
        print(color(" L    U   U X   X III N   N\n L    U   U  X X   I  NN  N\n L    U   U   X    I  N N N\n L    U   U  X X   I  N  NN\n LLLL  UUU  X   X III N   N"))
    print(color(" LUXIN MANAGER  /  3.1.0",97))
    print(" Root", "?" if ROOT is None else "ON" if ROOT else "OFF"," | Mode",opt.get("mode","Auto"))
    print(color("-"*30))

def interval(n):
    return {"Low":60,"Normal":20}.get(opt.get("mode"),profile(n)[0])

def post_loop():
    global notice
    while True:
        url,msg=events.get()
        if url!=opt.get("hook"): continue
        try:
            req=urllib.request.Request(url,json.dumps({"content":msg,"allowed_mentions":{"parse":[]}}).encode(),
                {"Content-Type":"application/json","User-Agent":"LuxinRejoin/3.0"})
            with urllib.request.urlopen(req,timeout=5) as response:
                notice="Discord HTTP "+str(response.status)
        except Exception:
            notice="Discord delivery failed"

def notify(msg):
    global worker
    if not opt.get("hook"): return
    if worker is None:
        worker=threading.Thread(target=post_loop,daemon=True)
        worker.start()
    try: events.put_nowait((opt["hook"],msg))
    except queue.Full: pass

def tiles(names,w,h):
    import math
    cols=math.ceil(math.sqrt(len(names)))
    rows=math.ceil(len(names)/cols)
    if h>w: cols,rows=rows,cols
    top,bot=round(min(w,h)*.05),round(min(w,h)*.15)
    dy=(h-top-bot)/rows
    for i,p in enumerate(names):
        x,y=i%cols,i//cols
        yield p,(x*w//cols+3,top+int(y*dy)+3,(x+1)*w//cols-3,top+int((y+1)*dy)-3)

def rect(line):
    match=re.search(r"(?:mBounds|bounds|mDisplayedBounds)=(?:Rect\(|\[)(-?\d+),\s*(-?\d+)(?:\]\[|\s*-\s*)(-?\d+),\s*(-?\d+)[\])] ",line+" ")
    return tuple(map(int,match.groups())) if match else ()

def taskrows(raw,names):
    found={}
    mode=""
    for line in raw.splitlines():
        if re.search(r"(?:RootTask|Stack) id=",line):
            mode="freeform" if "freeform" in line.lower() else ""
        m=re.search(r"\btaskId=(\d+):?\s+(?:ComponentInfo\{)?([\w.]+)(?:/|\s|$)",line)
        if m and m[2] in names:
            found.setdefault(m[2],(int(m[1]),rect(line),mode))
    return found

def activityrows(raw,names):
    found={}
    bounds={}
    modes={}
    current=None
    for line in raw.splitlines():
        if re.match(r"\s*(?:Display |(?:\* )?(?:RootTask|Stack) #)",line): current=None
        m=re.search(r"(?:TaskRecord|Task)\{[^}]*?#(\d+)\b",line)
        if m:
            current=int(m[1])
            owner=re.search(r"\bA=(?:\d+:)?([\w.]+)",line)
            if owner and owner[1] in names: found.setdefault(owner[1],current)
        a=re.search(r"ActivityRecord\{[^}]*?\s([\w.]+)/\S+\s+t(\d+)\b",line)
        if a and a[1] in names:
            current=int(a[2])
            found.setdefault(a[1],current)
        if current is not None:
            if "freeform" in line.lower() and "mode=" in line.lower(): modes[current]="freeform"
            b=rect(line)
            if b: bounds.setdefault(current,b)
    return {p:(t,bounds.get(t,()),modes.get(t,"")) for p,t in found.items()}

def readtasks(names):
    found=taskrows(probe("am stack list"),names)
    if any(p not in found or not found[p][1] for p in names):
        for p,row in activityrows(probe("dumpsys activity activities"),names).items():
            if p not in found or (not found[p][1] and found[p][0]==row[0]): found[p]=row
    return found

def display_size():
    for cmd in ("dumpsys window displays","dumpsys window"):
        size=re.search(r"\bcur=(\d+)x(\d+)",probe(cmd))
        if size: return tuple(map(int,size.groups()))

def floating(b,w,h):
    if len(b)!=4 or not all(type(n)==int for n in b): return False
    x,y,r,d=b
    return 0<=x<r<=w and 0<=y<d<=h and r-x>=80 and d-y>=80 and (r-x<w*.94 or d-y<h*.94)

def remember(active,replace=False):
    size=display_size()
    if not size or not ROOT or not active:
        print("Need root, screen dimensions and configured targets.")
        return False
    w,h=size
    key=f"{w}x{h}"
    layouts=opt.setdefault("layouts",{})
    saved=layouts.setdefault(key,{})
    if replace or any(p not in saved for p in active):
        tasks=readtasks(active)
        for p in active:
            b=tasks.get(p,(None,(),""))[1]
            if floating(b,w,h) and (replace or p not in saved):
                saved[p]=list(b)
                print(p,"Saved",b)
        write(OPT,opt)
    missing=[p for p in active if not floating(saved.get(p,[]),w,h)]
    print("Taskbar",key,"saved",len(active)-len(missing),"/",len(active))
    if missing: print("Open floating windows via Taskbar, then use 19:",*missing)
    return not missing

def grid(names,attempts,restore=False):
    tasks=readtasks(names)
    if not tasks:
        print("No matching tasks. Check Taskbar.")
        return
    size=display_size()
    if not size:
        print("Grid: display size unavailable")
        return
    w,h=size
    changed=[]
    boxes=tiles(names,w,h)
    if restore:
        saved=opt.get("layouts",{}).get(f"{w}x{h}",{})
        boxes=[(p,tuple(saved[p])) for p in names if floating(saved.get(p,[]),w,h)]
        if not boxes: print("No layout for this orientation. Use 19.")
    for p,box in boxes:
        if p not in tasks: continue
        tid,old,mode=tasks[p]
        if old and max(abs(a-b) for a,b in zip(old,box))<=8: continue
        if restore and not old:
            print(p,"Cannot verify current size. Skipping.")
            continue
        key=(p,tid,w,h)
        if attempts[key]>time.monotonic(): continue
        attempts[key]=time.monotonic()+80
        try:
            result=root("am task resize "+str(tid)+" "+" ".join(map(str,box)))
            if re.search("error|exception|unknown|denied",result,re.I): raise RuntimeError()
            changed.append((p,tid,box))
        except ERRORS: print(p,"Resize unavailable")
    if changed:
        time.sleep(.6)
        after=readtasks(names)
        for p,tid,box in changed:
            t,b,_=after.get(p,(None,(),None))
            print(p,"Grid OK" if t==tid and b and max(abs(a-c) for a,c in zip(b,box))<=8 else "Grid unconfirmed",b)

def schedule(minutes,now):
    return now+minutes*60 if minutes else float("inf")

def check_images():
    if not ROOT:
        print("Root required")
        return
    refs={p:c["ref"] for p,c in cfg.items() if "ref" in c}
    print("Show game windows within 8s. Local test only. No launch or upload.",flush=True)
    time.sleep(8)
    im=screen()
    print("Captured",im.size,"in memory.")
    if not refs: print("No reference images. Use 12 to learn a dialog.")
    for p,ref in refs.items():
        if list(im.size)!=ref["size"]: result="Screen changed"
        else: result="Dialog matches" if match(im,ref) else "No match"
        print(p,result)

def watch():
    active={p:c for p,c in cfg.items() if c.get("input")}
    if not ROOT or not active or not set(active)<=apps:
        print("Need root and installed targets. Check 6, 7 and 15.")
        return
    for c in active.values(): target(c["input"])
    processes()
    due=defaultdict(float)
    mode=input("1 Join all now | 2 Monitor only | 3 Join + grid | 4 Grid monitor\n5 Taskbar: remember + monitor | 6 Join + restore > ").strip()
    if mode not in ("1","2","3","4","5","6"): return
    restore=mode in ("5","6")
    if restore and not remember(active): return
    window=mode in ("3","4","5","6")
    attempts=defaultdict(int)
    if mode in ("1","3","6"):
        for i,(p,c) in enumerate(active.items()):
            if i and not window: time.sleep(12)
            print("Opening",p,flush=True)
            stats[p]+=1
            try: launch(p,c,window)
            except ERRORS:
                print("Not accepted:",p,"Try normal mode 1 or test in menu 6.")
                continue
            if window:
                time.sleep(5)
                grid(active,attempts,restore)
                time.sleep(12)
            due[p]=time.monotonic()+opt.get("delay",90)
    minutes=opt.get("timer",0)
    clock=time.monotonic()
    timers={p:schedule(minutes,clock) for p in active}
    failures=defaultdict(int)
    last={}
    good=defaultdict(int)
    delay=opt.get("delay",90)
    while True:
        wait=interval(len(active))
        header()
        print("Checks every",wait,"s + launch time | Ctrl+C: menu")
        if window: grid(active,attempts,restore)
        if minutes: print("Scheduled join every",minutes,"min | may interrupt play")
        if notice: print(notice)
        try: running=processes()
        except ERRORS:
            last.clear()
            print("Process list unavailable. Paused.")
            time.sleep(wait)
            continue
        im=None
        if any("ref" in c and p in running and time.monotonic()>=due[p] for p,c in active.items()):
            try: im=screen()
            except (ImportError,OSError,RuntimeError,subprocess.TimeoutExpired):
                print("Image check unavailable. Check 15.")
        for p,c in active.items():
            now=time.monotonic()
            reason=""
            state="Process only"
            if now<due[p]:
                state=f"Wait {int(due[p]-now)}s"
            elif p not in running:
                state="Closed"
                if opt.get("crash",True): reason="Closed"
            elif "ref" in c:
                if im is None or list(im.size)!=c["ref"]["size"]:
                    state="Image skipped"
                elif match(im,c["ref"]):
                    reason="Dialog"
            if not reason and p in running and now>=due[p] and now>=timers[p]:
                reason="Timer"
            if reason:
                good[p]=0
                state=reason+"?"
                if reason=="Timer" or last.get(p)==reason:
                    stats[p]+=1
                    try:
                        launch(p,c,window)
                        if window:
                            time.sleep(6)
                            grid(active,attempts,restore)
                        state="Requested"
                    except ERRORS:
                        state="Failed"
                    notify(f"LUXIN | {p} | {reason} | {state} #{stats[p]}")
                    sent=time.monotonic()
                    timers[p]=schedule(minutes,sent)
                    if reason=="Timer":
                        due[p]=sent+delay
                    else:
                        due[p]=sent+min(900,delay*2**min(5,failures[p]))
                        failures[p]+=1
                    reason=""
                    time.sleep(max(6,wait//3))
            elif state=="Process only":
                good[p]+=1
                if good[p]>=6: failures[p]=0
            last[p]=reason
            print(p, color(state,97 if state=="Process only" else 91), "#",stats[p],flush=True)
        time.sleep(wait)

def freeform():
    if not ROOT:
        print("Root required")
        return
    keys=("enable_freeform_support","force_resizable_activities")
    old={k:probe("settings get global "+k) for k in keys}
    print(old)
    print("Device-wide. May need reboot. Arrange windows manually.")
    choice=input("1 Enable both | 2 Restore saved values | Enter cancel > ")
    if choice=="1":
        if not all(v in ("0","1","null") for v in old.values()):
            print("Cannot verify original settings")
            return
        opt.setdefault("original",old)
        write(OPT,opt)
        values=dict.fromkeys(keys,"1")
    elif choice=="2" and "original" in opt:
        values=opt["original"]
    else: return
    for k in keys:
        v=values[k]
        if v not in ("0","1","null"): raise ValueError("Invalid backup")
        root("settings delete global "+k if v=="null" else "settings put global "+k+" "+v)
        print(k,"OK" if probe("settings get global "+k)==v else "Not applied")

def learn():
    p=pick()
    if p not in cfg: return
    if input("1 Learn dialog | 2 Disable > ")=="2":
        cfg[p].pop("ref",None)
        return
    if not ROOT: raise ValueError("Root required")
    from PIL import Image
    print("Show the disconnect dialog within 8s")
    time.sleep(8)
    im=screen()
    print("Size",im.size)
    x,y,r,b=map(int,input("Left top right bottom > ").split())
    if not (0<=x<r<=im.width and 0<=y<b<=im.height): raise ValueError("Invalid crop")
    box=[x,y,r,b]
    pixels=sample(im,box)
    if max(pixels)-min(pixels)<50: raise ValueError("Include text")
    cfg[p]["ref"]=dict(size=list(im.size),box=box,pixels=pixels)

MENU=["Start Auto Rejoin","User ID labels","Same game / server","Individual target","Clear settings","List / Test launch","Detect Roblox","Performance","Freeform settings","Discord webhook","Restart on crash","Disconnect image","Retry delay","Device information","Diagnostics","Update manager","Restart manager","Exit","Save current Taskbar layout","Scheduled join (optional)","Test screen / dialog locally"]

def action(n):
    if n==1: watch()
    elif n==2:
        p=pick()
        uid=input("User ID label only (digits) > ").strip()
        if not re.fullmatch("[0-9]+",uid): raise ValueError("Digits required")
        cfg.setdefault(p,{})["uid"]=uid
    elif n in (3,4):
        selected=[p for p in names() if p in apps] if n==3 else [pick()]
        if not selected: raise ValueError("No apps found. Try 4 or 7.")
        print(*selected,sep="\n")
        if n==3 and input("Apply to these apps? [y/N] ").lower()!="y": return
        s=getpass("Place ID / private URL (hidden) > ").strip()
        target(s)
        print("Accepted:",len(selected),"targets")
        for p in selected: cfg.setdefault(p,{})["input"]=s
    elif n==5:
        if input("Type ALL to clear all app targets or Enter for one > ")=="ALL":
            cfg.clear()
        else:
            p=pick()
            if input("Remove "+p+"? [y/N] ").lower()=="y": cfg.pop(p,None)
    elif n==6:
        listing()
        if input("Test launch? [y/N] ").lower()=="y":
            p=pick()
            if not cfg.get(p,{}).get("input"): raise ValueError("Set target first")
            launch(p,cfg[p])
    elif n==7:
        scan()
        listing()
    elif n==8:
        opt["mode"]={"1":"Auto","2":"Low","3":"Normal"}[input("1 Auto | 2 Low 60s | 3 Normal 20s > ")]
    elif n==9: freeform()
    elif n==10:
        print("ON" if opt.get("hook") else "OFF","| Sends package, reason, attempt and request status to Discord.")
        s=getpass("Discord webhook URL or OFF > ").strip()
        if s.upper()=="OFF": opt.pop("hook",None)
        elif re.fullmatch(r"https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9._-]+",s): opt["hook"]=s
        else: raise ValueError("Invalid Discord URL")
    elif n==11:
        print("Restart closed apps:",opt.get("crash",True))
        opt["crash"]={"1":True,"2":False}[input("1 On | 2 Off > ")]
    elif n==12: learn()
    elif n==13:
        print("Current:",opt.get("delay",90))
        d=int(input("Retry seconds (30-600) > "))
        if not 30<=d<=600: raise ValueError("Out of range")
        opt["delay"]=d
    elif n in (14,15):
        scan()
        _,mem,cpu=profile(len(cfg))
        print("Android",probe("getprop ro.build.version.release"),probe("wm size"))
        print("Available MB",mem or "?", "CPU",cpu,"Root",ROOT,"Packages",len(apps))
        if n==15:
            print("Not visible:",sorted(set(cfg)-apps))
            try: print("Processes:",len(processes()))
            except ERRORS: print("Process check unavailable")
            if ROOT:
                try: print("Screenshot:",screen().size)
                except (ImportError,OSError,RuntimeError,subprocess.TimeoutExpired):
                    print("Capture unavailable or Pillow missing")
    elif n in (16,17):
        if n==16 and subprocess.call(["luxin","update"])!=0:
            print("Update failed")
            return
        os.execv(sys.executable,[sys.executable,__file__])
    elif n==18: raise SystemExit
    elif n==19:
        remember([p for p in names() if p in apps],True)
        return
    elif n==20:
        print("Current minutes:",opt.get("timer",0),"| 0 = OFF")
        print("Resends each target even during play while Auto Rejoin is running.")
        value=int(input("Minutes (10-1440, 0 off) > "))
        if value and not 10<=value<=1440: raise ValueError("Invalid interval")
        opt["timer"]=value
        print("Saved",value,"minutes" if value else "OFF")
    elif n==21:
        check_images()
        return
    else: raise ValueError("Choose 1-21")
    write(CONF,cfg)
    write(OPT,opt)

def main():
    os.umask(0o077)
    HOME.mkdir(exist_ok=True)
    lock=(HOME/"lock").open("a")
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    for path,d in ((CONF,cfg),(OPT,opt)):
        if path.exists(): d.update(json.loads(path.read_text()))
    while True:
        header()
        for i,title in enumerate(MENU,1): print(color(f"{i:2}"),title)
        try:
            choice=input("Select > ").strip()
            if not choice: continue
            n=int(choice)
            if ROOT is None and n in (1,2,3,4,5,6,9,12,19,21):
                print("Checking Android permissions...",flush=True)
                scan()
            action(n)
        except KeyboardInterrupt: continue
        except ImportError: print("Run pkg install python-pillow")
        except (ValueError,KeyError): print("Invalid input. Check selection, ID or link.")
        except ERRORS: print("Operation failed. Check 15 and device permissions.")
        input("Enter to return ")

if __name__=="__main__":
    try: main()
    except BlockingIOError: print("Already running")
    except (EOFError,KeyboardInterrupt): pass
    except (ValueError,OSError): print("Check ~/.luxin files and permissions")

PYTHON
python -c 'import sys; compile(open(sys.argv[1]).read(),"luxin","exec")' "$stage/app"
printf '#!%s/bin/bash\n' "$PREFIX" > "$stage/run"
cat >> "$stage/run" <<'LAUNCH'
set -eu
if [[ ${1:-} == update ]]; then
    tmp=$(mktemp)
    trap 'rm -f "$tmp"' EXIT
    curl -fsSL --retry 2 https://raw.githubusercontent.com/WangweiSama/LuxinRejoin/main/install.sh -o "$tmp"
    bash -n "$tmp" && bash "$tmp"
    exit $?
fi
if [[ -t 0 ]]; then
    stty sane 2>/dev/null || true
    trap 'stty sane 2>/dev/null || true' EXIT
fi
exec_python="$PREFIX/bin/python"
"$exec_python" -u "$PREFIX/bin/luxin.py"
LAUNCH
chmod 700 "$stage/run"
mv "$stage/app" "$PREFIX/bin/luxin.py"
mv "$stage/run" "$PREFIX/bin/luxin"
echo 'Installed. Run luxin or luxin update.'

