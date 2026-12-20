"""Prepare a project-local Rust toolchain from the official release manifest."""
import concurrent.futures, hashlib, pathlib, platform, subprocess, tomllib
root=pathlib.Path(__file__).resolve().parents[1]
build=root/'.build'
dl=build/'rust-download'
dl.mkdir(exist_ok=True,parents=True)
prefix=build/'rust'
prefix.mkdir(exist_ok=True,parents=True)
arch={'arm64':'aarch64','x86_64':'x86_64'}[platform.machine()]+'-apple-darwin'
manifest=build/'rust-stable.toml'
def download(url,path):
    subprocess.run(['curl','--fail','--silent','--show-error','--retry','2','--max-time','200','--proto','=https',url,'-o',str(path)],check=True)
if not manifest.exists():
    download('https://static.rust-lang.org/dist/channel-rust-stable.toml',manifest)
pkg=tomllib.loads(manifest.read_text())['pkg']
def stage(name):
    part=pkg[name]['target'][arch]
    url=part['xz_url']
    if not url.startswith('https://static.rust-lang.org/dist/'): raise ValueError('Unexpected origin')
    archive=dl/url.rsplit('/',1)[1]
    if not archive.is_file() or hashlib.sha256(archive.read_bytes()).hexdigest()!=part['xz_hash']:
        download(url,archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest()!=part['xz_hash']: raise ValueError('Checksum mismatch')
    print('Verified',archive.name,flush=True)
    subprocess.run(['tar','-xJf',str(archive),'-C',str(dl)],check=True)
    return dl/archive.name.removesuffix('.tar.xz')
with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
    dirs=list(pool.map(stage,['rustc','rust-std','cargo','rustfmt-preview']))
for part in dirs:
    subprocess.run(['sh','install.sh','--prefix='+str(prefix),'--disable-ldconfig'],cwd=part,check=True)
subprocess.run([str(prefix/'bin'/'rustc'),'--version'],check=True)
