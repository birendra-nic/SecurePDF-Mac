import SwiftUI

struct DrawingToolbar:View{
    @ObservedObject var session:DocumentSession
    var body:some View{
        VStack(alignment:.leading,spacing:8){
            HStack(spacing:5){
                ForEach(DrawingTool.allCases.filter{$0 != .note}){tool in
                    Button{session.drawingTool=tool}label:{Label(tool.title,systemImage:tool.icon).labelStyle(.iconOnly).frame(width:26,height:24)}
                        .buttonStyle(.bordered).tint(session.drawingTool==tool ? .accentColor:.secondary)
                        .help(tool == .read ? "Read and select PDF text · Escape returns here":"\(tool.title) · drag on a page")
                        .accessibilityLabel(tool.title).accessibilityValue(session.drawingTool==tool ? "Selected":"")
                }
                Text(session.drawingTool.title).font(.caption).frame(minWidth:70,alignment:.leading)
                Spacer()
                Button{session.deleteDrawing()}label:{Label("Delete Drawing",systemImage:"trash")}.labelStyle(.iconOnly).foregroundStyle(.red)
                    .disabled(session.selectedDrawingModel==nil).help("Delete the selected drawing · Delete key when canvas is focused").accessibilityLabel("Delete Drawing")
            }
            HStack(spacing:10){
                ColorPicker("Stroke",selection:Binding(get:{Color(nsColor:session.drawingStyle.stroke.color())},set:{session.drawingStyle.stroke=DrawingColor(NSColor($0))}),supportsOpacity:false).fixedSize().help("Drawing stroke color")
                Toggle("Fill",isOn:$session.drawingStyle.filled).toggleStyle(.checkbox).help("Fill rectangles and ellipses")
                ColorPicker("Fill color",selection:Binding(get:{Color(nsColor:session.drawingStyle.fill.color())},set:{session.drawingStyle.fill=DrawingColor(NSColor($0))}),supportsOpacity:false).labelsHidden().disabled(!session.drawingStyle.filled).help("Rectangle and ellipse fill color").accessibilityLabel("Fill color")
                Picker("Width",selection:$session.drawingStyle.width){ForEach([0.5,1,2,3,5,8,12,20],id:\.self){v in Text("\(v.formatted()) pt").tag(v)}}.frame(width:120).help("Stroke width in PDF points")
            }.controlSize(.small)
            HStack(spacing:10){
                Picker("Opacity",selection:$session.drawingStyle.opacity){ForEach([0.1,0.25,0.5,0.75,1],id:\.self){v in Text("\(Int(v*100))%").tag(v)}}.frame(width:135).help("Drawing opacity")
                Button("Apply Style"){session.applyDrawingStyle()}.disabled(session.selectedDrawingModel==nil || session.selectedDrawingModel?.kind.isBasic == true || session.selectedDrawingModel?.kind.isPlacement == true).help("Apply these settings to the selected drawing as one Undo operation")
            }.controlSize(.small)
            Text(session.drawingTool == .select ? "Click a SecurePDF annotation to select · drag to move · drag a corner to resize · Escape to cancel":"Drag inside one page to draw · settings apply to new drawings · Select Annotations to move or resize").font(.caption2).foregroundStyle(.secondary)
        }.padding(10).background(.bar).disabled(session.document==nil || session.interactionBlocked)
    }
}
