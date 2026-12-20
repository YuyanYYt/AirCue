"""Agent Plan multimodal test. Only synthetic fixtures, no generation or TTS."""
import base64, getpass, http.client, json, time, sys, re
from pathlib import Path

key=getpass.getpass("Ark Plan key (hidden): ")
def encoded(name):
    return base64.b64encode(Path(".build",name).read_bytes()).decode()
parts=[
    ("image",{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,"+encoded("practice.jpg")}},"给出右下角蓝色发送按钮中心相对于整图的千分制 x,y 坐标，仅输出两项整数。"),
    ("video",{"type":"video_url","video_url":{"url":"data:video/mp4;base64,"+encoded("practice.mp4"),"fps":2}},"视频中最后一帧比第一帧多了什么？只回答消息内容和是否已发送。"),
    ("audio",{"type":"input_audio","input_audio":{"data":encoded("synthetic.wav"),"format":"wav"}},"请逐字转写这段中文音频。")
]
conn=http.client.HTTPSConnection("ark.cn-beijing.volces.com",timeout=20)
for model in (["doubao-seed-2.0-mini"] if "--mini" in sys.argv else ["doubao-seed-2.0-mini","doubao-seed-2.1-lite"]):
    for kind,part,instruction in parts:
        start=time.monotonic()
        body={"model":model,"temperature":0.0,"max_tokens":128,"thinking":{"type":"disabled"},
              "messages":[{"role":"user","content":[part,{"type":"text","text":instruction}]}]}
        try:
            conn.request("POST","/api/plan/v3/chat/completions",body=json.dumps(body).encode(),
                         headers={"Authorization":"Bearer "+key,"Content-Type":"application/json"})
            res=conn.getresponse()
            obj=json.load(res)
            if res.status==200: msg=obj["choices"][0]["message"].get("content","")
            else: msg=str(obj.get("error",{}).get("code","no error code"))
            print(model,kind,res.status,round(1000*(time.monotonic()-start)),str(msg).replace(key,"[redacted]")[:110],flush=True)
            if res.status in [401,403]:sys.exit(1)
        except Exception as e:
            print(model,kind,type(e).__name__)
            conn.close()
conn.close()
