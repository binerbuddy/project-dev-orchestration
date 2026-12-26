"""Tests of bin/pdo_context.py: context.py <engine> <new folder>. Prints ok or FAIL for each, and ends with 1 when one failed."""
import sys,json,os,tempfile; sys.dont_write_bytecode=True; sys.path.insert(0,sys.argv[1]+"/bin")
import pdo_context as c
d=tempfile.mkdtemp(dir=sys.argv[2]); os.environ["PDO_STATE_DIR"]=d; p=d+"/s.jsonl"; bad=0
def ok(n,w,g):
    global bad; print("ok  " if w==g else "FAIL",n,"" if w==g else f"wanted {w}, got {g}"); bad|=w!=g
def b(n,t="auto",post=30000): return json.dumps({"type":"system","subtype":"compact_boundary","compactMetadata":{"trigger":t,"preTokens":n,"postTokens":post}})+"\n"
def a(n,m="m1",**k): return json.dumps({"type":"assistant","message":{"model":m,"usage":{"input_tokens":2,"cache_read_input_tokens":n-2,"output_tokens":0}},**k})+"\n"
def add(t): open(p,"a").write(t)
add(""); ok("empty",None,c.level(p,c._load()))
add(a(100000)); ok("no summary yet",("default",27),(lambda v:(v["source"],v["percent"]))(c.level(p,c._load())))
S={}
add(b(368000)); S=c.sizes(p,None); ok("one",[368000],S["sizes"]); ok("after a summary",(30000,None),c.now(p))
add(b(370000)); S=c.sizes(p,S); ok("the first new line counts",[368000,370000],S["sizes"]); S=c.sizes(p,S); ok("none twice",[368000,370000],S["sizes"])
add(b(100,"manual")); S=c.sizes(p,S); ok("one by hand doesn't count",[368000,370000],S["sizes"])
h=b(210000); add(h[:60]); S=c.sizes(p,S); ok("half a line",[368000,370000],S["sizes"]); add(h[60:]); S=c.sizes(p,S); ok("then the whole",[368000,370000,210000],S["sizes"]); ok("far apart: the smallest",210000,c.pick(S["sizes"])); ok("close: the newest",368000,c.pick([370000,366000,368000]))
add(json.dumps({"type":"user","message":{"content":'"compact_boundary" "trigger":"auto" "preTokens":5'}})+"\n"); S=c.sizes(p,S); ok("words in a message",3,len(S["sizes"]))
add(a(150000)); add(a(9000,isSidechain=True)); add('{"type":"assistant","message":{"model":"<synthetic>","usage":{"input_tokens":0}}}\n'); add("not json \"usage\" \"assistant\"\n[1]\n"); ok("the last real reply",(150000,"m1"),c.now(p))
v=c.level(p,c._load()); ok("a level",(71,False),(v["percent"],v["warn"])); open(p,"w").write(a(1000)); ok("a shorter file starts over",[],c.sizes(p,S)["sizes"]); ok("model's size",None,c.level(d+"/s.jsonl",{"sessions":{},"models":{"m1":0}}) and None)
q=d+"/big.jsonl"; open(q,"w").write(b(300000)+"x"*3_000_000+"\n"+a(5)); ok("over several parts",[300000],c.sizes(q)["sizes"])
sys.exit(bad)
