import AppKit
import Foundation

// Geometry only. Attach to the flipped reference parent before reading cell metrics;
// AppKit changes alignment insets after attachment. Never order or activate this window.
final class SliderMetricParent: NSView { override var isFlipped: Bool { true } }
@main struct SliderMetrics {
    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window=NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:220,height:160),styleMask:.borderless,backing:.buffered,defer:false)
        let parent=SliderMetricParent(frame:NSRect(x:0,y:0,width:220,height:160));window.contentView=parent
        var rows:[[String:Any]]=[]
        for (name,size) in [("mini",NSControl.ControlSize.mini),("small",.small),("regular",.regular),("large",.large)] {
            let slider=NSSlider(value:0.5,minValue:0,maxValue:1,target:nil,action:nil)
            parent.addSubview(slider);slider.controlSize=size;slider.font=NSFont.systemFont(ofSize:NSFont.systemFontSize(for:size));slider.frame.size.width=160;slider.sizeToFit()
            let cell=slider.cell as! NSSliderCell
            let knob=cell.knobRect(flipped:true),bar=cell.barRect(flipped:true)
            rows.append(["size":name,"knobWidth":knob.width,"knobHeight":knob.height,"barWidth":bar.width,"barHeight":bar.height,"knobThickness":cell.knobThickness])
        }
        precondition(NSApp.windows.allSatisfy{!$0.isVisible})
        let result:[String:Any]=["os":ProcessInfo.processInfo.operatingSystemVersionString,"visibleWindows":0,"rows":rows]
        print(String(decoding:try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]),as:UTF8.self))
    }
}
