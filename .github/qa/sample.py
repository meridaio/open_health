# A made-up 30-day summary for looking at screens. No real data.
import json,math,random,sys,time,datetime as dt
random.seed(4)
now=dt.datetime.now(); today=now.date(); off=now.astimezone().utcoffset().total_seconds()
D=lambda k:(today-dt.timedelta(days=k))
G=lambda s: "S" if s>=95 else "A" if s>=85 else "B" if s>=75 else "C"
def U(d,h,m=0): return int(dt.datetime(d.year,d.month,d.day,h,m).timestamp())
pat=[4,2,2,1,1,1,2,2,3,2,2,2,1,1,2,2,3,3,4,2,2,2,2,3,3,2]
def night(k):
    d=D(k); s=U(D(k+1),23,random.randint(0,40)); st=[]
    while len(st)<88: st+= [x for x in pat for _ in range(random.choice([1,1,2]))]
    st=st[:88]; e=s+88*300; full=[x for x in st for _ in range(10)]
    pc=lambda c: round(100*st.count(c)/88,1)
    ts=lambda f,n:[[s+i*(88*300)/n, f(i/n)] for i in range(n+1)]
    comps={"duration":92,"efficiency":95,"onset_latency":100,"waso":81,"awakenings":88,"architecture":74,"physiology":83}
    sc=random.randint(76,93) if k else 88
    f=lambda u: dt.datetime.fromtimestamp(u).strftime("%H:%M")
    return dict(date=str(D(k+1))[5:],ymd=str(D(k+1)),wake_ymd=str(d),start=f(s),end=f(e),start_unix=s,end_unix=e,in_bed_h=7.3,
      hrv_ms=round(48+6*math.sin(k/3)),rhr=round(51+2*math.cos(k/2)),skin_temp=35.1+.2*math.sin(k),spo2_mean=97+.6*math.sin(k*2),
      deep_pct=pc(1),light_pct=pc(2),rem_pct=pc(3),wake_pct=pc(4),efficiency=91,stages=full,stages_full=full,stages_5min=st,stages_t0_unix=s,
      staging_source="open_sleep",staging_complete=True,staging_confidence_pct=74,staging_coverage_pct=100,breath_rate=14.2,
      metrics=dict(asleep_min=400),
      series=dict(hr=[],hrv=[],spo2=[],temp=[],motion=[]),
      series_t=dict(hr=ts(lambda x:60-9*math.sin(x*3)+random.random()*3,200),hrv=ts(lambda x:40+15*math.sin(x*9)+random.random()*6,90),
        spo2=ts(lambda x:97+math.sin(x*20)*.7,90),temp=ts(lambda x:34.6+.8*math.sin(x*2.4),90),motion=[[s+random.random()*26000,random.randint(1,14)] for _ in range(30)]),
      sleep_score=dict(score=sc,grade=G(sc),components=[dict(key=a,score=b,grade=G(b),weight=.14) for a,b in comps.items()]))
nights=[night(k) for k in range(30)]
notes=dict(sleep="Last night's sleep score",rest="2 h 5 min of sleep debt over 14 days",recovery="HRV 48 ms, usually 50, lowest heart rate 51 bpm, usually 50",activity="About 6,900 steps yesterday, 380 active kcal, usually 430",fitness="50 bpm overnight and 240 active minutes a week, over 28 days")
def rd(k):
    v=[nights[k]["sleep_score"]["score"],91-k%5,79+(k%4)*3,72+(k*7)%20,96-(k//4)]
    if k>26: v[4]=None
    kn=[x for x in v if x is not None]; t=round(sum(kn)/len(kn))
    return dict(date=str(D(k)),score=t,grade=G(t),stats=[dict(key=a,score=x,grade=x and G(x),note=x and notes[a]) for a,x in zip(notes,v)])
prof=lambda k:[max(0,(math.sin((i-26)/60*3.1)*1.6+random.random()*1.5+(4 if 70<i<74 else 0))) if 28<i<92 else 0.05 for i in range(96)]
frac=(now.hour*60+now.minute)/1440
daily={str(D(k)):dict(active_kcal=380+k*3,total_kcal=2150,steps=6900+(k*731)%4000,distance_m=5200) for k in range(30)}
debt=[dict(date=str(D(13-i)),total_sleep_min=400+20*(i%4),sleep_need_min=480,shortfall_min=30,cumulative_debt_min=125+10*(i%5),valid_days=14) for i in range(14)]
s=dict(tz=off/3600,digest="You slept 6.7 hours with a steady heart rate. HRV is close to your baseline.",
 device=dict(serial="SAMPLE0000",firmware="2.9.33",battery_pct=68,battery_recorded=str(today)[5:],days_of_data=30.2,observed_days=30,nights=30,raw_events=182344,decoded_events=171002,synced=str(today),synced_hm="07:02"),
 nights=nights,clock=dict(epochs=[],warnings=[],undated_reasons=[],undated_nights=[]),
 vitals=dict(hrv=dict(series=[n["hrv_ms"] for n in nights[13::-1]],latest=48,baseline=50,delta_pct=-4),rhr=dict(series=[n["rhr"] for n in nights[13::-1]],latest=51,baseline=50,delta_pct=2),hr=dict(latest=62,date=str(today),hm="07:01")),
 activity_profile={str(D(k)):prof(k) for k in range(30)},activity_daily=daily,activity=[],profile=dict(sex="M",age=34,height_m=1.8,weight_kg=76,ring_size=10),
 fitness=dict(vo2max=46.2),sleep_debt=dict(debt_min=125,recent_shortfall_min=20,valid=True,valid_days=14,window_days=14,state="low",need_h=8,days=debt),
 symptoms=dict(available=True,status="NO_SIGNS",trafficLight="NO_SIGNS",score=.1,decision=0,date=str(today),daysWithData=28,biomarkers=[]),
 readiness=[rd(k) for k in range(29,-1,-1)],streams=[])
json.dump(s,open(sys.argv[1],"w"))
