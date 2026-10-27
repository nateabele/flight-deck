import AppKit
import WebKit
import Foundation
import CryptoKit

// A standalone reference fixture, never linked into Flight Deck. Default capture creates
// zero visible windows. --gui is reserved for the dedicated screen-leased test host.
@MainActor final class ReferenceBackground: NSView {
    override var isFlipped: Bool { true }
    var dark = false
    override func draw(_ dirtyRect: NSRect) {
        (dark ? NSColor(srgbRed: 41/255, green: 41/255, blue: 41/255, alpha: 1) : NSColor(srgbRed: 246/255, green: 246/255, blue: 246/255, alpha: 1)).setFill()
        dirtyRect.fill()
    }
}
@MainActor final class ReferenceRows: NSObject, NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int { 3 }
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        tableColumn?.identifier.rawValue == "Status" ? "Ready" : ["Engine", "Renderer", "Resources"][row]
    }
}
@MainActor final class ReferenceToolbar: NSObject, NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("save"), .flexibleSpace, .init("search")] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item=NSToolbarItem(itemIdentifier:id)
        item.view = id.rawValue == "save" ? NSButton(title:"Save",target:nil,action:nil) : NSSearchField(frame:NSRect(x:0,y:0,width:160,height:24))
        item.label=id.rawValue.capitalized
        return item
    }
}
@main struct NativeReferenceGallery {
    static var types: [String] { CommandLine.arguments.contains("--sliders-only") ? ["Slider"] : ["Button","Checkbox","TextField","SearchField","SecureField","PopUpButton","SegmentedControl","Slider","Stepper","Toggle"] }
    static let sizes: [(String, NSControl.ControlSize)] = [("mini",.mini),("small",.small),("regular",.regular),("large",.large)]
    struct Failure: Error { let message: String }
    @MainActor static func main() {
        let gui = CommandLine.arguments.contains("--gui")
        let app = NSApplication.shared; app.setActivationPolicy(gui ? .regular : .prohibited)
        Task { @MainActor in
            do { try await run(gui: gui); print("CANVAS KIT REFERENCE PASS"); exit(0) }
            catch { fputs("CANVAS KIT REFERENCE FAIL: \(error)\n",stderr); exit(1) }
        }
        app.run()
    }
    @MainActor static func make(_ type: String) -> NSControl {
        switch type {
        case "Button": let b=NSButton(title:"Save",target:nil,action:nil); b.bezelStyle = .rounded; return b
        case "Checkbox": return NSButton(checkboxWithTitle:"",target:nil,action:nil)
        case "TextField": let f=NSTextField(string:"Sample"); f.bezelStyle = .roundedBezel; f.usesSingleLineMode=true; return f
        case "SearchField": return NSSearchField(string:"Sample")
        case "SecureField": return NSSecureTextField(string:"Sample")
        case "PopUpButton": let b=NSPopUpButton(frame:.zero,pullsDown:false); b.addItems(withTitles:["One","Two"]); return b
        case "SegmentedControl": let s=NSSegmentedControl(labels:["One","Two","Three"],trackingMode:.selectOne,target:nil,action:nil); s.segmentStyle = .rounded; s.selectedSegment=0; return s
        case "Slider": let s=NSSlider(value:0.5,minValue:0,maxValue:1,target:nil,action:nil);s.frame.size.width=160;return s
        case "Stepper": let s=NSStepper();s.minValue=0;s.maxValue=1;s.increment=0.1;s.doubleValue=0.5;return s
        default: return NSSwitch()
        }
    }
    @MainActor static func png(_ view:NSView, scale:Int, to url:URL) throws {
        let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(view.bounds.width)*scale,pixelsHigh:Int(view.bounds.height)*scale,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        rep.size=view.bounds.size;view.cacheDisplay(in:view.bounds,to:rep)
        let srgb=rep.converting(to:.sRGB,renderingIntent:.default) ?? rep
        try srgb.representation(using:.png,properties:[:])!.write(to:url)
    }
    @MainActor static func snapshot(_ web:WKWebView,_ config:WKSnapshotConfiguration) async throws -> NSImage {
        try await withCheckedThrowingContinuation { continuation in
            var finished=false
            DispatchQueue.main.asyncAfter(deadline:.now()+5) {
                if !finished {finished=true;continuation.resume(throwing:Failure(message:"offscreen WebKit snapshot timeout"))}
            }
            web.takeSnapshot(with:config) { image,error in
                guard !finished else {return};finished=true
                if let image {continuation.resume(returning:image)} else {continuation.resume(throwing:error ?? Failure(message:"empty snapshot"))}
            }
        }
    }
    @MainActor static func run(gui:Bool) async throws {
        let started=Date()
        let cwd=URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
        let osMajor=ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        let raster = !CommandLine.arguments.contains("--geometry-only")
        let slidersOnly=CommandLine.arguments.contains("--sliders-only")
        let out=cwd.appendingPathComponent("build/canvas-kit/\(slidersOnly ? "slider" : (raster ? "evidence" : "geometry"))-mac\(osMajor)")
        try? FileManager.default.removeItem(at:out)
        try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
        let native=NSWindow(contentRect:NSRect(x:gui ? 20 : -10000,y:gui ? 20 : -10000,width:960,height:720),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        native.title="Canvas native reference";native.isReleasedWhenClosed=false
        let background=ReferenceBackground(frame:NSRect(x:0,y:0,width:960,height:720));native.contentView=background
        let wk=WKWebView(frame:NSRect(x:0,y:0,width:960,height:720),configuration:WKWebViewConfiguration())
        // Empty user-content controller: this gallery has no production native handler.
        let webWindow=NSWindow(contentRect:NSRect(x:gui ? 40 : -10000,y:gui ? 40 : -10000,width:960,height:720),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        webWindow.title="Canvas WKWebView reference";webWindow.isReleasedWhenClosed=false;webWindow.contentView=wk
        wk.loadFileURL(cwd.appendingPathComponent("build/canvas-kit/gallery/index.html"),allowingReadAccessTo:cwd.appendingPathComponent("build/canvas-kit/gallery"))
        var ready=false
        for _ in 0..<200 {
            if (try? await wk.evaluateJavaScript("typeof window.kitGallery==='object'")) as? Bool == true {ready=true;break}
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard ready else {throw Failure(message:"gallery failed to load")}
        let profile=ProcessInfo.processInfo.operatingSystemVersion.majorVersion>=26 ? "macOS-26-v2" : "macOS-15-v2"
        var rows:[[String:Any]]=[], failures:[String]=[], stateCoverage:[[String:Any]]=[], snapshotGaps:[String]=[]
        var skipWebSnapshots=false
        for appearance in ["light","dark"] {
            let appearanceValue=NSAppearance(named:appearance=="dark" ? .darkAqua : .aqua)!
            native.appearance=appearanceValue;webWindow.appearance=appearanceValue;background.dark=appearance=="dark"
            for state in slidersOnly ? ["inactive","disabled","active"] : ["inactive","active","disabled","selected","pressed","focus"] {
                for child in background.subviews {child.removeFromSuperview()}
                let active=gui && state != "inactive"
                if active { native.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true) } else {native.orderOut(nil);webWindow.orderOut(nil)}
                var reference:[[String:Any]]=[]
                for (row,type) in types.enumerated() {
                    let label=NSTextField(labelWithString:type);label.frame=NSRect(x:16,y:40+row*64,width:144,height:20);background.addSubview(label)
                    for (column,pair) in sizes.enumerated() {
                        let (sizeName,size)=pair,control=make(type)
                        // AppKit alignment insets depend on the flipped parent. Attach first;
                        // measuring before insertion produces the wrong y and stepper height.
                        background.addSubview(control)
                        control.controlSize=size;control.font=NSFont.systemFont(ofSize:NSFont.systemFontSize(for:size));control.appearance=appearanceValue;control.isEnabled=state != "disabled";control.sizeToFit()
                        if let b=control as? NSButton {b.state=state=="selected" ? .on : .off;if state=="pressed" {b.highlight(true)}}
                        if let s=control as? NSSwitch {s.state=state=="selected" ? .on : .off}
                        var rect=control.alignmentRect(forFrame:control.frame)
                        if ["TextField","SearchField","SecureField","PopUpButton","SegmentedControl"].contains(type) {rect.size.width=160}
                        if type=="Slider" {rect.size.width=156}
                        // The web Stepper includes its editable number, unlike NSStepper.
                        // Compare its spin-button height; record the width/effect difference.
                        rect.origin=NSPoint(x:160+column*196,y:16+row*64+(64-Int(rect.height))/2)
                        control.frame=control.frame(forAlignmentRect:rect)
                        if state=="focus" && type=="TextField" && sizeName=="regular" {native.makeFirstResponder(control)}
                        rect=control.alignmentRect(forFrame:control.frame)
                        reference.append(["x":Double(rect.origin.x),"y":Double(rect.origin.y),"control":type,"controlSize":sizeName,"height":Double(rect.height),"width":Double(rect.width),"fontSize":Double(control.font?.pointSize ?? 0)])
                    }
                }
                background.needsDisplay=true;background.layoutSubtreeIfNeeded();background.displayIfNeeded()
                let script="return window.kitGallery.scene(profile,appearance,state,active,slidersOnly)"
                let result=try await wk.callAsyncJavaScript(script,arguments:["profile":profile,"appearance":appearance,"state":state,"active":native.isKeyWindow,"slidersOnly":slidersOnly],in:nil,contentWorld:.page) as! String
                let web=try JSONSerialization.jsonObject(with:Data(result.utf8)) as! [[String:Any]]
                for (index,n) in reference.enumerated() {
                    let w=web[index],delta=abs((n["height"] as! Double)-(w["height"] as! Double))
                    let fontDelta=abs((n["fontSize"] as! Double)-(w["fontSize"] as! Double))
                    let widthDelta=abs((n["width"] as! Double)-(w["width"] as! Double))
                    let xDelta=abs((n["x"] as! Double)-(w["x"] as! Double)),yDelta=abs((n["y"] as! Double)-(w["y"] as! Double))
                    let widthExcluded=n["control"] as! String == "Stepper"
                    rows.append(["appearance":appearance,"state":state,"native":n,"web":w,"heightDelta":delta,"fontDelta":fontDelta,"widthDelta":widthDelta,"xDelta":xDelta,"yDelta":yDelta,"widthExcluded":widthExcluded])
                    if !widthExcluded && (widthDelta>1 || xDelta>1 || yDelta>1) {failures.append("\(appearance)/\(state)/\(n["control"]!)/\(n["controlSize"]!) width/x/y gap=\(widthDelta)/\(xDelta)/\(yDelta)")}
                    if delta>1 || fontDelta>0.1 {failures.append("\(appearance)/\(state)/\(n["control"]!)/\(n["controlSize"]!) heightΔ=\(delta) fontΔ=\(fontDelta)")}
                }
                stateCoverage.append(["appearance":appearance,"state":state,"nativeWindowActive":native.isKeyWindow,"guiRequested":gui,"nativePressedSimulated":state=="pressed","cssFocusSimulated":state=="focus"])
                for scale in raster ? [1,2] : [] {
                    let name="\(appearance)-\(state)-\(scale)x"
                    try png(background,scale:scale,to:out.appendingPathComponent("native-\(name).png"))
                    let config=WKSnapshotConfiguration();config.rect=wk.bounds;config.afterScreenUpdates=false;config.snapshotWidth=NSNumber(value:960*scale)
                    if skipWebSnapshots { continue }
                    let image:NSImage
                    do { image=try await snapshot(wk,config) }
                    catch { snapshotGaps.append("\(appearance)/\(state)/\(scale)x: \(error)"); if !gui { skipWebSnapshots=true }; continue }
                    guard let data=image.tiffRepresentation,let rep=NSBitmapImageRep(data:data) else {throw Failure(message:"WK snapshot empty")}
                    let context=CGContext(data:nil,width:960*scale,height:720*scale,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
                    context.draw(rep.cgImage!,in:CGRect(x:0,y:0,width:960*scale,height:720*scale))
                    try NSBitmapImageRep(cgImage:context.makeImage()!).representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent("webkit-\(name).png"))
                }
            }
        }
        let sliderInteractionJSON=try await wk.callAsyncJavaScript("return window.kitGallery.sliderInteraction()",arguments:[:],in:nil,contentWorld:.page) as! String
        let sliderInteraction=try JSONSerialization.jsonObject(with:Data(sliderInteractionJSON.utf8)) as! [[String:Any]]
        if sliderInteraction.count != 4 || !sliderInteraction.allSatisfy({($0["value"] as? Double)==0.8 && ($0["ratio"] as? Double)==0.8}) {failures.append("WK local slider value/paint did not survive patch")}
        let titleJSON=try await wk.callAsyncJavaScript("return window.kitGallery.buttonTitles(profile)",arguments:["profile":profile],in:nil,contentWorld:.page) as! String
        let titleWeb=try JSONSerialization.jsonObject(with:Data(titleJSON.utf8)) as! [[String:Any]]
        var buttonTitleSamples:[[String:Any]]=[]
        for sample in titleWeb {
            let title=sample["title"] as! String,sizeName=sample["controlSize"] as! String
            let button=NSButton(title:title,target:nil,action:nil);button.bezelStyle = .rounded
            button.controlSize=sizes.first {$0.0==sizeName}!.1;button.font=NSFont.systemFont(ofSize:NSFont.systemFontSize(for:button.controlSize));button.sizeToFit()
            let nativeWidth=button.alignmentRect(forFrame:button.frame).width
            let delta=abs(nativeWidth-(sample["width"] as! Double))
            buttonTitleSamples.append(["title":title,"controlSize":sizeName,"nativeWidth":Double(nativeWidth),"webWidth":sample["width"]!,"widthDelta":delta])
            if delta>1 {failures.append("Button/\(title)/\(sizeName) widthΔ=\(delta)")}
        }
        if raster && !slidersOnly {
        let dataSource=ReferenceRows(), toolbarDelegate=ReferenceToolbar()
        let toolbar=NSToolbar(identifier:"CanvasReferenceToolbar");toolbar.delegate=toolbarDelegate;native.toolbar=toolbar
        for appearance in ["light","dark"] {
            native.appearance=NSAppearance(named:appearance=="dark" ? .darkAqua : .aqua)
            for child in background.subviews {child.removeFromSuperview()}
            background.dark=appearance=="dark"
            let sidebar=NSVisualEffectView(frame:NSRect(x:12,y:12,width:180,height:600));sidebar.material = .sidebar;sidebar.blendingMode = .withinWindow;sidebar.state = gui ? .active : .inactive;background.addSubview(sidebar)
            func table(_ names:[String],frame:NSRect) -> NSScrollView {
                let t=NSTableView(frame:NSRect(origin:.zero,size:frame.size));t.dataSource=dataSource
                for name in names {let column=NSTableColumn(identifier:.init(name));column.title=name;column.width=frame.width/CGFloat(names.count)-8;t.addTableColumn(column)}
                t.usesAlternatingRowBackgroundColors=names.count>1;t.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
                if names.count==1 {t.headerView=nil}
                let scroll=NSScrollView(frame:frame);scroll.documentView=t;scroll.hasVerticalScroller=true;return scroll
            }
            sidebar.addSubview(table(["Name"],frame:NSRect(x:0,y:0,width:180,height:180)))
            background.addSubview(table(["Name","Status"],frame:NSRect(x:220,y:20,width:500,height:140)))
            let editor=NSTextView(frame:NSRect(x:0,y:0,width:500,height:90));editor.string="Native text editor: private draft";editor.font=NSFont.systemFont(ofSize:13)
            let scroll=NSScrollView(frame:NSRect(x:220,y:180,width:500,height:90));scroll.documentView=editor;background.addSubview(scroll)
            let progress=NSProgressIndicator(frame:NSRect(x:220,y:294,width:240,height:8));progress.isIndeterminate=false;progress.minValue=0;progress.maxValue=1;progress.doubleValue=0.5;background.addSubview(progress)
            let radio=NSButton(radioButtonWithTitle:"One",target:nil,action:nil);radio.frame=NSRect(x:220,y:330,width:100,height:24);radio.state = .on;background.addSubview(radio)
            let box=NSBox(frame:NSRect(x:220,y:380,width:500,height:120));box.title="GroupBox";background.addSubview(box)
            let label=NSTextField(labelWithString:"Sheet and popover references are captured separately.");label.frame=NSRect(x:220,y:540,width:500,height:24);background.addSubview(label)
            if gui {native.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)}
            background.needsDisplay=true;background.displayIfNeeded()
            try png(background,scale:2,to:out.appendingPathComponent("native-composites-\(appearance)-2x.png"))
            if let chrome=background.superview {try png(chrome,scale:2,to:out.appendingPathComponent("native-window-toolbar-\(appearance)-2x.png"))}
            let sheet=NSPanel(contentRect:NSRect(x:-10000,y:-10000,width:320,height:130),styleMask:[.titled],backing:.buffered,defer:false);sheet.isReleasedWhenClosed=false;sheet.appearance=native.appearance
            let sheetLabel=NSTextField(labelWithString:"Review changes");sheetLabel.frame=NSRect(x:20,y:70,width:280,height:20);sheet.contentView!.addSubview(sheetLabel)
            let done=NSButton(title:"Done",target:nil,action:nil);done.frame=NSRect(x:220,y:20,width:80,height:28);sheet.contentView!.addSubview(done)
            if gui {native.beginSheet(sheet,completionHandler:{_ in})}
            try png(sheet.contentView!,scale:2,to:out.appendingPathComponent("native-sheet-\(appearance)-2x.png"))
            if gui {native.endSheet(sheet)};sheet.orderOut(nil)
            let popover=NSPopover();popover.behavior = .transient;popover.contentViewController=NSViewController();popover.contentViewController!.view=ReferenceBackground(frame:NSRect(x:0,y:0,width:240,height:100));(popover.contentViewController!.view as! ReferenceBackground).dark=background.dark
            let detail=NSTextField(labelWithString:"Local information");detail.frame=NSRect(x:20,y:40,width:200,height:20);popover.contentViewController!.view.addSubview(detail)
            if gui {popover.show(relativeTo:radio.bounds,of:radio,preferredEdge:.maxX)}
            try png(popover.contentViewController!.view,scale:2,to:out.appendingPathComponent("native-popover-content-\(appearance)-2x.png"));popover.close()
        }
        withExtendedLifetime(dataSource) {};withExtendedLifetime(toolbarDelegate) {}
        if gui { webWindow.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true) }
        _=try await wk.evaluateJavaScript("window.kitGallery.full(); 'ready'")
        let fullConfig=WKSnapshotConfiguration();fullConfig.afterScreenUpdates=false
        if !skipWebSnapshots, let full=try? await snapshot(wk,fullConfig) {
            try NSBitmapImageRep(data:full.tiffRepresentation!)!.representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent("full-gallery.png"))
        }
        }
        native.orderOut(nil);webWindow.orderOut(nil)
        let visible=NSApp.windows.filter(\.isVisible).count
        guard visible==0 else {throw Failure(message:"fixture left visible windows")}
        let cssBytes=try Data(contentsOf:cwd.appendingPathComponent("build/canvas-kit/gallery/kit.css"))
        let cssHash=SHA256.hash(data:cssBytes).map {String(format:"%02x",$0)}.joined()
        let report:[String:Any]=["durationSeconds":Date().timeIntervalSince(started),"galleryCSSHash":cssHash,"os":ProcessInfo.processInfo.operatingSystemVersionString,"profile":profile,"rasterRequested":raster,"slidersOnly":slidersOnly,"sliderInteraction":sliderInteraction,"rows":rows,"buttonTitleSamples":buttonTitleSamples,"snapshotGaps":snapshotGaps,"failures":failures,"stateCoverage":stateCoverage,"visibleWindowsAfter":NSApp.windows.filter(\.isVisible).count,"method":"alignment height/width/x/y ±1 logical px (Stepper width excluded); font ±0.1 pt; opaque matched #f6f6f6/#292929, sRGB PNG, 1x/2x. Visual images retained separately; no universal fidelity percentage.","gaps":["Stepper is an editable browser spinbox, not an isolated NSStepper", "Checkbox reference excludes title; width is not a label-width comparison", "CSS synthetic focus/pressed are reference states, not native responder equivalence", "Toolbar/sidebar/sheet/popover are contained previews; no native window-server material or Liquid Glass", "macOS14 unmeasured; explicit baseline profile is macOS15"]]
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:out.appendingPathComponent("measurements.json"))
        print("Reference rows=\(rows.count) geometryFailures=\(failures.count) gui=\(gui) windowsAfter=\(visible)")
        guard failures.isEmpty else {throw Failure(message:failures.prefix(12).joined(separator:"\n"))}
    }
}
