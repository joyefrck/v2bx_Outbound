"""Validate generated and legacy sing config using the actual packaged runtime."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
root=Path(__file__).resolve().parents[1]
binary=Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix='v2bx-config-runtime-') as td:
    work=Path(td)
    subprocess.run(['bash','-c','source "$1"; check_ipv6_support(){ echo 0; }; write_route_templates "$2"','templates',str(root/'src/manager/templates.sh'),str(work)],check=True)
    origin=work/'sing_origin.json'
    modern=json.loads(origin.read_text())
    for mode in ['modern','legacy']:
        if mode=='legacy':
            modern['dns']['servers']=[{'tag':'cf','address':'1.1.1.1'}]
            modern['outbounds'].append({'type':'block','tag':'block'})
            for rule in modern['route']['rules']:
                if rule.get('action')=='reject':del rule['action'];rule['outbound']='block'
            origin.write_text(json.dumps(modern))
        main=work/'config.json';main.write_text(json.dumps({'Cores':[{'Type':'sing','OriginalPath':str(origin)}],'Nodes':[]}))
        digest=hashlib.sha256(origin.read_bytes()).digest()
        subprocess.run([str(binary),'check-config','-c',str(main)],cwd=work,check=True)
        with (work/'server.log').open('w') as log:
            proc=subprocess.Popen([str(binary),'server','-c',str(main)],cwd=work,stdout=log,stderr=log)
            try:
                time.sleep(1)
                if proc.poll() is not None:raise RuntimeError((work/'server.log').read_text())
            finally:
                proc.terminate();proc.wait(timeout=10)
        assert hashlib.sha256(origin.read_bytes()).digest()==digest,'original config was modified'
    xray=json.loads(subprocess.run(['bash','-c','source "$1"; jq -n --arg root "$2" "$(m_core_filter) \\"xray\\"|core_config(\\$root)"','xray-core',str(root/'src/manager/config.sh'),str(work)],check=True,capture_output=True,text=True).stdout)
    assert xray['XrayConnectionConfig']['connIdle']==300,xray
    xray['AssetPath']=str(binary.parent);xray['Log']={'Level':'error'}
    main.write_text(json.dumps({'Cores':[xray],'Nodes':[]}))
    subprocess.run([str(binary),'check-config','-c',str(main)],cwd=work,check=True)
    with (work/'xray.log').open('w') as log:
        proc=subprocess.Popen([str(binary),'server','-c',str(main)],cwd=work,stdout=log,stderr=log)
        try:
            time.sleep(1)
            if proc.poll() is not None:raise RuntimeError((work/'xray.log').read_text())
        finally:
            proc.terminate();proc.wait(timeout=10)
    main.write_text(json.dumps({'Cores':[{'Type':'hysteria2'}],'Nodes':[{
        'Core':'hysteria2','ApiHost':'https://panel.invalid','ApiKey':'fixture',
        'NodeID':1,'NodeType':'hysteria2','Hysteria2ConfigPath':str(work/'hy2config.yaml'),
    }]}))
    subprocess.run([str(binary),'check-config','-c',str(main)],cwd=work,check=True)
print('PASS: modern/legacy sing-box and generated Xray configs (connIdle 300) start; Hysteria2 DoH YAML passes native preflight.')
