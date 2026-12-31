#!/usr/bin/python3 -I
import ctypes as c, json, os, re, shlex, sys, time
from pathlib import Path
ROOT = Path(__file__).resolve().parent
lib=c.CDLL('/usr/lib/libSystem.B.dylib')
def pressure():
    n=c.c_int()
    if lib.sysctlbyname(b'kern.memorystatus_vm_pressure_level',c.byref(n),c.byref(c.c_size_t(4)),None,0):
        return 0
    return n.value
def record(client):
    # A logging failure must never change the hook decision.
    try:
        path = ROOT / 'denials.log'
        flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
        line = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()) + ' ' + client + '\n'
        for attempt in range(2):
            with os.fdopen(os.open(path, flags, 0o600), 'ab') as stream:
                if attempt or os.fstat(stream.fileno()).st_size < 65536:
                    stream.write(line.encode())
                    break
                os.replace(path, ROOT / 'denials.previous')
    except OSError:
        pass

def segments(cmd):
    lex=shlex.shlex(cmd,posix=True,punctuation_chars=';&|()')
    lex.whitespace_split=True
    parts=[]
    try:
        for w in lex:
            if w and all(ch in ';&|()' for ch in w):
                if parts: yield parts
                parts=[]
            else: parts.append(w)
    except ValueError: pass
    if parts: yield parts

def command_lines(cmd):
    # Ignore literal file content, but still inspect shell here-documents.
    end = None
    for line in cmd.splitlines():
        if end:
            if line.lstrip('\t') == end:
                end = None
            continue
        yield line
        literal = re.match(r"""^\s*(?:/bin/)?cat\s+[^;&|`$]*?<<-?\s*(['"])(\w+)\1\s*$""", line)
        if literal:
            end = literal[2]

def risk(target, cwd):
    import mmap, plistlib, stat
    raw=os.path.expandvars(os.path.expanduser(target))
    path=Path(cwd)/raw
    if path.name in ("Rhythm","Rhythm.app","local.rhythm.daily"): return True
    if path.suffix=='.app':
        # Do not suppress ordinary daily use of installed, system-wide apps.
        if str(path).startswith(('/Applications/','/System/Applications/')): return False
        try:
            with (path/'Contents/Info.plist').open('rb') as f: exe=plistlib.load(f)['CFBundleExecutable']
            path=path/'Contents/MacOS'/exe
        except Exception:
            return True
    elif '/' not in raw: return False
    try:
        st=path.stat()
        if not stat.S_ISREG(st.st_mode) or st.st_size<4: return False
        if str(path).startswith(('/System/','/usr/','/bin/','/sbin/','/opt/homebrew/','/Applications/')): return False
        if st.st_size>128*1024*1024: return '.app/Contents/MacOS/' in str(path)
        with path.open('rb') as f:
            if f.read(4) not in (b'\xcf\xfa\xed\xfe',b'\xca\xfe\xba\xbe',b'\xca\xfe\xba\xbf'): return False
            with mmap.mmap(f.fileno(),0,access=mmap.ACCESS_READ) as data:
                return (data.find(b'activateIgnoringOtherApps:')>=0 and
                    any(data.find(k)>=0 for k in (b'makeKeyWindow',b'makeKeyAndOrderFront:',b'showRelativeToRect:ofView:preferredEdge:'))) or any(data.find(k)>=0 for k in (b'_CGEventTapCreate',b'_CGDisplayCapture',b'_CGCaptureAllDisplays'))
    except (ValueError,OSError): return bool(re.match(r'^(?:[.~/$]|[\w-]+/)[^()\n]*\.app/Contents/MacOS/[^/()]+$',raw))

def check(cmd,mem,depth=0,cwd=None):
    cwd=cwd or os.getcwd()
    if depth>3: return None
    for line in command_lines(cmd.replace('\\\n',' ')):
        for a in segments(line):
            while a and (re.match(r'^\w+=',a[0]) or os.path.basename(a[0]) in ('sudo','env','exec','command','nice','nohup','time','xcrun')): a=a[1:]
            if not a: continue
            exe=os.path.basename(a[0])
            args=' '.join(a[1:])
            if '--admin' in a and ('pr','merge') in zip(a,a[1:]):
                return '禁止 agent 用 --admin 绕过合并检查。等所有检查通过、pr-bot 给出 READY 后用普通命令合并；确需绕过，由用户手动操作。'
            if exe in ('sh','zsh','bash'):
                for i,arg in enumerate(a[1:-1],1):
                    if arg.startswith('-') and 'c' in arg:
                        reason=check(a[i+1],mem,depth+1,cwd)
                        if reason: return reason
            if exe=='cd' and len(a)>1:
                cwd=os.path.abspath(os.path.join(cwd,os.path.expanduser(os.path.expandvars(a[1]))))
            if exe=='open':
                for j,arg in enumerate(a[1:],1):
                    if a[j-1] in ('-a','-b') or arg.lower().endswith('.app'):
                        if risk(arg,cwd) or ('/' not in arg and risk(str(Path.home()/'Applications'/(arg+'.app')),cwd) and (Path.home()/'Applications'/(arg+'.app')).exists()):
                            return '拒绝自动打开可能接管焦点的应用。请用无桌面测试或手动打开。'
            if (risk(a[0],cwd)
                or exe=='swift' and re.search(r'^run\b.*\bRhythm\b',args)
                or exe=='osascript' and re.search(r'(?i)(system events.*(keystroke|key code|click|frontmost)|Rhythm.*activate)',args)
                or exe in ('cliclick','yabai-click','cgsim')):
                return '已阻止可能抢焦点或控制全局输入的开发命令。请在隔离环境中测试。'
            if exe in ('killall','pkill') and re.search(r'\b(WindowServer|loginwindow)\b',args):
                return '禁止中断桌面会话。'
            build=(exe in ('make','gmake','ninja','cmake','xcodebuild','swiftc','clang','clang++','gcc','g++','gradle','gradlew','mvn','mvnw','pytest','jest','vitest','msbuild','xargs','parallel')
                or exe in ('swift','cargo','go','npm','pnpm','yarn','bun','docker','dotnet','bazel','uv','python','python3','pip','pip3') and re.search(r'\b(build|test|check|compile|install|pytest|run|dev|ci|publish)\b',args))
            if not build: continue
            if mem>=4: return '系统内存压力严重，暂缓新任务，恢复后重试。'
    return None

def main():
    mode=sys.argv[1] if len(sys.argv)>1 else 'status'
    if mode=='status':
        print('内存压力', {1:'正常',2:'警告',4:'严重'}.get(pressure(),'未知'))
        return
    if mode not in ('codex','claude','gemini','opencode','agy'):
        sys.exit(2)
    event=json.load(sys.stdin)
    data=event.get('tool_input') or event.get('toolCall',{}).get('args',{}) or {}
    cmd=data.get('command',data.get('CommandLine',data.get('cmd','')))
    if isinstance(cmd,list): cmd=shlex.join(cmd)
    reason=check(cmd,pressure(),cwd=event.get('cwd'))
    if reason: record(mode)
    if mode=='agy':
        print(json.dumps(dict(decision='deny',reason=reason) if reason else {}))
    elif reason:
        print('Agent Guard: '+reason,file=sys.stderr)
        sys.exit(2)
    elif mode=='gemini': print('{}')
if __name__=='__main__': main()
