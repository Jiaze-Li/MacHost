import json,os,re,sys
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
from guard import risk, record
def deny(data,cwd):
    text=data.get('code','')
    targets=[data.get(k,'') for k in ('app','app_path','bundle_id','application','bundleId')]
    targets.extend(m[2] for m in re.finditer(r"""\b(?:getApp|launchApp|openApp)\s*\(\s*(["'`])([^"'`\n]+)\1""",text))
    for target in targets:
        if not isinstance(target,str) or not target:continue
        if target.lower() in ('rhythm','local.rhythm.daily','rhythm.app'):return True
        if '/' in target:
            if risk(target,cwd):return True
        else:
            name=target if target.endswith('.app') else target+'.app'
            for folder in (Path.home()/'Applications',Path(cwd),Path(cwd)/'.build/release',Path(cwd)/'.build/debug'):
                t=folder/name
                if t.is_dir() and risk(str(t),cwd):return True
    return False
if __name__=='__main__':
    event=json.load(sys.stdin)
    if deny(event.get('tool_input',{}),event.get('cwd') or os.getcwd()):
        record('desktop')
        print('Agent Guard: 该应用可能主动抢占焦点，请在独立测试环境验证。',file=sys.stderr)
        sys.exit(2)
