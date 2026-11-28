import sqlite3, sys, datetime
db = sqlite3.connect(sys.argv[1])
base = datetime.datetime(2026,10,20,14,0,tzinfo=datetime.timezone(datetime.timedelta(hours=9))).timestamp()
gold = [(0,30),(30,45),(45,60),(60,85),(85,100),(100,120)]
acts = [((s-base)/60,(e-base)/60,t,len(sm)) for s,e,t,sm in db.execute("select start_time,end_time,title,summary from activity where origin like 'agent:%' order by start_time")]
def iou(a,b):
    inter=max(0,min(a[1],b[1])-max(a[0],b[0])); uni=max(a[1],b[1])-min(a[0],b[0]); return inter/uni if uni>0 else 0
matched=sum(1 for g in gold if acts and max(iou(g,a) for a in acts)>=0.5)
covered=sum(max(0,min(a[1],120)-max(a[0],0)) for a in acts)
print(f"activities={len(acts)} matched_gold={matched}/6 avg_min={sum(a[1]-a[0] for a in acts)/max(1,len(acts)):.0f} coverage_min={covered:.0f}")
for a in acts: print(f"  {a[0]:5.0f}–{a[1]:5.0f}  {a[2][:60]}  ({a[3]} chars)")
r = db.execute("select count(*), sum(steps), sum(input_tokens), sum(output_tokens), group_concat(status) from agent_run").fetchone()
print(f"runs={r[0]} steps={r[1]} tokens_in={r[2]} out={r[3]} statuses={r[4]}")
