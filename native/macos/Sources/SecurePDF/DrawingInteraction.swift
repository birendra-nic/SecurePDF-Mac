import AppKit
import PDFKit

struct DrawingTarget:Equatable{let pageID:UUID;let annotationID:UUID}
@MainActor extension DocumentSession{
    var selectedDrawingModel:DrawingAnnotation?{
        guard let target=selectedDrawing else{return nil}
        return pages.first{$0.id==target.pageID}?.drawings.first{$0.id==target.annotationID}
    }
    func chooseDrawing(_ target:DrawingTarget?){
        selectedDrawing=target
        if let model=selectedDrawingModel{
            drawingStyle=model.style
            if model.kind.isBasic{annotationColor=model.style.stroke;annotationOpacity=model.style.opacity;basicAnnotationToolsVisible=true;placementToolsVisible=false;drawingToolsVisible=false}
            if model.kind.isPlacement{placementToolsVisible=true;basicAnnotationToolsVisible=false;drawingToolsVisible=false}
        }
        drawingController?.refreshOverlay()
    }
    func commitDrawing(_ input:DrawingAnnotation,pageID:UUID,title:String)throws{
        let model=input.canonicalized()
        guard !interactionBlocked,model.valid,let index=pages.firstIndex(where:{$0.id==pageID}),let page=document?.page(at:index) else{throw DocumentError.invalidCommand}
        if model.kind.isPlacement{_ = try PlacementAppearance.prepareDrawing(model)}
        let crop=page.bounds(for:.cropBox)
        guard crop.insetBy(dx:-1,dy:-1).contains(model.rect) else{throw DocumentError.preservation("Keep the drawing inside the visible page. Zoom out or resize it and try again.")}
        // Source payloads/styles/AP were validated off-main during load. Live
        // annotations are read-only outside this command path; avoid decoding
        // every stored ink path on each mouse-up in a dense annotated page.
        guard page.annotations.filter({$0.value(forAnnotationKey:DrawingCodec.key) != nil}).count==pages[index].drawings.count else{throw DocumentError.preservation("An existing SecurePDF drawing has unsupported data. Keep the original and use a clean copy.")}
        var next=pages
        if let i=next[index].drawings.firstIndex(where:{$0.id==model.id}){next[index].drawings[i]=model}else{next[index].drawings.append(model)}
        try recordEdit(title,after:next);chooseDrawing(DrawingTarget(pageID:pageID,annotationID:model.id))
    }
    func applyDrawingStyle(){guard var model=selectedDrawingModel,let target=selectedDrawing else{return};guard !model.kind.isPlacement else{return};model.style=drawingStyle;do{try commitDrawing(model,pageID:target.pageID,title:"Change Drawing Style")}catch{presentOperationError(error)}}
    func deleteDrawing(){
        guard !interactionBlocked,let target=selectedDrawing,let index=pages.firstIndex(where:{$0.id==target.pageID}) else{return}
        var next=pages;next[index].drawings.removeAll{$0.id==target.annotationID}
        do{try recordEdit("Delete Drawing",after:next);chooseDrawing(nil)}catch{presentOperationError(error)}
    }
}

// Owns only lightweight gesture values. The local event monitor is limited to
// the PDF canvas in this window; text fields, sidebar and native reader mode
// retain their ordinary mouse/keyboard behavior.
@MainActor final class DrawingController{
    weak var session:DocumentSession?
    private var monitor:Any?
    let overlay=DrawingOverlay(frame:.zero)
    private var gesture:Gesture?
    private var draft:DrawingAnnotation?
    private struct Gesture{
        let documentID:UUID;let revision:UInt64;let pageID:UUID;let index:Int
        let start:CGPoint;let crop:CGRect;let tool:DrawingTool
        var points:[CGPoint]
        let original:DrawingAnnotation?
        let opposite:CGPoint?
    }
    init(session:DocumentSession){
        self.session=session;overlay.controller=self
        monitor=NSEvent.addLocalMonitorForEvents(matching:[.leftMouseDown,.leftMouseDragged,.leftMouseUp,.keyDown]){[weak self] event in guard let self else{return event};return self.event(event)}
    }
    deinit{if let monitor{NSEvent.removeMonitor(monitor)}}
    func refreshOverlay(){
        session?.textEditController?.refreshOverlay()
        guard let view=session?.pdfView,let host=view.superview as? DrawingCanvasHost else{return}
        if overlay.superview !== host{overlay.removeFromSuperview();host.addSubview(overlay)}
        host.bindViewportObservers()
        if overlay.frame != host.bounds{overlay.frame=host.bounds}
        overlay.isHidden=session?.drawingTool == .read && !(session?.pages.contains(where:{$0.drawings.contains(where:{$0.kind == .note || $0.kind.isPlacement})}) ?? false)
        host.window?.invalidateCursorRects(for:overlay)
        overlay.needsDisplay=true
    }
    func cancelGesture(){gesture=nil;draft=nil;refreshOverlay()}
    private func clamped(_ p:CGPoint,_ b:CGRect)->CGPoint{CGPoint(x:min(max(p.x,b.minX),b.maxX),y:min(max(p.y,b.minY),b.maxY))}
    func event(_ event:NSEvent)->NSEvent?{
        guard let s=session,let window=s.pdfView.window,event.window===window,s.drawingTool != .read,!s.interactionBlocked else{if gesture != nil{cancelGesture()};return event}
        let view=s.pdfView,location=view.convert(event.locationInWindow,from:nil)
        if event.type == .keyDown{
            let responder=window.firstResponder as? NSView
            guard responder===view || responder?.isDescendant(of:view)==true else{return event}
            if event.keyCode==53{if gesture != nil{cancelGesture()}else{s.chooseDrawing(nil);s.drawingTool = .read};return nil}
            if [51,117].contains(event.keyCode),s.selectedDrawing != nil{s.deleteDrawing();return nil}
            return event
        }
        if event.type == .leftMouseDown{
            guard view.bounds.contains(location),let page=view.page(for:location,nearest:false),let doc=s.document,let docID=s.documentID else{return event}
            let index=doc.index(for:page);guard s.pages.indices.contains(index) else{return event}
            let crop=page.bounds(for:.cropBox),p=view.convert(location,to:page)
            guard crop.contains(p) else{return event}
            window.makeFirstResponder(view);view.userInteracted?();s.currentPage=index+1
            let state=s.pages[index]
            if s.drawingTool == .note{s.startNote(at:p,pageID:state.id);return nil}
            var original:DrawingAnnotation?,opposite:CGPoint?
            if s.drawingTool == .select{
                if let selected=s.selectedDrawingModel,!selected.kind.isBasic,s.selectedDrawing?.pageID==state.id{
                    let corners=[CGPoint(x:selected.rect.minX,y:selected.rect.minY),CGPoint(x:selected.rect.maxX,y:selected.rect.minY),CGPoint(x:selected.rect.maxX,y:selected.rect.maxY),CGPoint(x:selected.rect.minX,y:selected.rect.maxY)]
                    if let corner=corners.firstIndex(where:{let v=view.convert($0,from:page);return hypot(v.x-location.x,v.y-location.y)<=10}){original=selected;opposite=corners[(corner+2)%4]}
                }
                if original==nil{original=state.drawings.reversed().first{a in a.kind == .note ? NotePresentation.rect(a,on:page,in:view).insetBy(dx:-4,dy:-4).contains(location):hit(a,point:p,tolerance:6/max(view.scaleFactor,0.05))}}
                s.chooseDrawing(original.map{DrawingTarget(pageID:state.id,annotationID:$0.id)})
                guard let selected=original else{return nil}
                if selected.kind.isPlacement && event.clickCount==2{s.editSelectedPlacement();return nil}
                if selected.kind.isBasic{
                    if selected.kind == .note && event.clickCount==2{s.editSelectedNote()}
                    return nil
                }
            }else{s.chooseDrawing(nil)}
            gesture=Gesture(documentID:docID,revision:s.revision,pageID:state.id,index:index,start:p,crop:crop,tool:s.drawingTool,points:[p],original:original,opposite:opposite)
            refreshOverlay();return nil
        }
        guard var g=gesture else{return event}
        guard s.documentID==g.documentID,s.revision==g.revision,let page=s.document?.page(at:g.index) else{cancelGesture();return nil}
        let p=clamped(view.convert(location,to:page),g.crop)
        if event.type == .leftMouseDragged || event.type == .leftMouseUp{
            if let original=g.original{
                var rect: CGRect
                if let opposite=g.opposite{
                    rect=original.kind.isPlacement ? PlacementAppearance.resized(original,opposite:opposite,to:p,crop:g.crop):CGRect(x:min(opposite.x,p.x),y:min(opposite.y,p.y),width:abs(p.x-opposite.x),height:abs(p.y-opposite.y))
                    if rect.width<0.5 || rect.height<0.5{return nil}
                }else{
                    let x=min(max(original.x+p.x-g.start.x,g.crop.minX),g.crop.maxX-original.width)
                    let y=min(max(original.y+p.y-g.start.y,g.crop.minY),g.crop.maxY-original.height)
                    rect=CGRect(x:x,y:y,width:original.width,height:original.height)
                }
                draft=original.replacingRect(rect)
            }else{
                if g.tool == .ink{
                    if let last=g.points.last,hypot(p.x-last.x,p.y-last.y)>=0.5{
                        guard g.points.count<4096 else{cancelGesture();s.message="Stroke limit reached (4,096 points). No drawing was added. Draw shorter strokes.";return nil}
                        g.points.append(p)
                    }
                }else{g.points=[g.start,p]}
                draft=DrawingAnnotation.create(tool:g.tool,points:g.points,style:s.drawingStyle)
            }
            gesture=g;refreshOverlay()
            if event.type == .leftMouseUp{
                let value=draft;cancelGesture()
                if let value{do{try s.commitDrawing(value,pageID:g.pageID,title:g.original==nil ? "Add \(g.tool.title)":g.opposite==nil ? "Move Drawing":"Resize Drawing")}catch{s.presentOperationError(error)}}
            }
            return nil
        }
        return event
    }
    private func hit(_ a:DrawingAnnotation,point:CGPoint,tolerance:CGFloat)->Bool{
        guard a.rect.insetBy(dx:-tolerance,dy:-tolerance).contains(point) else{return false}
        if a.kind == .rectangle || a.kind == .ellipse || a.kind == .note || a.kind.isPlacement{return true}
        if a.kind.isMarkup{
            return stride(from:0,to:a.points.count,by:4).contains{i in
                let points=a.points[i..<i+4].map{a.point($0)}
                let rect=CGRect(x:points.map(\.x).min()!,y:points.map(\.y).min()!,width:points.map(\.x).max()!-points.map(\.x).min()!,height:points.map(\.y).max()!-points.map(\.y).min()!)
                return rect.insetBy(dx:-tolerance,dy:-tolerance).contains(point)
            }
        }
        return zip(a.points,a.points.dropFirst()).contains{v,w in
            let p=a.point(v),q=a.point(w),dx=q.x-p.x,dy=q.y-p.y,l=dx*dx+dy*dy
            let t=l>0 ? max(0,min(1,((point.x-p.x)*dx+(point.y-p.y)*dy)/l)):0
            return hypot(point.x-p.x-t*dx,point.y-p.y-t*dy)<=max(tolerance,a.style.width)
        }
    }
    func draw(){
        guard let s=session,let context=NSGraphicsContext.current?.cgContext else{return}
        for (index,state) in s.pages.enumerated() where state.drawings.contains(where:{$0.kind == .note || $0.kind.isPlacement}){
            guard let page=s.document?.page(at:index),s.pdfView.convert(page.bounds(for:.cropBox),from:page).intersects(s.pdfView.bounds) else{continue}
            context.saveGState();context.clip(to:s.pdfView.convert(page.bounds(for:.cropBox),from:page))
            for note in state.drawings where note.kind == .note{NotePresentation.draw(note,in:NotePresentation.rect(note,on:page,in:s.pdfView),context:context)}
            for model in state.drawings where model.kind.isPlacement{PlacementAppearance.drawOnCanvas(model,page:page,view:s.pdfView,context:context)}
            context.restoreGState()
        }
        if let g=gesture,let model=draft,let page=s.document?.page(at:g.index){
            let view=s.pdfView,rect=view.convert(model.rect,from:page),path=NSBezierPath()
            switch model.kind{
            case .rectangle:path.append(NSBezierPath(rect:rect))
            case .ellipse:path.appendOval(in:rect)
            case .addedText,.image,.visualSignature:
                NSColor.controlAccentColor.setStroke();NSBezierPath(rect:rect).stroke()
            case .highlight,.underline,.strikeout,.note:break
            case .line,.arrow,.ink:
                for (i,v) in model.points.enumerated(){let p=view.convert(model.point(v),from:page);if i==0{path.move(to:p)}else{path.line(to:p)}}
                if model.kind == .arrow{
                    let p=view.convert(model.point(model.points[0]),from:page),q=view.convert(model.point(model.points[1]),from:page)
                    let angle=atan2(q.y-p.y,q.x-p.x),length=max(8,model.style.width*4*view.scaleFactor)
                    path.move(to:CGPoint(x:q.x-length*cos(angle-0.45),y:q.y-length*sin(angle-0.45)));path.line(to:q);path.line(to:CGPoint(x:q.x-length*cos(angle+0.45),y:q.y-length*sin(angle+0.45)))
                }
            }
            if model.style.filled && (model.kind == .rectangle || model.kind == .ellipse){model.style.fill.color(model.style.opacity).setFill();path.fill()}
            model.style.stroke.color(model.style.opacity).setStroke();path.lineWidth=model.style.width*view.scaleFactor;path.lineCapStyle = .round;path.lineJoinStyle = .round;path.stroke()
        }
        guard let target=s.selectedDrawing,let model=s.selectedDrawingModel,let index=s.pages.firstIndex(where:{$0.id==target.pageID}),let page=s.document?.page(at:index),s.drawingTool == .select else{return}
        context.saveGState();defer{context.restoreGState()}
        let rect=model.kind == .note ? NotePresentation.rect(model,on:page,in:s.pdfView):s.pdfView.convert(model.rect,from:page)
        NSColor.controlAccentColor.setStroke();let outline=NSBezierPath(rect:rect);outline.lineWidth=1;outline.stroke()
        guard !model.kind.isBasic else{return}
        for p in [CGPoint(x:rect.minX,y:rect.minY),CGPoint(x:rect.maxX,y:rect.minY),CGPoint(x:rect.maxX,y:rect.maxY),CGPoint(x:rect.minX,y:rect.maxY)]{
            let box=CGRect(x:p.x-4,y:p.y-4,width:8,height:8);NSColor.controlBackgroundColor.setFill();NSBezierPath(rect:box).fill();NSColor.controlAccentColor.setStroke();NSBezierPath(rect:box).stroke()
        }
    }
}
@MainActor final class DrawingOverlay:NSView{
    weak var controller:DrawingController?
    override func hitTest(_ point:NSPoint)->NSView?{nil}
    override func resetCursorRects(){
        super.resetCursorRects()
        guard let tool=controller?.session?.drawingTool,tool != .read else{return}
        addCursorRect(bounds,cursor:tool == .select ? .arrow:.crosshair)
    }
    override func draw(_ dirtyRect:NSRect){controller?.draw()}
}

@MainActor final class DrawingCanvasHost:NSView{
    let pdfView:PDFView
    private weak var observedDocumentView:NSView?
    private weak var observedClip:NSClipView?
    private(set) var viewportRevision:UInt64=0
    init(pdfView:PDFView){
        self.pdfView=pdfView;super.init(frame:pdfView.frame);addSubview(pdfView);pdfView.autoresizingMask=[.width,.height]
        for name in [Notification.Name.PDFViewDocumentChanged,.PDFViewScaleChanged,.PDFViewDisplayModeChanged,.PDFViewDisplayBoxChanged]{NotificationCenter.default.addObserver(self,selector:#selector(documentGeometryChanged),name:name,object:pdfView)}
        bindViewportObservers()
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    deinit{NotificationCenter.default.removeObserver(self)}
    @objc private func documentGeometryChanged(){
        bindViewportObservers();invalidateOverlay()
        DispatchQueue.main.async{[weak self] in self?.bindViewportObservers();self?.invalidateOverlay()}
    }
    func bindViewportObservers(){
        let documentView=pdfView.documentView,clip=documentView?.enclosingScrollView?.contentView
        guard documentView !== observedDocumentView || clip !== observedClip else{return}
        for view in [observedDocumentView,observedClip].compactMap({$0}){NotificationCenter.default.removeObserver(self,name:NSView.boundsDidChangeNotification,object:view);NotificationCenter.default.removeObserver(self,name:NSView.frameDidChangeNotification,object:view)}
        observedDocumentView=documentView;observedClip=clip
        for view in [documentView,clip].compactMap({$0}){
            view.postsBoundsChangedNotifications=true;view.postsFrameChangedNotifications=true
            NotificationCenter.default.addObserver(self,selector:#selector(viewportChanged),name:NSView.boundsDidChangeNotification,object:view)
            NotificationCenter.default.addObserver(self,selector:#selector(viewportChanged),name:NSView.frameDidChangeNotification,object:view)
        }
    }
    @objc private func viewportChanged(){invalidateOverlay()}
    private func invalidateOverlay(){viewportRevision &+= 1;for overlay in subviews.filter({$0 is DrawingOverlay || $0 is TextTargetOverlay}){(overlay as? TextTargetOverlay)?.controller?.viewportChanged();overlay.needsDisplay=true}}
    override func layout(){super.layout();if pdfView.frame != bounds{pdfView.frame=bounds};bindViewportObservers();for overlay in subviews.filter({$0 is DrawingOverlay || $0 is TextTargetOverlay}){if overlay.frame != bounds{overlay.frame=bounds};(overlay as? TextTargetOverlay)?.controller?.viewportChanged();overlay.needsDisplay=true}}
}
