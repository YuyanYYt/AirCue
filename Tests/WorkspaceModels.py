"""Test only the configured Beijing Model Studio workspace with synthetic inputs."""
from pathlib import Path
import getpass
import json
import re
import subprocess
import sys
import urllib.request
import urllib.error
import ssl

class LocalOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

def connection(prompt=False):
    prefs=Path.home()/"Library/Application Support/CptDive/preferences.json"
    url=json.loads(prefs.read_text())["endpoint"].rstrip("/")
    if not re.fullmatch(r"https://ws-[a-z0-9-]+\.cn-beijing\.maas\.aliyuncs\.com/compatible-mode/v1",url):
        raise SystemExit("Select a Beijing workspace first.")
    if prompt:
        key=getpass.getpass("Workspace API key (hidden): ").strip()
    else:
        p=subprocess.run(["/usr/bin/security","find-generic-password","-s","com.cptdive.mac.connection","-a",url,"-w"],
                         stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,timeout=22)
        if p.returncode: raise SystemExit("Configured workspace key unavailable.")
        key=p.stdout.decode().strip()
    if not key.startswith("sk-") or any(ch.isspace() for ch in key): raise SystemExit("Missing key")
    return url,key

def discover(url,key):
    req=urllib.request.Request(url+"/models",headers={"Authorization":"Bearer "+key})
    client=urllib.request.build_opener(LocalOnly)
    try:
        with client.open(req,timeout=12) as response:
            data=json.load(response)
        names=sorted(set(d["id"] for d in data.get("data",[]) if isinstance(d,dict) and re.fullmatch("[a-zA-Z0-9_.:/-]{2,95}",d.get("id",""))))
        print("HTTP 200",len(names))
        print("\n".join(m for m in names if any(k in m.lower() for k in ["qwen","vl-","vision","kimi","glm","gui","omni","ui-tars","minimax"])))
    except urllib.error.HTTPError as e:
        print("Model listing HTTP",e.code)
    except (ValueError,OSError,ssl.SSLError) as e:
        print("List failure",type(e).__name__)

if __name__=="__main__":
    url,key=connection("--prompt" in sys.argv)
    args=[a for a in sys.argv[1:] if a!="--prompt"]
    if not args:
        discover(url,key)
    elif args[0] in ["SceneBench","LivePractice"]:
        if not all(n in ["--json","--once","--low","--balanced","--challenge"] or re.fullmatch("(?:qwen|gui-plus|kimi-|glm-)[a-zA-Z0-9_.-]*",n) for n in args[1:]):
            raise SystemExit("Invalid model or option")
        exe=Path(__file__).resolve().parents[1]/".build"/args[0]
        if not exe.is_file() or exe.is_symlink(): raise SystemExit("Build test executable first")
        p=subprocess.run([str(exe),*args[1:]],input=(url+"\n"+key+"\n").encode())
        sys.exit(p.returncode)
    else:
        raise SystemExit("Unknown test")
