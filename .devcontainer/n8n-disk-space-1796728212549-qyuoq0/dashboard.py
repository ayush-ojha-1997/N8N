import os, time, subprocess, shutil, secrets, html, threading, calendar, datetime
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs
ROOT=Path.home()/'.n8n-disk-lab'
LAB=ROOT/'disk'
MIB=1024*1024
LOCK=threading.Lock()
NONCE=secrets.token_urlsafe(32)
error=''
deleted=[]
def call(*args): return subprocess.run(args,check=True,capture_output=True,text=True)
def mounted(): return subprocess.run(['mountpoint','-q',str(LAB)]).returncode==0
def usage():
    if not mounted(): raise RuntimeError('Test disk not mounted; refusing disk operations')
    u=shutil.disk_usage(LAB)
    return round(u.used/u.total*100),round(u.free/u.total*100)
def initialize():
    ROOT.mkdir(mode=0o700,exist_ok=True)
    LAB.mkdir(mode=0o700,exist_ok=True)
    if not mounted():
        if any(LAB.iterdir()): raise RuntimeError('Mount point is not empty')
        call('sudo','-n','mount','-t','tmpfs','-o',f'size=100M,mode=0700,uid={os.getuid()},gid={os.getgid()}','tmpfs',str(LAB))
    if (LAB/'recent-1.log').exists(): return
    if any(LAB.iterdir()): raise RuntimeError('Unexpected files in lab disk')
    for prefix,count,size,days in [('old',7,10,75),('recent',2,11,7)]:
        for i in range(1,count+1):
            p=LAB/f'{prefix}-{i}.log'
            with p.open('xb') as f:
                for _ in range(size): f.write(bytes(MIB))
            ts=time.time()-days*86400
            os.utime(p,(ts,ts))
    if usage()[0]<=90: raise RuntimeError('Disk usage did not exceed 90%')
def cleanup():
    if not mounted(): raise RuntimeError('Test disk missing')
    now=datetime.datetime.now(datetime.timezone.utc)
    month=now.month-2; year=now.year
    if month<=0: month+=12;year-=1
    cutoff=now.replace(year=year,month=month,day=min(now.day,calendar.monthrange(year,month)[1])).timestamp()
    for p in sorted(LAB.glob('old-*.log')):
        if p.is_symlink() or not p.is_file(): continue
        st=p.stat()
        if st.st_mtime<cutoff:
            p.unlink();deleted.append((p.name,st.st_size//MIB))
    if usage()[1]<=30: raise RuntimeError('Free space target not reached')
try: initialize()
except Exception as e: error=str(e)
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in ('/','/index.html'): self.send_error(404);return
        self.page()
    def do_POST(self):
        global error
        if self.path!='/cleanup': self.send_error(404);return
        try:
            size=int(self.headers.get('Content-Length','0'))
            if size<1 or size>2048: self.send_error(400);return
            fields=parse_qs(self.rfile.read(size).decode())
            if not secrets.compare_digest(fields.get('nonce',[''])[0],NONCE):self.send_error(403);return
            with LOCK:
                if not error: cleanup()
        except Exception as e: error=str(e)
        self.send_response(303);self.send_header('Location','/');self.end_headers()
    def page(self):
        with LOCK:
            try:
                used,free=usage()
                rows=''.join(f'<tr><td>{html.escape(p.name)}</td><td>{p.stat().st_size//MIB} MiB</td><td>{datetime.datetime.fromtimestamp(p.stat().st_mtime).strftime("%Y-%m-%d")}</td></tr>' for p in sorted(LAB.glob('*.log')) if p.is_file() and not p.is_symlink())
                state='CRITICAL - disk above 90%' if used>90 else 'HEALTHY - housekeeping completed' if free>30 else 'WARNING'
                details=f'<h2>{state}</h2><h1>{used}% used / {free}% free</h1><progress max="100" value="{used}"></progress><p>100 MiB isolated filesystem | {html.escape(str(LAB))}</p><table><tr><th>File</th><th>Size</th><th>Modified</th></tr>{rows}</table>'
                if used>90 and not error: details+=f'<form method="post" action="/cleanup"><input type="hidden" name="nonce" value="{NONCE}"><button>Start Housekeeping</button></form>'
                if deleted: details+=f'<h2>Housekeeping result</h2><p>Deleted {len(deleted)} old files; reclaimed {sum(x[1] for x in deleted)} MiB; retained recent files.</p><p>'+html.escape(', '.join(x[0] for x in deleted))+'</p>'
            except Exception as e: details='<p>'+html.escape(str(e))+'</p>'
            if error: details+='<p class="err">ERROR: '+html.escape(error)+'</p>'
        body=('<!doctype html><html><meta name="viewport" content="width=device-width"><title>Disk housekeeping</title><style>body{font:17px system-ui;max-width:820px;margin:40px auto;padding:20px;color:#17233a;background:#f3f6fa}main{background:white;padding:28px;border-radius:12px}table{width:100%;border-collapse:collapse}td,th{padding:9px;text-align:left;border-bottom:1px solid #ddd}progress{width:100%;height:24px}button{margin-top:20px;background:#176b43;color:white;border:0;padding:14px 24px;font:inherit;border-radius:8px;cursor:pointer}.err{color:#b91c1c}</style><main><h1>Middleware Disk Housekeeping Lab</h1>'+details+'</main></html>').encode()
        self.send_response(200);self.send_header('Content-Type','text/html; charset=utf-8');self.send_header('Cache-Control','no-store');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
ThreadingHTTPServer(('0.0.0.0',8765),Handler).serve_forever()
