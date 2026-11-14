import re,sys
src,outdir=sys.argv[1],sys.argv[2]
hdr="# Rendered by render.sh from kubeflow/trainer {} @ v2.3.0 (JobSet v0.12.0). Do not edit by hand.\n"
js,tr=[],[]
for doc in re.split(r'(?m)^---\n',open(src).read()):
    if not doc.strip(): continue
    kind=re.search(r'(?m)^kind: (\S+)',doc).group(1)
    name=re.search(r'(?m)^metadata:(?:\n(?:  .*))*?\n  name: (\S+)',doc).group(1)
    (js if kind=='Namespace' or 'jobset' in name else tr).append(doc)
open(outdir+'/01-jobset.yaml','w').write(hdr.format('overlays/manager')+'---\n'+'---\n'.join(js))
open(outdir+'/02-trainer.yaml','w').write(hdr.format('overlays/manager')+'---\n'+'---\n'.join(tr))
print('jobset',len(js),'trainer',len(tr))
