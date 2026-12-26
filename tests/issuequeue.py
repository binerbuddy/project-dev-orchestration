"""Does `pdo issue change` warn about every issue on which the queue would start work because of the change? issuequeue.py <engine> <new folder> [cases] [seed].
Random issues and changes in a closed trial. The queue's own inherit_priority is the measure, so a change of bin/queue shows up here. Prints ok or FAIL."""
import json, os, subprocess, sys, tempfile, uuid
sys.dont_write_bytecode = True
ENG = os.path.realpath(sys.argv[1]); BIN = ENG + "/bin"; W = "acme/widget"; Q = lambda: str(uuid.uuid4())
if "INNER" not in os.environ:
    bad = 0
    for mode in ("board", "label"):
        d = tempfile.mkdtemp(dir=sys.argv[2]); r = subprocess.run([sys.executable, "-B", ENG + "/tests/issue-trial", d], capture_output=True, text=True, check=True)
        env = dict(l.split("=", 1) for l in subprocess.run(["bash", "-c", r.stdout + "\nenv -0"], capture_output=True, text=True, check=True).stdout.split("\0") if "=" in l)
        p = subprocess.run([sys.executable, "-B", __file__, *sys.argv[1:]], env={**env, "INNER": mode, "D": d, "HUB": d + "/fleet/answers/trial-issues.json", "N": sys.argv[3] if len(sys.argv) > 3 else "400", "SEED": sys.argv[4] if len(sys.argv) > 4 else "7"}, capture_output=True, text=True)
        try: st = json.loads(p.stdout.splitlines()[0])
        except (ValueError, IndexError): st = {"crash": p.stderr[-600:]}
        good = p.returncode == 0 and st.get("cases", 0) > 0 and st.get("really starts", 0) > 0 and not st.get("MISSED") and st.get("asked, nothing starts", 0) <= st["cases"] / 50
        print("ok  " if good else "FAIL", f"{mode}: every start that a change brings is named", "" if good else p.stdout[-3000:] + json.dumps(st)); bad |= not good
    sys.exit(bad)
sys.path.insert(0,BIN); import random, collections, io, contextlib, pdo_issue as I, pdo_issue_write as WR, pdo_config
from pdo_card import Stop, mod
mode,D,HUB=os.environ["INNER"],os.environ["D"],os.environ["HUB"]; cfg=pdo_config.cached_load("acme")
if mode=="label": cfg.update(project_number=None,queue_label="queue:work")
q=mod("queue"); base=json.load(open(HUB)); P=cfg["p_labels"]; CWT=cfg["cwt_status"]
def startable(h,floor):
    iss=h["repos"][W]["issues"]; rows=[]; op={n for n,x in iss.items() if x.get("state","OPEN")=="OPEN"}; tg=collections.defaultdict(list)
    for n in op:
        for b in iss[n].get("blocked_by",[]):
            b=b.split("#")[1]
            if b in op: tg[("widget",int(b))].append(("widget",int(n)))
    for n in sorted(op):
        x=iss[n]; st=x.get("board") if mode=="board" else None; bl=[b for b in x.get("blocked_by",[]) if b.split("#")[1] in op]
        r={"assignees":[],"labels":[{"name":l} for l in x["labels"]],"type":None,"issue_dependencies_summary":{"blocked_by":len(bl)}}
        rows.append({"ref":n,"repo":"widget","number":int(n),"excluded":q.exclusions(cfg,r,"widget",st,False,False,bl),"p_level":next((P.index(l)+1 for l in x["labels"] if l in P),5),"cwt":st==CWT,"blocking":1,"unblocks":[]})
    q.blocking_targets=lambda org,rows: dict(tg); q.inherit_priority("acme",rows)
    return {r["ref"] for r in rows if not r["excluded"] and (r["cwt"] or r["p_level"]<=3) and r["p_level"]<=floor}
R=random.Random(int(os.environ.get("SEED","7"))); ids=[str(n) for n in range(30,35)]; miss=[]; extra=[]; stat=collections.Counter(); wrote=0
def mk(i):
    x={"title":"t"+i,"body":"b","labels":R.sample(P,1) if R.random()<.8 else [],"blocked_by":[f"{W}#{j}" for j in ids if j<i and R.random()<.35],"state":"CLOSED" if R.random()<.08 else "OPEN"}
    for l,pr in (("on-hold",.15),("needs-triage",.15),("queue:work",.5 if mode=="label" else 0),("managed-by:lead-a",.04)):
        if R.random()<pr: x["labels"].append(l)
    if mode=="board": x["board"]=R.choice(["Backlog"]*5+[CWT]*2+["In Progress","Done"])
    return x
for case in range(int(os.environ["N"])):
    h=json.loads(json.dumps(base)); h["repos"][W]["issues"]={i:mk(i) for i in ids}; h["writes"]=[]; json.dump(h,open(HUB,"w"))
    floor=R.choice([5,5,4,3,2]); ff=D+"/state/acme-floor"; open(ff,"w").write(f"P{floor}" if floor<5 else "none")
    i=R.choice(ids); x=h["repos"][W]["issues"][i]; k=R.randrange(6); s={}
    if k in (0,1): s["priority"]=R.choice(["P1","P2","P3","P4",None])
    elif k==2 and x["labels"]: s["remove_labels"]=[l for l in x["labels"] if l not in P][:1]
    elif k==3: s["add_labels"]=[R.choice(["small-win","on-hold"]+(["queue:work"] if mode=="label" else []))]
    elif k==4: s["blocked_by"]=[f"{W}#{j}" for j in ids if j<i and R.random()<.4]
    else: s.update({"state":"closed","reason":"completed","comment":"c"} if x["state"]=="OPEN" else {"state":"open"})
    if s.get("remove_labels")==[] or not s or s.get("priority") and x["state"]=="CLOSED": continue
    before=startable(h,floor)
    def go(conf):
        rev=I.revision(I.ask(W,I.SHOW_Q,n=int(i),b=False)["issue"])
        return WR.change(f"{W}#{i}",rev,"private",Q(),json.dumps({**s,"confirm":conf}))
    needs=[]
    with contextlib.redirect_stderr(io.StringIO()):
        try: go([])
        except Stop as e:
            needs=e.out.get("needs") or []
            if not needs: stat["other: "+e.why[:60]]+=1; continue
            go([n["code"] for n in needs])
    stat["cases"]+=1; new=startable(json.load(open(HUB)),floor)-before; sw=" ".join(n["text"] for n in needs if n["code"].startswith("starts-work"))
    told={j for j in ids if f"widget#{j}" in sw}|({i} if "on this issue by itself" in sw else set())
    show={"floor":floor,"change":f"#{i}",**s,"issues":{j:[y["state"][0],y["labels"],[b.split('#')[1] for b in y["blocked_by"]],y.get("board")] for j,y in h["repos"][W]["issues"].items()},"queue starts":sorted(new),"told":sorted(told),"codes":[n["code"][:20] for n in needs]}
    if new: stat["really starts"]+=1
    if new-told: miss.append(show); stat["MISSED"]+=1; stat["MISSED without any code"]+=not needs
    if told-new: stat["asked, nothing starts"]+=1; stat["  of them plain label"]+=s.get("add_labels")==["small-win"]
print(json.dumps(stat)); miss.sort(key=lambda m: (len(m["codes"]), len(json.dumps(m))))
for m in miss[:6]: print(json.dumps(m))
