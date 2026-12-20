"""Local, silent, synthetic WAVs for comparing streaming ASR. No microphone."""
from pathlib import Path
from subprocess import run
import json, wave, struct

out=Path(".build/speech-fixtures")
out.mkdir(parents=True,exist_ok=True)
lines=[
    ("打开备忘录，然后输入明天下午三点见", "Tingting",176,1100),
    ("帮我打开我的", "Tingting",205,920),
    ("苹果音乐，然后搜索孙燕姿的绿光", "Tingting",205,1050),
    ("打开优酷视频，然后搜索", "Tingting",199,880),
    ("庆余年", "Tingting",199,1250),
    ("打开计算器，然后切换到文本编辑。", "Tingting",242,1250),
    ("点击左边的第二个按钮", "Tingting",204,1200),
    ("在搜索框输入西游记，然后按回车。", "Tingting",230,1600)
]
pcm=bytearray()
windows=[]
for i,(phrase,voice,rate,pause) in enumerate(lines):
    af=out/f"line-{i}.aiff"
    wav=out/f"line-{i}.wav"
    run(["say","-v",voice,"-r",str(rate),"-o",str(af),phrase],check=True)
    run(["afconvert",str(af),str(wav),"-f","WAVE","-d","LEI16@16000","-c","1"],check=True)
    with wave.open(str(wav),"rb") as reader:
        assert (reader.getnchannels(),reader.getsampwidth(),reader.getframerate())==(1,2,16000)
        data=reader.readframes(reader.getnframes())
    speech=[j for j,(sample,) in enumerate(struct.iter_unpack("<h",data)) if abs(sample)>=180]
    assert speech
    start=max(0,speech[0]-400)
    end=min(len(data)//2,speech[-1]+401)
    windows.append(dict(text=phrase,begin_ms=len(pcm)//32,end_ms=(len(pcm)+2*(end-start))//32))
    pcm.extend(data[start*2:end*2])
    pcm.extend(bytes(32*pause))
with wave.open(str(out/"compare.wav"),"wb") as w:
    w.setparams((1,2,16000,0,'NONE','not compressed'))
    w.writeframes(bytes(pcm))
(out/"timings.json").write_text(json.dumps(windows,ensure_ascii=False,indent=2))
print(f"{len(windows)} synthetic speech clips, {len(pcm)/32000:.2f} s, 16 kHz mono.")
