import AppKit
import CoreText

/// Offscreen, invented content. All rectangles are in top-left image pixels.
/// Target rectangles never enter the prompt or the image.
enum VisionScenes {
    struct Case {
        let name:String
        let image:CGImage
        let goal:String
        let target:CGRect
    }
    private enum Failure:Error { case bitmap }
    static func make(variant:Int) throws -> [Case] {
        let alternate=variant % 2 != 0
        return try [Canvas().cinema(alternate),Canvas().results(alternate),Canvas().chat(alternate)]
    }

    private struct Canvas {
        let c:CGContext
        init() throws {
            guard let renderer=CGContext(data:nil,width:1024,height:640,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
            else {throw Failure.bitmap}
            c=renderer
        }
        func scene(_ name:String,_ goal:String,_ target:CGRect) throws -> Case {
            guard let image=c.makeImage() else {throw Failure.bitmap}
            return Case(name:name,image:image,goal:goal,target:target)
        }
        func color(_ hex:Int,_ alpha:CGFloat=1)->NSColor {
            NSColor(srgbRed:CGFloat(hex>>16)/255,green:CGFloat((hex>>8)&255)/255,blue:CGFloat(hex&255)/255,alpha:alpha)
        }
        func p(_ x:CGFloat,_ y:CGFloat)->CGPoint {CGPoint(x:x,y:640-y)}
        func box(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ h:CGFloat,_ rgb:Int,_ r:CGFloat=0,_ alpha:CGFloat=1) {
            c.setFillColor(color(rgb,alpha).cgColor)
            c.addPath(CGPath(roundedRect:CGRect(x:x,y:640-y-h,width:w,height:h),cornerWidth:r,cornerHeight:r,transform:nil))
            c.fillPath()
        }
        func text(_ str:String,_ x:CGFloat,_ y:CGFloat,_ size:CGFloat,_ rgb:Int,_ bold:Bool=false) {
            let attrs:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:size,weight:bold ? .semibold:.regular),.foregroundColor:color(rgb)]
            c.textPosition=p(x,y+size)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string:str,attributes:attrs)),c)
        }
        func line(_ points:[CGPoint],_ rgb:Int,_ weight:CGFloat=2) {
            c.setLineCap(.round);c.setLineJoin(.round);c.setLineWidth(weight)
            c.setStrokeColor(color(rgb).cgColor);c.addLines(between:points);c.strokePath()
        }
        func triangle(_ x:CGFloat,_ y:CGFloat,_ rgb:Int,_ size:CGFloat=6) {
            c.setFillColor(color(rgb).cgColor)
            c.addLines(between:[p(x-size*0.65,y-size),p(x+size,y),p(x-size*0.65,y+size)])
            c.closePath();c.fillPath()
        }
        func lights() {
            for (n,rgb) in [0xff6058,0xffbf38,0x35c955].enumerated() {box(16+CGFloat(n)*19,22,12,12,rgb,6)}
        }
        func glass(_ x:CGFloat,_ y:CGFloat,_ rgb:Int) {
            c.setStrokeColor(color(rgb).cgColor);c.setLineWidth(2)
            c.strokeEllipse(in:CGRect(x:x-8,y:640-y-5,width:13,height:13))
            line([p(x+3,y+3),p(x+8,y+8)],rgb)
        }
        func art(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ h:CGFloat,_ tone:Int) {
            let palette=[(0x395e73,0xfacb85,0x23455b),(0x674762,0xffb391,0x392e49),
                         (0x507f7d,0xede3b3,0x245158),(0x785349,0xefc283,0x3c3642)][tone%4]
            box(x,y,w,h,palette.0)
            let d=min(w,h)*0.38
            box(x+w*0.67-d/2,y+h*0.37-d/2,d,d,palette.1,d/2)
            for band in 0...2 {
                c.setFillColor(color(palette.2,0.48+CGFloat(band)*0.25).cgColor)
                c.move(to:p(x,y+h))
                for n in 0...18 {
                    let phase=CGFloat(n+3*band+tone)
                    let slope=sin(phase*0.61)*0.085+cos(phase*1.21)*0.04
                    c.addLine(to:p(x+w*CGFloat(n)/18,y+h*(0.47+CGFloat(band)*0.14+slope)))
                }
                c.addLine(to:p(x+w,y+h));c.closePath();c.fillPath()
            }
        }
        func cinema(_ b:Bool) throws -> Case {
            art(0,0,1024,384,b ? 1:0)
            box(0,0,1024,384,0x0d1220,0,0.18)
            box(0,0,1024,57,0x0c1728,0,0.43)
            lights();text("映海放映厅",93,15,19,0xffffff,true)
            let sx:CGFloat=b ? 548:298, w:CGFloat=b ? 300:364
            let target=CGRect(x:sx,y:10,width:w-46,height:37)
            box(sx,10,w,37,0xffffff,19,0.20)
            text(b ? "风吹过南岸":"无人小站",sx+18,18,15,0xe3e8ed)
            box(sx+w-44,10,44,37,0x5ddacc,18)
            glass(sx+w-22,28,0x163e45)
            let tags:[String]=b ? ["推荐","电影","追剧","热搜榜"]:["热搜榜","历史","下载"]
            for (n,t) in tags.enumerated() {text(t,(b ? 224:703)+CGFloat(n)*68,19,14,0xe4e8f2)}
            text("个人中心",934,19,14,0xe4e8f2)
            text("本周首映    ·    口碑佳作",48,121,15,0xb6f5e4,true)
            text(b ? "低空的云朵":"等潮水回家",46,157,42,0xffffff,true)
            text("一趟失而复得的远行，一段陌生的相遇",49,225,16,0xe2e7f2)
            box(48,278,126,40,0x65e6c7,20);triangle(71,298,0x11353d)
            text("立即播放",87,287,16,0x11353d,true)
            box(188,278,93,40,0xffffff,20,0.2);text("＋ 追剧",207,287,16,0xffffff,true)
            for n in 0...5 {box(849+CGFloat(n)*18,350,8,8,0xffffff,4,n==(b ? 4:1) ? 1:0.33)}
            box(0,384,1024,256,0x131d2b)
            text("正在热播",32,406,22,0xffffff,true);text("换一批   ↻",901,410,15,0xacbbd4)
            for (n,title) in ["前往远方","回到零点","十二场雨","星河旅店"].enumerated() {
                let x=CGFloat(32+n*244)
                art(x,454,228,125,n+(b ? 1:0));text(title,x,590,17,0xe4e9f0,true)
            }
            return try scene("search", "帮我单击一下影视搜索框的文字输入区，不要点搜索按钮，也不用打字。",target)
        }
        func results(_ b:Bool) throws -> Case {
            let ink=0x182235,muted=0x677388,accent=0x10785f
            let side:CGFloat=b ? 0:176
            box(0,0,1024,640,0xffffff)
            box(0,0,1024,60,0xf0f4f7);lights();text("回声唱片",93,15,19,ink,true)
            box(307,12,362,36,0xffffff,18);glass(329,30,muted);text("南岛来信",351,19,16,ink)
            text("最近播放        我的主页",814,20,14,muted)
            if !b {
                box(0,60,side,580,0xf0f4f7)
                for (i,t) in ["发现音乐","每日推荐","收藏夹","本地歌曲","收听历史","下载管理"].enumerated(){
                    text(t,32,97+CGFloat(i)*48,16,muted)
                }
            }
            text("“南岛来信”的搜索结果",side+28,85,24,ink,true)
            text("单曲",side+31,140,17,accent,true)
            box(side+31,172,34,3,accent,2)
            text("专辑          歌单          视频          歌手",side+110,142,15,muted)
            box(864,125,126,37,accent,19);triangle(886,144,0xffffff)
            text("播放全部",902,133,15,0xffffff,true)
            let firstY:CGFloat=b ? 289:219
            if b {
                box(28,188,960,57,0xf1f5fa,8)
                text("相关专辑      南岛来信 · 制作手记",46,204,16,ink,true)
                text("查看专辑   ›",864,206,14,muted)
            }
            let bx:CGFloat=b ? 106:879
            let target=CGRect(x:bx-18,y:firstY+17,width:36,height:36)
            let tx:CGFloat=b ? 164:248
            text("序号",side+28,firstY-29,13,muted);text("作品名称",tx,firstY-29,13,muted)
            text("歌手",620,firstY-29,13,muted);text("时长",933,firstY-29,13,muted)
            for i in 0..<(b ? 4:5) {
                let y=firstY+CGFloat(i)*68
                box(side+24,y,968-side,1,0xe4e8ee)
                text("0\(i+1)",side+33,y+23,15,muted)
                art(tx,y+13,44,44,i)
                text(["南岛来信","南岛来信（海边现场）","南岛来信（伴奏）","来自南岛的信","冬日岛屿"][i],tx+57,y+22,16,ink,true)
                text(["季小秋","季小秋","棉花乐团","夏十月","夏十月"][i],620,y+23,15,muted)
                box(bx-18,y+17,36,36,0xdcf2ea,18);triangle(bx,y+35,accent,8)
                text("0\(i%3+3):2\(i)",933,y+23,14,muted)
            }
            box(0,579,1024,61,0xe8eff3);art(26,588,42,42,2)
            text("上次收听   春日漫步",83,599,14,ink);box(494,590,40,40,accent,20);triangle(514,610,0xffffff,8)
            box(761,610,178,4,0xd1d9df,2);box(761,610,102,4,accent,2)
            return try scene("play", "只单击第一条单曲搜索结果对应的播放图标，不要播放全部。",target)
        }
        func chat(_ b:Bool) throws -> Case {
            let ink=0x1f293b,muted=0x758093,side:CGFloat=b ? 336:276
            box(0,0,1024,640,0xf4f6f9);box(0,0,side,640,0xffffff);lights()
            text("会话",94,16,19,ink,true);text("＋",side-44,13,22,muted)
            box(15,61,side-30,37,0xeff2f6,8);glass(36,79,muted);text("搜索联系人或群聊",55,69,15,muted)
            let people=b ? ["小杨","小林（项目群）","小琳","林晓","小林","小林姐","小林同学"]:
                ["小杨","小林同学","小琳","林晓","小林（项目群）","小林姐","小林"]
            let previews=["下午一起核对草图","收到，辛苦啦","我已经出门了","文件发你了","下周见","谢谢","周三再继续"]
            let index=b ? 4:6
            let target=CGRect(x:0,y:111+index*73,width:Int(side),height:73)
            for (n,name) in people.enumerated() {
                let y=CGFloat(111+n*73)
                if n==0 {box(6,y,side-12,72,0xdceafa,10)}
                box(18,y+14,44,44,[0x688acf,0x4b977f,0xae7398,0x847bba,0xca8a52,0x7592ad,0x54919b][n],13)
                text(String(name.prefix(2).last!),31,y+22,18,0xffffff,true)
                text(name,76,y+12,16,ink,true);text(previews[n],76,y+38,13,muted)
                text("1\(7-n):35",side-54,y+16,12,muted)
            }
            box(side,0,1,640,0xe3e8ee);text("小杨",side+27,21,19,ink,true)
            text("···",955,14,27,muted,true);box(side+1,66,1024-side,1,0xdfe4eb)
            let mid=(1024+side)/2
            text("今天  17:35",mid-40,96,13,muted)
            box(side+27,145,39,39,0x688acf,12);text("杨",side+38,154,16,0xffffff)
            box(side+79,145,191,44,0xffffff,12);text("下午一起核对草图？",side+94,156,16,ink)
            box(739,224,185,44,0xc9e6ff,12);text("我把草图给小林了",754,235,16,ink)
            box(938,224,39,39,0x3c8489,12);text("我",949,233,16,0xffffff)
            box(side+1,464,1024-side,176,0xffffff);box(side+1,464,1024-side,1,0xdfe4eb)
            text("表情      图片      文件",side+24,480,14,muted)
            text("输入消息…",side+25,523,16,0x9aa6b6);box(900,584,91,36,0xd9dfe8,8);text("发送",930,591,15,muted)
            return try scene("contact", "只单击名字恰好是「小林」的联系人，打开这个人的对话，别发消息。",target)
        }
    }
}
