#!/data/data/com.termux/files/usr/bin/bash
set -eu
: "${PREFIX:?Run in Termux}"
command -v python >/dev/null || pkg install -y python
command -v curl >/dev/null || pkg install -y curl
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

ROOT=False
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
    r = subprocess.run((["su","-c",cmd] if ROOT else shlex.split(cmd)), capture_output=True,timeout=20)
    if r.returncode:
        raise RuntimeError("Root command failed: " + cmd.split()[0])
    return r.stdout if binary else (r.stdout+r.stderr).decode(errors="replace")

def launch(p,c):
    uri = target(c["input"])
    out = root("am start -a android.intent.action.VIEW -p "+shlex.quote(p)+" -d "+shlex.quote(uri))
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

def save(cfg):
    tmp=CONF.with_suffix(".tmp")
    tmp.write_text(json.dumps(cfg))
    tmp.replace(CONF)

def watch(cfg):
    if not cfg:
        return
    failures={p:0 for p in cfg}
    due={p:0 for p in cfg}
    hits={p:0 for p in cfg}
    healthy={p:0 for p in cfg}
    interval=profile(len(cfg))[0]
    print("Watching every",interval,"seconds. Ctrl+C to stop.")
    while True:
        try:
            running=processes()
        except ERRORS:
            print("Process check failed; skipping cycle")
            time.sleep(interval)
            continue
        im=None
        if any("ref" in c and p in running for p,c in cfg.items()):
            try:
                im=screen()
            except (ImportError,OSError,RuntimeError,subprocess.TimeoutExpired):
                print("Screen unavailable; checking processes only")
        for p,c in cfg.items():
            if time.monotonic()<due[p]:
                continue
            bad=p not in running
            if not bad and "ref" in c:
                if im is None:
                    hits[p]=0
                    continue
                bad=match(im,c["ref"])
            if not bad:
                hits[p]=0
                healthy[p]+=1
                if healthy[p]>=6:
                    failures[p]=0
                continue
            healthy[p]=0
            hits[p]+=1
            if hits[p]<2:
                continue
            hits[p]=0
            try:
                launch(p,c)
            except ERRORS:
                print(p,"Launch failed")
            due[p]=time.monotonic()+min(600,90*2**min(3,failures[p]))
            failures[p]+=1
            time.sleep(interval//3)
        time.sleep(interval)

def main():
    os.umask(0o077)
    HOME.mkdir(exist_ok=True)
    lock=(HOME/"lock").open("w")
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    global ROOT
    ROOT=True
    ROOT=probe("id -u")=="0"
    apps=set(re.findall(r"^package:([A-Za-z0-9_.]+)$",probe("pm list packages"),re.M))
    cfg=json.loads(CONF.read_text()) if CONF.exists() else {}
    while True:
        interval,mem,cpus=profile(len(cfg))
        print("LUXIN 2 | Root:",ROOT,"| Available MB:",mem or "?","| CPUs:",cpus,"| Interval:",interval,"s")
        if not ROOT: print("Manual launch only. Android may restrict links.")
        names=sorted(set(cfg)|{p for p in apps if "roblox" in p.lower()})
        for i,p in enumerate(names,1):
            c=cfg.get(p,{})
            print(i,p, ("Public" if c["input"].isdigit() else "Private") if c else "-", "Image" if "ref" in c else "")
        op=input("1 Setup | 2 Test | 3 Monitor | 4 Learn disconnect | 5 Disable image | 6 Remove | 7 Diagnose | 8 Setup all | 0 Exit > ").strip()
        if op=="0": return
        if op=="3":
            if not ROOT or not cfg or not set(cfg)<=apps:
                print("Monitor requires root, setup and verified packages. See 7.")
                continue
            try: processes()
            except ERRORS:
                print("Cannot verify processes; monitoring disabled.")
                continue
            watch(cfg)
            continue
        if op=="7":
            print("Android:",probe("getprop ro.build.version.release") or "?","|",probe("wm size") or "Size unknown")
            print("Configured but not visible:", sorted(set(cfg)-apps))
            try: print("Process list readable:",bool(processes()))
            except ERRORS: print("Process list restricted")
            if ROOT:
                try: print("Screen capture:",screen().size)
                except (OSError,RuntimeError,subprocess.TimeoutExpired,ImportError): print("Screen unavailable or Pillow missing")
            continue
        if op=="8":
            selected=[p for p in names if p in apps and "roblox" in p.lower()]
            if selected and input("Apply to "+", ".join(selected)+"? [y/N] ").lower()=="y":
                s=getpass("Place ID or private URL > ").strip()
                try: target(s)
                except ValueError as e:
                    print(e)
                    continue
                for p in selected: cfg.setdefault(p,{})["input"]=s
                save(cfg)
            continue
        n=input("App number or exact package > ").strip()
        p=names[int(n)-1] if n.isdigit() and 0<int(n)<=len(names) else n
        if not re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+",p): continue
        if op=="1":
            s=getpass("Place ID or private URL (hidden) > ").strip()
            try: target(s)
            except ValueError as e:
                print(e)
                continue
            cfg[p]={"input":s}
        elif p not in cfg: continue
        elif op=="2":
            try: launch(p,cfg[p])
            except ERRORS: print("Launch failed. Check app and link support.")
        elif op=="4":
            if not ROOT: continue
            print("Show the disconnected dialog within 8 seconds.")
            time.sleep(8)
            im=screen()
            print("Screen width, height:",im.size)
            x,y,r,b=map(int,input("Dialog crop: left top right bottom > ").split())
            if not (0<=x<r<=im.width and 0<=y<b<=im.height): continue
            box=[x,y,r,b]
            pixels=sample(im,box)
            if max(pixels)-min(pixels)<50:
                print("Select a region including contrasting text")
                continue
            cfg[p]["ref"]=dict(size=list(im.size),box=box,pixels=pixels)
        elif op=="5": cfg[p].pop("ref",None)
        elif op=="6": del cfg[p]
        save(cfg)

if __name__=="__main__":
    try: main()
    except KeyboardInterrupt: print("Stopped")
    except BlockingIOError: print("Already running")
    except subprocess.TimeoutExpired: print("Root command timed out")
    except ImportError: print("Install Pillow for image checks")
    except (ValueError,RuntimeError,OSError) as e: print(e)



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
exec python "$PREFIX/bin/luxin.py"
LAUNCH
chmod 700 "$stage/run"
mv "$stage/app" "$PREFIX/bin/luxin.py"
mv "$stage/run" "$PREFIX/bin/luxin"
echo 'Installed. Run luxin or luxin update.'
