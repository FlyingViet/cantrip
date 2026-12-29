import sys, json, difflib, re, os
from whisper_normalizer.english import EnglishTextNormalizer
N=EnglishTextNormalizer()
def norm(t):
    # One written form for both sides: 7:45 / 7.45, 3.5 GB / 3.5 gigabytes, 3rd / 3, I'd / I would.
    t=t.replace('\u2019',"'"); t=re.sub(r"\b([Ii])'d\b",r'\1 would',t)
    t=re.sub(r'\ba\.m\.','am',t); t=re.sub(r'(?i)gigabytes?','GB',t)
    t=re.sub(r'(\d):(\d)',r'\1 \2',t); t=N(t)
    t=re.sub(r'(\d)(st|nd|rd|th)\b',r'\1',t); t=re.sub(r'(\d)(gb|am|pm)\b',r'\1 \2',t); t=re.sub(r'(\d)\.(\d)',r'\1 \2',t)
    return t.split()
S=json.load(open(sys.argv[1]))
def missed(ref,hyp):
    m=set(range(len(ref)))
    for b in difflib.SequenceMatcher(None,ref,hyp,autojunk=False).get_matching_blocks(): m-=set(range(b.a,b.a+b.size))
    return m
for d in sys.argv[2:]:
    asr=json.load(open(d+'/asr.json')); out={}
    for grp in ('scored','names'):
        tot=0; n=0; det=[]; dropped=0
        for f,(a,b) in asr.items():
            it=[i for i in S[grp] if f.startswith(i['id'])]
            if not it: continue
            ref=[]; spans=[]
            for s in it[0]['sentences']: w=norm(s); spans.append((len(ref),len(ref)+len(w))); ref+=w
            both=missed(ref,norm(a))&missed(ref,norm(b)); n+=len(ref); tot+=len(both)
            dropped+=sum(1 for x,y in spans if len([k for k in both if x<=k<y])*2>y-x)
            if both: det.append((f[:-4],' '.join(ref[k] for k in sorted(both)),'|',b if grp=='names' or len(b)<200 else '..',))
        print(f"{d} {grp}: {tot}/{n} wrong, dropped {dropped}"); [print('   ',*x) for x in det]
        out[grp]=[tot,n,dropped]
    json.dump(out,open(d+'/score.json','w'))
