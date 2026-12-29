# asr.py out_dir... : two recognizers write down every WAV. Run with python -I.
import sys, os, glob, json
HUB=os.path.expanduser('~/.cache/huggingface/hub/')
from faster_whisper import WhisperModel
import mlx_whisper
fw=WhisperModel(glob.glob(HUB+'models--Systran--faster-whisper-base/snapshots/*')[0],device='cpu',compute_type='int8',cpu_threads=4)
small=glob.glob(HUB+'models--mlx-community--whisper-small-mlx/snapshots/*')[0]
for d in sys.argv[1:]:
    p=os.path.join(d,'asr.json'); res={}
    for w in sorted(glob.glob(d+'/*-r'+os.environ.get('R','1')+'.wav')):
        a=' '.join(s.text.strip() for s in fw.transcribe(w,language='en',beam_size=5)[0])
        b=mlx_whisper.transcribe(w,path_or_hf_repo=small,language='en')['text'].strip()
        res[os.path.basename(w)]=[a,b]
    json.dump(res,open(p,'w'),indent=1); print(d,len(res))
