import sys,json,time,os,re,subprocess,ctypes
import numpy as np, soundfile as sf, mlx.core as mx
S=json.load(open(sys.argv[1])); out=sys.argv[3]; os.makedirs(out,exist_ok=True)
libc=ctypes.CDLL(None)
def rus():
    b=(ctypes.c_uint64*80)(); libc.proc_pid_rusage(os.getpid(),4,ctypes.byref(b)); return b
# rusage_info_v4: uuid(2) then user,system,pkg_wk,int_wk,pageins,wired,resident,phys_footprint ... lifetime_max at 28
def foot(): return rus()[9]/1e6
def gpu():
    t=u=0
    for l in subprocess.run(['/usr/sbin/ioreg','-r','-c','AGXDeviceUserClient','-l','-w0'],capture_output=True,text=True).stdout.splitlines():
        if '"AppUsage"' in l: u=sum(int(x) for x in re.findall(r'accumulatedGPUTime"=(\d+)',l))
        elif 'IOUserClientCreator' in l:
            if f'pid {os.getpid()},' in l: t+=u
            u=0
    return t/1e9
base=foot(); peak=0
from mlx_audio.tts.utils import load_model
t=time.time(); m=load_model(sys.argv[2]); load=time.time()-t
INS="A gentle, warm female voice with a refined British accent, soft tone and crisp, clear articulation. Steady, even intonation; calm, measured delivery; no exaggerated emotion."
def speak(ss):
    global peak
    for s in ss:
        for r in m.generate_custom_voice(text=s,speaker='serena',language='english',instruct=INS,temperature=0.6,top_k=20,top_p=0.9,repetition_penalty=1.05,max_tokens=max(64,len(s)*2),stream=True,streaming_interval=0.4):
            peak=max(peak,foot()); yield np.array(r.audio).reshape(-1)
t=time.time(); cold=None
for a in speak([S['warmup']]): cold=cold or time.time()-t
g=gpu(); F=[]; W=A=0; rows=[]
for it in S['scored']+S['names']:
    t=time.time(); f=None; parts=[]
    for a in speak(it['sentences']): f=f or time.time()-t; parts.append(a)
    e=time.time()-t; x=np.concatenate(parts); sf.write(f"{out}/{it['id']}-r1.wav",x,24000); F.append(f); W+=e; A+=len(x)/24000
    rows.append(dict(id=it['id'],first_ms=f*1000,work_s=e,audio_s=len(x)/24000))
F.sort()
res=dict(engine='qwen17-stream',load_s=load,cold_first_ms=cold*1000,first_median_ms=F[len(F)//2]*1000,first_worst_ms=F[-1]*1000,speed_x=A/W,audio_s=A,peak_added_mb=peak-base,mlx_peak_mb=mx.get_peak_memory()/1e6,gpu_s_per_audio_s=(gpu()-g)/A,loadavg=os.getloadavg()[0],rows=rows)
json.dump(res,open(out+'/result.json','w'),indent=1); print({k:v for k,v in res.items() if k!='rows'})
