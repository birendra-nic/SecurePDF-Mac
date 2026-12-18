import AppKit
import PDFKit

// A worker-owned, validated snapshot transfers once to the native print job.
// It is never the PDFView's live mutable document.
struct PreparedPrint:@unchecked Sendable {
    let root:URL
    let document:PDFDocument
    let name:String
}
enum PrintPreparation {
    static func prepare(_ request:ExportRequest,name:String,cancellation:WorkCancellation,
                        progress:@escaping @Sendable(Double)->Void) throws -> PreparedPrint {
        let root=try SecureFileAccess.workspace()
        do {
            let file=root.appendingPathComponent("print-input.pdf")
            try ExportCoordinator.export(request,to:file,cancellation:cancellation,progress:progress)
            try cancellation.check()
            guard let pdf=PDFDocument(url:file),pdf.pageCount==request.pages.count,pdf.allowsPrinting else {
                throw DocumentError.preservation("This PDF cannot be prepared for printing. Check printing permissions and try an unlocked copy.")
            }
            return PreparedPrint(root:root,document:pdf,name:name)
        }catch{try? FileManager.default.removeItem(at:root);throw error}
    }
}

@MainActor final class PrintCoordinator:NSObject {
    private var continuation:CheckedContinuation<Bool,Never>?
    static func operation(_ prepared:PreparedPrint,info:NSPrintInfo?=nil,
                          scaling:PDFPrintScalingMode = .pageScaleToFit,autoRotate:Bool=true) throws -> NSPrintOperation {
        let settings=(info ?? NSPrintInfo.shared).copy() as! NSPrintInfo
        if info==nil {
            settings.jobDisposition = .spool
            settings.dictionary().removeObject(forKey:NSPrintInfo.AttributeKey.jobSavingURL)
            settings.dictionary()[NSPrintInfo.AttributeKey.allPages]=true
            settings.scalingFactor=1
        }
        let percentage=settings.scalingFactor*100
        guard percentage.isFinite,(1...1600).contains(percentage) else {throw DocumentError.preservation("Print scale must be between 1% and 1600%.")}
        let layout=PrintLayout(percentage:percentage,mode:scaling.rawValue,autoRotate:autoRotate)
        settings.scalingFactor=1
        settings.horizontalPagination = .clip;settings.verticalPagination = .clip
        settings.isHorizontallyCentered=true;settings.isVerticallyCentered=true
        // Physical-point pagination and one explicit scale transform avoid
        // PDFKit/AppKit fitting away the user's requested print percentage.
        let canvas=PrintCanvas(document:prepared.document,info:settings,layout:layout)
        let operation=NSPrintOperation(view:canvas,printInfo:settings)
        operation.jobTitle="\((prepared.name as NSString).deletingPathExtension)-printed.pdf"
        operation.showsPrintPanel=true
        operation.canSpawnSeparateThread=true
        operation.printPanel.options.formUnion([.showsCopies,.showsPageRange,.showsPaperSize,.showsOrientation,.showsPreview])
        operation.printPanel.options.remove(.showsScaling)
        operation.pdfPanel.defaultFileName="\((prepared.name as NSString).deletingPathExtension)-printed"
        operation.printPanel.addAccessoryController(PrintSummaryController(layout:layout))
        return operation
    }
    func run(_ prepared:PreparedPrint,window:NSWindow,scaling:PDFPrintScalingMode = .pageScaleToFit) async throws -> Bool {
        let operation=try Self.operation(prepared,scaling:scaling)
        return await withCheckedContinuation{c in
            continuation=c
            operation.runModal(for:window,delegate:self,didRun:#selector(completed(_:success:context:)),contextInfo:nil)
        }
    }
    @objc private func completed(_ operation:NSPrintOperation,success:Bool,context:UnsafeMutableRawPointer?) {
        continuation?.resume(returning:success);continuation=nil
    }
}

// KVO-backed native accessory settings. A draw takes one locked value snapshot;
// no main-actor UI object or mutable canvas PDF is shared with the print worker.
final class PrintLayout:NSObject {
    private let lock=NSLock()
    private var percent:Double
    private var fitting:Int
    private var rotate:Bool
    init(percentage:Double,mode:Int,autoRotate:Bool){percent=percentage;fitting=mode;rotate=autoRotate}
    @objc dynamic var percentage:Double {
        get{lock.lock();defer{lock.unlock()};return percent}
        set{guard newValue.isFinite,(1...1600).contains(newValue) else{return};lock.lock();percent=newValue;lock.unlock()}
    }
    @objc dynamic var mode:Int {
        get{lock.lock();defer{lock.unlock()};return fitting}
        set{guard (0...2).contains(newValue) else{return};lock.lock();fitting=newValue;lock.unlock()}
    }
    @objc dynamic var autoRotate:Bool {
        get{lock.lock();defer{lock.unlock()};return rotate}
        set{lock.lock();rotate=newValue;lock.unlock()}
    }
    func snapshot()->(percentage:Double,mode:Int,autoRotate:Bool){lock.lock();defer{lock.unlock()};return(percent,fitting,rotate)}
}

// Native vector drawing: only the requested page is drawn, including PDFKit
// annotation appearances. Never rasterize a document into full-page buffers.
@MainActor final class PrintCanvas:NSView {
    private let document:PDFDocument
    private let initialInfo:NSPrintInfo
    let layout:PrintLayout
    init(document:PDFDocument,info:NSPrintInfo,layout:PrintLayout) {
        self.document=document;initialInfo=info;self.layout=layout
        super.init(frame:NSRect(x:0,y:0,width:info.paperSize.width,height:info.paperSize.height*CGFloat(document.pageCount)))
    }
    required init?(coder:NSCoder){fatalError("Storyboard loading is not used")}
    private var info:NSPrintInfo{NSPrintOperation.current?.printInfo ?? initialInfo}
    private var physicalPageSize:NSSize {
        let paper=info.paperSize
        return NSSize(width:max(1,paper.width-info.leftMargin-info.rightMargin),height:max(1,paper.height-info.topMargin-info.bottomMargin))
    }
    private var pageSize:NSSize {
        physicalPageSize
    }
    override func knowsPageRange(_ range:NSRangePointer)->Bool{range.pointee=NSRange(location:1,length:document.pageCount);return true}
    override func rectForPage(_ page:Int)->NSRect {
        let size=pageSize
        let frame=NSSize(width:size.width,height:size.height*CGFloat(document.pageCount))
        if self.frame.size != frame{setFrameSize(frame)}
        return NSRect(x:0,y:CGFloat(page-1)*size.height,width:size.width,height:size.height)
    }
    override func draw(_ dirtyRect:NSRect) {
        guard let context=NSGraphicsContext.current?.cgContext else{return}
        let pageNumber=NSPrintOperation.current?.currentPage ?? 1
        guard pageNumber>0,pageNumber<=document.pageCount,let page=document.page(at:pageNumber-1) else{return}
        let slot=rectForPage(pageNumber),box=page.bounds(for:.cropBox)
        guard box.width.isFinite,box.height.isFinite,box.width>0,box.height>0 else{return}
        let sideways=page.rotation % 180 != 0
        let settings=layout.snapshot()
        let visible=sideways ? NSSize(width:box.height,height:box.width):box.size
        let rotate=settings.autoRotate && (visible.width>visible.height) != (slot.width>slot.height)
        let size=rotate ? NSSize(width:visible.height,height:visible.width):visible
        let paper=physicalPageSize
        let fit=min(paper.width/size.width,paper.height/size.height)
        let base:CGFloat=settings.mode == PDFPrintScalingMode.pageScaleNone.rawValue ? 1:settings.mode == PDFPrintScalingMode.pageScaleDownToFit.rawValue ? min(1,fit):fit
        let scale=base*settings.percentage/100
        context.saveGState();defer{context.restoreGState()}
        context.setFillColor(NSColor.white.cgColor);context.fill(slot);context.clip(to:slot)
        context.translateBy(x:slot.minX+(slot.width-size.width*scale)/2,y:slot.minY+(slot.height-size.height*scale)/2)
        context.scaleBy(x:scale,y:scale)
        if rotate{context.translateBy(x:visible.height,y:0);context.rotate(by:.pi/2)}
        page.draw(with:.cropBox,to:context)
    }
}

@MainActor private final class PrintSummaryController:NSViewController,NSPrintPanelAccessorizing {
    @objc dynamic let layout:PrintLayout
    private var explanation:String {
        let values=layout.snapshot(),mode=values.mode==0 ? "Actual size":values.mode==1 ? "Fit to paper":"Shrink oversized pages"
        return "\(mode) · \(values.percentage.formatted())%. Scale is applied after fitting. Oversized actual-size or enlarged pages may clip. Current edits and visible annotation appearances are included. Print-to-PDF is a printed representation, not an editable/signature-preserving export."
    }
    init(layout:PrintLayout) {
        self.layout=layout
        super.init(nibName:nil,bundle:nil);title="SecurePDF"
    }
    required init?(coder:NSCoder){fatalError("Storyboard loading is not used")}
    override func loadView(){
        let content=NSView(frame:NSRect(x:0,y:0,width:440,height:210))
        let fitLabel=NSTextField(labelWithString:"Page fitting");fitLabel.frame=NSRect(x:0,y:176,width:115,height:22);content.addSubview(fitLabel)
        let fit=NSPopUpButton(frame:NSRect(x:120,y:174,width:300,height:26),pullsDown:false)
        fit.addItems(withTitles:["Actual size","Fit to paper","Shrink oversized pages"]);fit.bind(.selectedIndex,to:layout,withKeyPath:"mode",options:nil)
        fit.setAccessibilityLabel("Print page fitting");fit.toolTip="Fit each page, preserve actual size, or shrink only oversized pages";content.addSubview(fit)
        let scaleLabel=NSTextField(labelWithString:"Scale (%)");scaleLabel.frame=NSRect(x:0,y:140,width:115,height:22);content.addSubview(scaleLabel)
        let scale=NSTextField(frame:NSRect(x:120,y:138,width:90,height:24));scale.isBezeled=true;scale.bezelStyle = .roundedBezel
        let formatter=NumberFormatter();formatter.minimum=1;formatter.maximum=1600;formatter.maximumFractionDigits=1;scale.formatter=formatter
        scale.bind(.value,to:layout,withKeyPath:"percentage",options:nil);scale.setAccessibilityLabel("Print scale percent");scale.toolTip="1–1600%; 80% prints at four-fifths of the fitted or actual size";content.addSubview(scale)
        let rotate=NSButton(checkboxWithTitle:"Automatically rotate pages to match paper",target:nil,action:nil);rotate.frame=NSRect(x:0,y:102,width:430,height:25)
        rotate.bind(.value,to:layout,withKeyPath:"autoRotate",options:nil);rotate.toolTip="Rotate portrait/landscape content to use the chosen paper orientation";content.addSubview(rotate)
        let label=NSTextField(wrappingLabelWithString:"Edits and visible annotation appearances are included. Printed PDF output is not an editable/signature-preserving export. Actual-size or enlarged pages may clip.")
        label.font = .systemFont(ofSize:12);label.textColor = .secondaryLabelColor;label.frame=NSRect(x:0,y:0,width:430,height:86);content.addSubview(label)
        view=content
    }
    func keyPathsForValuesAffectingPreview()->Set<String>{["layout.percentage","layout.mode","layout.autoRotate"]}
    override class func keyPathsForValuesAffectingValue(forKey key:String)->Set<String>{
        let base=super.keyPathsForValuesAffectingValue(forKey:key)
        return key=="localizedSummaryItems" ? base.union(["layout.percentage","layout.mode","layout.autoRotate"]):base
    }
    func localizedSummaryItems()->[[NSPrintPanel.AccessorySummaryKey:String]] {[[.itemName:"SecurePDF",.itemDescription:explanation]]}
}
