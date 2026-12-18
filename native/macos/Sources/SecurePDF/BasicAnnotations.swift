import SwiftUI
import PDFKit

struct NoteEditDraft:Identifiable{
    let id=UUID()
    let documentID:UUID
    let revision:UInt64
    let pageID:UUID
    var model:DrawingAnnotation
    let isNew:Bool
}

enum TextMarkupGeometry{
    static func make(kind:DrawingAnnotation.DrawingKind,rects:[CGRect],style:DrawingStyle)throws->DrawingAnnotation{
        guard kind.isMarkup,!rects.isEmpty,rects.count<=256,rects.allSatisfy({r in [r.minX,r.minY,r.width,r.height].allSatisfy(\.isFinite) && r.width>=0.5 && r.height>=0.5}) else{throw DocumentError.preservation("Select a smaller extractable text range (at most 256 lines per page). Scanned text needs OCR before markup.")}
        let union=rects.dropFirst().reduce(rects[0]){$0.union($1)}
        let points=rects.flatMap{r in [CGPoint(x:r.minX,y:r.maxY),CGPoint(x:r.maxX,y:r.maxY),CGPoint(x:r.minX,y:r.minY),CGPoint(x:r.maxX,y:r.minY)]}.map{DrawingPoint(x:($0.x-union.minX)/union.width,y:($0.y-union.minY)/union.height)}
        let value=DrawingAnnotation(kind:kind,x:union.minX,y:union.minY,width:union.width,height:union.height,points:points,style:style).canonicalized()
        guard value.valid else{throw DocumentError.invalidCommand};return value
    }
}

@MainActor extension DocumentSession{
    func updateTextSelectionState(){
        let selection=pdfView.currentSelection
        let available=selection?.pages.contains(where:{page in guard let document else{return false};return pages.indices.contains(document.index(for:page))}) == true && !(selection?.string ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        if hasTextSelection != available{hasTextSelection=available}
    }
    func addTextMarkup(_ kind:DrawingAnnotation.DrawingKind){Task{do{try await prepareTextMarkup(kind)}catch{presentOperationError(error)}}}
    func annotateSelection(_ kind:DrawingAnnotation.DrawingKind)throws{
        let edit=try textMarkupEdit(kind);try commitTextMarkup(edit,kind:kind)
    }
    func textMarkupEdit(_ kind:DrawingAnnotation.DrawingKind)throws->(pages:[PageState],targets:[DrawingTarget]){
        guard !interactionBlocked,kind.isMarkup,let selection=pdfView.currentSelection,let document,!selection.pages.isEmpty else{throw DocumentError.preservation("Select text in Read mode first, then choose Highlight, Underline or Strikeout.")}
        guard selection.pages.count<=100 else{throw DocumentError.preservation("Select at most 100 pages per markup operation. Use smaller selections for this PDF.")}
        var next=pages,targets:[DrawingTarget]=[]
        let lines=selection.selectionsByLine()
        guard lines.count<=1024 else{throw DocumentError.preservation("This text selection is too large. Select at most 1,024 lines at a time.")}
        for page in selection.pages{
            let index=document.index(for:page)
            guard pages.indices.contains(index) else{throw DocumentError.invalidCommand}
            let crop=page.bounds(for:.cropBox)
            let rects=lines.filter{$0.pages.contains(where:{$0===page}) && !($0.string ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}.map{$0.bounds(for:page).intersection(crop)}.filter{!$0.isNull && $0.width>=0.5 && $0.height>=0.5}
            guard !rects.isEmpty else{continue}
            var style=DrawingStyle();style.stroke=annotationColor;style.opacity=annotationOpacity
            let model=try TextMarkupGeometry.make(kind:kind,rects:rects,style:style)
            next[index].drawings.append(model);targets.append(DrawingTarget(pageID:pages[index].id,annotationID:model.id))
        }
        guard !targets.isEmpty else{throw DocumentError.preservation("No visible extractable text was selected. Select text in Read mode; image-only scanned pages require OCR.")}
        return (next,targets)
    }
    func commitTextMarkup(_ edit:(pages:[PageState],targets:[DrawingTarget]),kind:DrawingAnnotation.DrawingKind)throws{
        try recordEdit("Add \(kind.title)",after:edit.pages)
        drawingTool = .select;chooseDrawing(edit.targets.first)
        message="Added \(kind.title) on \(edit.targets.count) page(s) · One Undo operation · Source preserved"
    }
    func startNote(at point:CGPoint,pageID:UUID){
        guard !interactionBlocked,let documentID,let index=pages.firstIndex(where:{$0.id==pageID}),let page=document?.page(at:index) else{return}
        let crop=page.bounds(for:.cropBox),size:CGFloat=24
        guard crop.width>=size,crop.height>=size else{presentOperationError(DocumentError.preservation("This page is too small for a note icon."));return}
        var style=DrawingStyle();style.stroke=annotationColor;style.opacity=annotationOpacity
        let model=DrawingAnnotation(kind:.note,x:min(max(point.x,crop.minX),crop.maxX-size),y:min(max(point.y-size,crop.minY),crop.maxY-size),width:size,height:size,style:style,noteContents:"")
        noteEditor=NoteEditDraft(documentID:documentID,revision:revision,pageID:pageID,model:model,isNew:true)
    }
    func editSelectedNote(){guard !interactionBlocked,let documentID,let target=selectedDrawing,let model=selectedDrawingModel,model.kind == .note else{return};noteEditor=NoteEditDraft(documentID:documentID,revision:revision,pageID:target.pageID,model:model,isNew:false)}
    func finishNote(_ draft:NoteEditDraft,text:String)throws{
        guard documentID==draft.documentID,revision==draft.revision,noteEditor?.id==draft.id else{throw DocumentError.preservation("The document changed. Cancel this note editor and select the page again.")}
        var model=draft.model;model.noteContents=text
        guard model.valid else{throw DocumentError.preservation("Enter note text (up to 8,192 UTF-8 bytes). The note has not been saved.")}
        noteEditor=nil
        do{try commitDrawing(model,pageID:draft.pageID,title:draft.isNew ? "Add Sticky Note":"Edit Sticky Note")}
        catch{noteEditor=draft;throw error}
        drawingTool = .select
    }
    func applyBasicAnnotationStyle(){
        guard let target=selectedDrawing,var model=selectedDrawingModel,model.kind.isBasic else{return}
        model.style.stroke=annotationColor;model.style.opacity=annotationOpacity
        do{try commitDrawing(model,pageID:target.pageID,title:"Change Annotation Style")}catch{presentOperationError(error)}
    }
}

struct BasicAnnotationTools:View{
    @ObservedObject var session:DocumentSession
    var body:some View{
        VStack(alignment:.leading,spacing:8){
            HStack(spacing:8){
                Button("Select Text"){session.drawingTool = .read}.help("Read mode: drag over extractable PDF text before applying markup")
                Button{session.drawingTool = .select}label:{Label("Select",systemImage:"cursorarrow")}.help("Select a SecurePDF annotation to change its style, edit a note or delete")
                ForEach([DrawingAnnotation.DrawingKind.highlight,.underline,.strikeout],id:\.self){kind in
                    Button(kind.title){session.addTextMarkup(kind)}.disabled(!session.hasTextSelection).help("Apply \(kind.title.lowercased()) to the current text selection as one Undo operation")
                }
                Button{session.drawingTool = .note}label:{Label("Sticky Note",systemImage:"note.text")}.help("Click inside a PDF page to place a note")
            }.controlSize(.small)
            Text(session.drawingTool == .note ? "Sticky Note mode · click a page to place a note · Escape returns to reading":session.drawingTool == .select ? "Select mode · click an annotation to edit its color, opacity or note text":"Read mode · drag over text, then choose Highlight, Underline or Strikeout").font(.caption2).foregroundStyle(.secondary)
            HStack(spacing:8){
                ColorPicker("Color",selection:Binding(get:{Color(nsColor:session.annotationColor.color())},set:{session.annotationColor=DrawingColor(NSColor($0))}),supportsOpacity:false).fixedSize().help("Text markup and sticky-note color")
                Picker("Opacity",selection:$session.annotationOpacity){ForEach([0.1,0.25,0.5,0.75,1],id:\.self){v in Text("\(Int(v*100))%").tag(v)}}.frame(width:135).help("Opacity for text markup and note icons")
                Button("Apply to Selected"){session.applyBasicAnnotationStyle()}.disabled(session.selectedDrawingModel?.kind.isBasic != true).help("Apply color and opacity to the selected markup or note as one Undo operation")
                Button("Edit Note…"){session.editSelectedNote()}.disabled(session.selectedDrawingModel?.kind != .note).help("Read or edit the selected sticky note's text")
            }.controlSize(.small)
            if let model=session.selectedDrawingModel,model.kind.isBasic{
                HStack{Text("Selected: \(model.kind.title)").font(.caption);Spacer();Button("Delete Annotation",role:.destructive){session.deleteDrawing()}.help("Delete the selected markup or note; Undo restores it")}
                if let text=model.noteContents{Text(text).font(.caption).lineLimit(2).textSelection(.enabled)}
            }
        }.padding(10).background(.bar).disabled(session.document==nil || session.interactionBlocked)
    }
}
struct NoteEditorSheet:View{
    @ObservedObject var session:DocumentSession
    let draft:NoteEditDraft
    @State private var text:String
    @State private var error:String?
    init(session:DocumentSession,draft:NoteEditDraft){self.session=session;self.draft=draft;_text=State(initialValue:draft.model.noteContents ?? "")}
    var body:some View{
        VStack(alignment:.leading,spacing:14){
            Text(draft.isNew ? "Add Sticky Note":"Edit Sticky Note").font(.title2.bold())
            Text("Local note · stored inside the exported PDF").font(.caption).foregroundStyle(.secondary)
            TextEditor(text:$text).font(.body).frame(minHeight:170).border(.secondary.opacity(0.3)).accessibilityLabel("Note contents")
            Text("\(text.utf8.count) / 8,192 bytes").font(.caption.monospacedDigit()).foregroundStyle(text.utf8.count>8192 ? .red:.secondary)
            if let error{Text(error).font(.caption).foregroundStyle(.red)}
            HStack{Button("Cancel"){session.noteEditor=nil}.keyboardShortcut(.cancelAction);Spacer();Button(draft.isNew ? "Add Note":"Save Note"){do{try session.finishNote(draft,text:text)}catch{self.error=error.localizedDescription}}.keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || text.utf8.count>8192)}
        }.padding(20).frame(width:480).interactiveDismissDisabled()
    }
}
