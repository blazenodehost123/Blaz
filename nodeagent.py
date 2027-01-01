#!/usr/bin/env python3
"""Blaze Node Docker Agent — compatibility API for the original Blaze Node Discord bot.
Run only on a VPS you own/manage. Protect this API with a long random key and firewall it.
"""
import os, re, shlex, subprocess, time, json, shutil, socket
from pathlib import Path
from typing import Optional
from fastapi import FastAPI, HTTPException, Query
from pydantic import BaseModel
import psutil

APP_NAME = "Blaze Node Docker Agent"
API_KEY = os.getenv("NODE_AGENT_API_KEY", "")
STATE_DIR = Path(os.getenv("BLAZE_AGENT_STATE", "/var/lib/blaze-node-agent"))
STATE_DIR.mkdir(parents=True, exist_ok=True)
PORT_STATE = STATE_DIR / "port-forwards.json"
SNAP_DIR = STATE_DIR / "snapshots"
SNAP_DIR.mkdir(exist_ok=True)
app = FastAPI(title=APP_NAME, version="1.0.0")

class ExecuteBody(BaseModel):
    command: str


def auth(key: str):
    if not API_KEY or key != API_KEY:
        raise HTTPException(status_code=401, detail="Invalid or unset node agent API key")

def run(args, timeout=120, check=True):
    p = subprocess.run(args, text=True, capture_output=True, timeout=timeout)
    if check and p.returncode:
        raise RuntimeError((p.stderr or p.stdout or "Command failed").strip())
    return p

def safe_name(s):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}", s):
        raise ValueError("Invalid container name")
    return s

def exists(name):
    p=run(["docker","inspect",name],check=False)
    return p.returncode == 0

def container_ip(name):
    p=run(["docker","inspect","-f","{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}",name])
    return p.stdout.strip()

def load_ports():
    try: return json.loads(PORT_STATE.read_text())
    except Exception: return {}
def save_ports(data): PORT_STATE.write_text(json.dumps(data, indent=2))

def lxc_compat(command: str):
    """Translate the subset of LXC CLI used by the supplied bot into Docker operations."""
    argv=shlex.split(command)
    if argv and argv[0] == "lxc": argv=argv[1:]
    if not argv: raise ValueError("Empty command")
    op=argv[0]
    if op == "list":
        return run(["docker","ps","-a","--format","{{.Name}}|{{.State}}|{{.Image}}|{{.Status}}"]).stdout
    if op in ("storage", "profile"):
        return "Docker storage is managed by the host Docker storage driver.\n"
    if op == "init":
        if len(argv)<3: raise ValueError("Usage: init IMAGE NAME")
        image, name=argv[1], safe_name(argv[2])
        # LXC image aliases are normalized to official OCI images.
        image=image.replace("images:debian/", "debian:")
        if image.startswith("ubuntu:") or image.startswith("debian:"):
            pass
        else: raise ValueError("Only Ubuntu and Debian base images are enabled")
        if exists(name): raise RuntimeError(f"Container {name} already exists")
        run(["docker","pull",image],timeout=600)
        run(["docker","create","--name",name,"--label","blaze.node=managed","--restart","unless-stopped",image,"/bin/sh","-c","while :; do sleep 3600; done"])
        return f"Created Docker VPS {name} from {image}"
    if op == "config":
        if len(argv)<4: raise ValueError("Invalid config command")
        action=argv[1]; name=safe_name(argv[2]); key=argv[3]
        if action == "set":
            value=argv[4] if len(argv)>4 else ""
            if key == "limits.memory":
                run(["docker","update","--memory",value,name]); return "Memory limit updated"
            if key == "limits.cpu":
                cpus=value if "." in value else f"{value}.0"
                run(["docker","update","--cpus",cpus,name]); return "CPU limit updated"
            # LXC-only security/nesting/kernel knobs have no safe 1:1 Docker equivalent.
            if key.startswith("security.") or key in ("linux.kernel_modules","raw.lxc"):
                return f"Ignored LXC-only setting {key}; Docker uses host kernel and daemon security policy."
            return f"Setting {key} is not supported by Docker adapter"
        if action == "device" and len(argv)>4:
            sub=argv[2]; name=safe_name(argv[3]); device=argv[4]
            if sub == "set" and device == "root":
                # Docker overlay2 does not offer portable per-container rootfs quotas.
                return "Disk size recorded by bot; enforceable rootfs quotas require a quota-capable Docker storage driver/filesystem."
            if sub == "add" and len(argv)>5:
                devname=argv[4]
                if devname.startswith(("tcp_proxy_","udp_proxy_")):
                    spec=" ".join(argv[5:])
                    m=re.search(r"listen=(tcp|udp):0\.0\.0\.0:(\d+).*connect=(tcp|udp):127\.0\.0\.1:(\d+)",spec)
                    if not m: raise ValueError("Unsupported proxy mapping")
                    proto, hostport, destport=m.group(1),int(m.group(2)),int(m.group(3))
                    ip=container_ip(name)
                    if not ip: raise RuntimeError("Container has no IP; start it first")
                    # Host-side socat process is recorded so it can be stopped later.
                    socat="TCP" if proto=="tcp" else "UDP"
                    proc=subprocess.Popen(["socat",f"{socat}-LISTEN:{hostport},reuseaddr,fork",f"{socat}:{ip}:{destport}"],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
                    data=load_ports(); data[f"{name}:{devname}"]={"pid":proc.pid,"host_port":hostport,"proto":proto}; save_ports(data)
                    return f"Forwarding {proto} {hostport} -> {ip}:{destport}"
            if sub == "remove":
                key=f"{name}:{device}"; data=load_ports(); item=data.pop(key,None); save_ports(data)
                if item:
                    try: os.kill(item["pid"],15)
                    except ProcessLookupError: pass
                return "Port forward removed" if item else "Port forward not found"
        return "Docker config operation ignored"
    if op in ("start","stop","restart","delete","info","exec","copy","rename","snapshot","restore"):
        if op == "exec":
            if len(argv)<4: raise ValueError("Invalid exec syntax")
            name=safe_name(argv[1]); sep=argv.index("--") if "--" in argv else 2
            cmd=argv[sep+1:] if sep < len(argv)-1 else argv[2:]
            return run(["docker","exec",name]+cmd,timeout=180).stdout
        if op == "start":
            name=safe_name(argv[1]); run(["docker","start",name]); return "started"
        if op == "stop":
            name=safe_name(argv[1]); run(["docker","stop","-t","20",name]); return "stopped"
        if op == "restart":
            name=safe_name(argv[1]); run(["docker","restart",name]); return "restarted"
        if op == "delete":
            name=safe_name(argv[1]); run(["docker","rm","-f",name]); return "deleted"
        if op == "info":
            name=safe_name(argv[1]); return run(["docker","inspect",name]).stdout
        if op == "copy":
            old=safe_name(argv[1]); new=safe_name(argv[2]); image=f"blaze-snapshot:{new}"
            run(["docker","commit",old,image]); run(["docker","create","--name",new,image,"/bin/sh","-c","while :; do sleep 3600; done"]); return new
        if op == "rename":
            old=safe_name(argv[1]); new=safe_name(argv[2]); run(["docker","rename",old,new]); return new
        if op == "snapshot":
            if len(argv)>1 and argv[1]=="list":
                name=safe_name(argv[2]); p=run(["docker","images","--format","{{.Repository}}:{{.Tag}}"],check=False)
                return "\n".join(x for x in p.stdout.splitlines() if x.startswith(f"blaze-snapshot:{name}-"))
            name=safe_name(argv[1]); snap=safe_name(argv[2]); tag=f"blaze-snapshot:{name}-{snap}"
            run(["docker","commit",name,tag]); return tag
        if op == "restore":
            name=safe_name(argv[1]); snap=safe_name(argv[2]); image=f"blaze-snapshot:{name}-{snap}"
            if not run(["docker","image","inspect",image],check=False).returncode==0: raise RuntimeError("Snapshot not found")
            run(["docker","rm","-f",name],check=False); run(["docker","create","--name",name,image,"/bin/sh","-c","while :; do sleep 3600; done"]); return "restored"
    raise ValueError(f"Unsupported LXC compatibility operation: {op}")

@app.get("/health")
def health(): return {"ok":True,"agent":APP_NAME,"docker":shutil.which("docker") is not None}

@app.post("/api/execute")
def execute(body: ExecuteBody, api_key: str = Query(default="")):
    auth(api_key)
    try:
        output=lxc_compat(body.command)
        return {"returncode":0,"stdout":output or "OK","stderr":""}
    except Exception as e:
        return {"returncode":1,"stdout":"","stderr":str(e)}

@app.get("/api/get_host_stats")
def host_stats(api_key: str = Query(default="")):
    auth(api_key)
    vm=psutil.virtual_memory()
    return {"cpu":psutil.cpu_percent(interval=0.2),"ram":vm.percent,"ram_used_mb":int(vm.used/1048576),"ram_total_mb":int(vm.total/1048576),"disk":psutil.disk_usage('/').percent}

@app.post("/api/get_container_stats")
def container_stats(body: dict, api_key: str = Query(default="")):
    auth(api_key); name=safe_name(body.get("container",""))
    if not exists(name): raise HTTPException(404,"Container not found")
    info=json.loads(run(["docker","inspect",name]).stdout)[0]
    state=info["State"]
    s=run(["docker","stats","--no-stream","--format","{{.CPUPerc}}|{{.MemUsage}}",name]).stdout.strip().split('|')
    cpu=float(s[0].replace('%','')) if s else 0.0
    mem=s[1].split('/') if len(s)>1 else ["0MiB","0MiB"]
    def mb(v):
        m=re.match(r"([0-9.]+)\\s*(KiB|MiB|GiB|KB|MB|GB)?",v.strip(),re.I)
        if not m:return 0
        return int(float(m.group(1))*({'kib':1/1024,'mib':1,'gib':1024,'kb':1/1000,'mb':1,'gb':1000}.get((m.group(2) or 'mb').lower(),1)))
    used,total=mb(mem[0]),mb(mem[1]) if len(mem)>1 else 0
    return {"status":state.get("Status","unknown"),"cpu":cpu,"ram":{"used":used,"total":total,"pct":used/total*100 if total else 0},"disk":"Docker overlay storage (host quota dependent)","uptime":"Use !vps-uptime for in-container uptime"}
