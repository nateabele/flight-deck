import AppKit
import Foundation

// Compare actual opaque white thumb cores on the same background at 1x. This is
// specific slider-paint evidence, not a translucent-bezel alpha mask or accuracy score.
@main struct SliderPaintMetrics {
    static func core(_ rep:NSBitmapImageRep,_ column:Int,_ row:Int)->(Int,Int) {
        var xs:[Int]=[],ys:[Int]=[]
        let centerY=48+row*64,centerX=238+column*196
        for y in (centerY-22)..<(centerY+22) {for x in (centerX-30)..<(centerX+30) {
            let c=rep.colorAt(x:x,y:y)!.usingColorSpace(.sRGB)!
            if c.redComponent>0.98 && c.greenComponent>0.98 && c.blueComponent>0.98 {xs.append(x);ys.append(y)}
        }}
        return (xs.isEmpty ? 0 : xs.max()!-xs.min()!+1,ys.isEmpty ? 0 : ys.max()!-ys.min()!+1)
    }
    static func blue(_ rep:NSBitmapImageRep,_ x:Int,_ y:Int)->Bool {
        let c=rep.colorAt(x:x,y:y)!.usingColorSpace(.sRGB)!
        return c.blueComponent>0.45 && c.blueComponent>c.redComponent*1.25 && c.blueComponent>c.greenComponent*1.05
    }
    static func main() throws {
        let directory=URL(fileURLWithPath:CommandLine.arguments[1])
        let row=CommandLine.arguments.count>2 ? Int(CommandLine.arguments[2])! : 0
        var rows:[[String:Any]]=[],failures:[String]=[]
        let native=NSBitmapImageRep(data:try Data(contentsOf:directory.appendingPathComponent("native-light-active-1x.png")))!
        let web=NSBitmapImageRep(data:try Data(contentsOf:directory.appendingPathComponent("webkit-light-active-1x.png")))!
        for (column,size) in ["mini","small","regular","large"].enumerated() {
            let n=core(native,column,row),w=core(web,column,row)
            let filled=blue(web,190+column*196,48+row*64),empty=blue(web,290+column*196,48+row*64)
            rows.append(["size":size,"nativeCoreWidth":n.0,"nativeCoreHeight":n.1,"webCoreWidth":w.0,"webCoreHeight":w.1,"webFilledLeft":filled,"webFilledRight":empty])
            if abs(n.0-w.0)>1 || abs(n.1-w.1)>1 || !filled || empty {failures.append(size)}
        }
        let result:[String:Any]=["method":"matched opaque light-active 1x, RGB>0.98 white core; blue track left/right samples at value0.5, no alpha mask","rows":rows,"failures":failures]
        print(String(decoding:try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]),as:UTF8.self))
        if !failures.isEmpty {exit(1)}
    }
}
