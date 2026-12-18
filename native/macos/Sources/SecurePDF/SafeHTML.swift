import AppKit

// Deliberately no WebKit, native HTML importer, URLSession, XML/DTD expansion,
// JavaScript engine or resource callback. Only validated local assets are read.
final class SafeHTML {
    let assetRoot:URL
    let cancellation:WorkCancellation
    var assets:[ImageInput]=[]
    private(set) var protectedResources:[ProtectedSource]=[]
    private(set) var notices:[TextNotice]=[]
    private var css:[String:String]=[:]
    private let result=NSMutableAttributedString(string:"")
    private var stack:[(String,[NSAttributedString.Key:Any],Bool)]=[]
    private var attributes:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:12),.foregroundColor:NSColor.black]
    private var skipping:String?
    private var raw=""
    private var preformatted=false
    init(assetRoot:URL,cancellation:WorkCancellation){self.assetRoot=assetRoot;self.cancellation=cancellation}
    func warn(_ value:String){
        guard !notices.contains(TextNotice(message:value)) else{return}
        if notices.count>=100{if notices.count==100{notices.append(TextNotice(message:"Further import notices omitted after 100 entries. Simplify the HTML and review all source resources."))};return}
        notices.append(TextNotice(message:value))
    }
    private func display(_ value:String)->String{String(value.prefix(120))}
    static func entities(_ text:String)->String {
        let values=["amp":"&","lt":"<","gt":">","quot":"\"","apos":"'","nbsp":"\u{00a0}","copy":"©","reg":"®","ndash":"–","mdash":"—","hellip":"…","bull":"•","lsquo":"‘","rsquo":"’","ldquo":"“","rdquo":"”","euro":"€"]
        let re=try! NSRegularExpression(pattern:"&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);")
        var output=text
        for match in re.matches(in:text,range:NSRange(text.startIndex...,in:text)).reversed(){
            let token=(text as NSString).substring(with:match.range(at:1));let replacement:String?
            if token.hasPrefix("#"){
                let hex=token.lowercased().hasPrefix("#x"),digits=String(token.dropFirst(hex ? 2:1));replacement=UInt32(digits,radix:hex ? 16:10).flatMap(UnicodeScalar.init).map(String.init)
            }else{replacement=values[token]}
            if let replacement,let range=Range(match.range,in:output){output.replaceSubrange(range,with:replacement)}
        };return output
    }
    private func attrs(_ token:String)->[String:String]{
        let re=try! NSRegularExpression(pattern:"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))")
        var values:[String:String]=[:]
        for m in re.matches(in:token,range:NSRange(token.startIndex...,in:token)){
            let key=(token as NSString).substring(with:m.range(at:1)).lowercased()
            for i in 2...4 where m.range(at:i).location != NSNotFound{values[key]=Self.entities((token as NSString).substring(with:m.range(at:i)));break}
        };return values
    }
    func local(_ reference:String)throws->URL {
        let value=Self.entities(reference).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.hasPrefix("//"),let parts=URLComponents(string:value),parts.scheme==nil,parts.host==nil,!value.hasPrefix("/"),let path=value.components(separatedBy:"?")[0].components(separatedBy:"#")[0].removingPercentEncoding,!path.isEmpty,!path.contains("\\"),!path.contains("\0"),!path.split(separator:"/").contains("..") else{throw TextPDF.error("Blocked remote/absolute/unsafe resource: \(display(reference))")}
        let root=assetRoot.resolvingSymlinksInPath().standardizedFileURL,url=root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path+"/") else{throw TextPDF.error("Blocked asset outside the selected local folder: \(display(reference))")}
        guard FileManager.default.isReadableFile(atPath:url.path) else{throw TextPDF.error("Missing or inaccessible local resource: \(display(reference)). Choose its asset folder or correct the relative path.")}
        protectedResources.append(try ProtectedSource(url:url));return url
    }
    private func inspectCSS(_ text:String){
        if text.range(of:"@import",options:.caseInsensitive) != nil{warn("CSS @import is blocked; no stylesheet or font is downloaded.")}
        let urls=try! NSRegularExpression(pattern:"url\\(\\s*['\"]?([^)'\"]+)['\"]?\\s*\\)",options:.caseInsensitive)
        for match in urls.matches(in:text,range:NSRange(text.startIndex...,in:text)){
            let value=(text as NSString).substring(with:match.range(at:1)).trimmingCharacters(in:.whitespacesAndNewlines)
            do{_ = try local(value);warn("Local CSS image/font URL is not loaded: \(display(value)). Use an <img> or installed font; @font-face/background images are unsupported.")}
            catch{warn(error.localizedDescription)}
        }
        let rules=try! NSRegularExpression(pattern:"([^{}]+)\\{([^{}]*)\\}")
        let ruleText=text.replacingOccurrences(of:"(?is)@import[^;]*;",with:"",options:.regularExpression)
        for m in rules.matches(in:ruleText,range:NSRange(ruleText.startIndex...,in:ruleText)){
            let selector=(ruleText as NSString).substring(with:m.range(at:1)).trimmingCharacters(in:.whitespacesAndNewlines),style=(ruleText as NSString).substring(with:m.range(at:2))
            for name in selector.components(separatedBy:",").map({$0.trimmingCharacters(in:.whitespacesAndNewlines)}) where name.range(of:"^[.#]?[a-zA-Z][-a-zA-Z0-9_]*$",options:.regularExpression) != nil{css[name]=(css[name] ?? "")+";"+style}
            inspectFonts(style)
        }
    }
    private func inspectFonts(_ style:String){
        let regex=try! NSRegularExpression(pattern:"(?:font-family|font)\\s*:\\s*([^;}]+)",options:.caseInsensitive)
        let generic=Set(["serif","sans-serif","monospace","cursive","fantasy","system-ui","inherit","initial"])
        for match in regex.matches(in:style,range:NSRange(style.startIndex...,in:style)){
            let family=(style as NSString).substring(with:match.range(at:1)).components(separatedBy:",").first!.trimmingCharacters(in:CharacterSet(charactersIn:" '\""))
            if !generic.contains(family.lowercased()),NSFont(name:family,size:12)==nil,!NSFontManager.shared.availableFontFamilies.contains(family){warn("Missing or unsupported local font: \(display(family)). The selected PDF font/native Unicode fallback will be used.")}
        }
    }
    private func newline(){if result.length>0,!result.string.hasSuffix("\n"),!result.string.hasSuffix("\u{000c}"){append("\n")}}
    private func pageBreak(){if result.length>0,!result.string.hasSuffix("\u{000c}"){append("\u{000c}")}}
    private func append(_ value:String){result.append(NSAttributedString(string:value,attributes:attributes))}
    private func apply(_ style:String){
        inspectFonts(style)
        for declaration in style.components(separatedBy:";"){
            let pair=declaration.split(separator:":",maxSplits:1).map{String($0).trimmingCharacters(in:.whitespacesAndNewlines).lowercased()};guard pair.count==2 else{continue}
            let key=pair[0],value=pair[1]
            if ["page-break-before","break-before"].contains(key),["always","page"].contains(value){pageBreak()}
            if key=="font-weight",value=="bold" || (Int(value) ?? 0)>=600{attributes[.font]=NSFontManager.shared.convert(attributes[.font] as! NSFont,toHaveTrait:.boldFontMask)}
            if key=="font-style",value=="italic"{attributes[.font]=NSFontManager.shared.convert(attributes[.font] as! NSFont,toHaveTrait:.italicFontMask)}
            if key=="text-align"{let p=NSMutableParagraphStyle();p.alignment=value=="center" ? .center:value=="right" ? .right:value=="justify" ? .justified:.left;attributes[.paragraphStyle]=p}
            if key=="color"{
                let colors:[String:NSColor]=["black":.black,"red":.red,"green":.systemGreen,"blue":.blue,"gray":.gray]
                if let color=colors[value]{attributes[.foregroundColor]=color}
                else if value.count==7,value.hasPrefix("#"),let hex=UInt32(value.dropFirst(),radix:16){attributes[.foregroundColor]=NSColor(srgbRed:Double((hex>>16)&255)/255,green:Double((hex>>8)&255)/255,blue:Double(hex&255)/255,alpha:1)}
            }
        }
    }
    func parse(_ html:String)throws->NSAttributedString{
        guard (html as NSString).length<=TextPDF.maximumCharacters else{throw TextPDF.error("HTML exceeds 500,000 UTF-16 units. Split the file first.")}
        let access=assetRoot.startAccessingSecurityScopedResource();defer{if access{assetRoot.stopAccessingSecurityScopedResource()}}
        let re=try NSRegularExpression(pattern:"<(?:\"[^\"]*\"|'[^']*'|[^'\">])*>|[^<]+|<",options:.dotMatchesLineSeparators)
        let html=html.replacingOccurrences(of:"(?s)<!--.*?-->",with:"",options:.regularExpression)
        let matches=re.matches(in:html,range:NSRange(html.startIndex...,in:html));guard matches.count<=50000 else{throw TextPDF.error("HTML exceeds the 50,000-token limit. Simplify it first.")}
        let block=Set(["p","div","section","article","header","footer","h1","h2","h3","h4","h5","h6","pre","ul","ol","li","blockquote","tr"])
        for match in matches{
            try cancellation.check();let token=(html as NSString).substring(with:match.range)
            if let skip=skipping{
                let closePattern="^</\\s*"+skip+"\\s*>"
                if token.range(of:closePattern,options:[.regularExpression,.caseInsensitive]) != nil{if skip=="style"{inspectCSS(raw)};skipping=nil;raw=""}else if skip=="style"{raw+=token};continue
            }
            if !token.hasPrefix("<"){
                var text=Self.entities(token)
                if !preformatted{text=text.replacingOccurrences(of:"\\s+",with:" ",options:.regularExpression);if result.length==0 || result.string.hasSuffix("\n") || result.string.hasSuffix("\u{000c}"){text=text.trimmingCharacters(in:.whitespaces)}}
                append(text);continue
            }
            if token.hasPrefix("<!") || token.hasPrefix("<?"){if token.uppercased().contains("DOCTYPE"){warn("HTML declarations/DTD are ignored; external entities are never resolved.")};continue}
            let closing=token.hasPrefix("</"),name=token.dropFirst(closing ? 2:1).prefix{!$0.isWhitespace && $0 != ">" && $0 != "/"}.lowercased(),values=attrs(token)
            if closing{
                if block.contains(name){newline()};if name=="pre"{preformatted=false}
                if let index=stack.lastIndex(where:{$0.0==name}){let after=stack[index].2;attributes=stack[index].1;stack.removeSubrange(index...);if after{pageBreak()}}
                continue
            }
            if ["script","style","iframe","object","svg","math","template","noscript","head","video","audio"].contains(name){
                // Head is parsed for style/link/meta without showing its title text.
                if name != "head"{skipping=name;raw="";warn(name=="style" ? "Only basic local CSS rules are applied; remote imports/web fonts and browser layout are unsupported.":"\(name.capitalized) content is not executed/rendered by the safe native HTML importer.");continue}
            }
            if name=="link"{
                if let href=values["href"]{do{let url=try local(href);guard values["rel"]?.lowercased()=="stylesheet" else{warn("Non-stylesheet HTML link resource is ignored.");continue};guard (try url.resourceValues(forKeys:[URLResourceKey.fileSizeKey]).fileSize ?? Int.max)<=524288 else{throw TextPDF.error("Local stylesheet exceeds 512 KiB.")};inspectCSS(try TextPDF.decode(Data(contentsOf:url)))}catch{warn(error.localizedDescription)}};continue
            }
            if name=="meta" || name=="base"{if name=="base"{warn("HTML base URLs are ignored; resources stay inside the chosen local asset folder.")};continue}
            if name=="title"{skipping=name;raw="";continue}
            if name=="br"{append("\n");continue}
            if name=="hr"{pageBreak();continue}
            if name=="img"{
                newline()
                do{
                    guard assets.count<100,let src=values["src"] else{throw TextPDF.error("Missing image src, or more than 100 HTML images.")}
                    let url=try local(src)
                    let asset=try ImagePDF.prepare(url,cancellation:cancellation)
                    guard assets.reduce(asset.bytes,{$0+$1.bytes})<=100*1024*1024 else{try? FileManager.default.removeItem(at:asset.root);throw TextPDF.error("HTML image assets exceed 100 MiB.")}
                    assets.append(asset)
                    if asset.frames.count>1{warn("Only the first TIFF frame is used for an HTML <img>.")}
                    result.append(NSAttributedString(string:"\u{fffc}",attributes:attributes.merging([TextPDF.attachment:TextImage(asset.frames[0])]){_,new in new}));append("\n")
                }catch is CancellationError{throw CancellationError()}catch{warn(error.localizedDescription);append("[Image unavailable: \(display(values["alt"] ?? "see import report"))]\n")}
                if values["srcset"] != nil{warn("Responsive srcset is ignored; only the safe local src image is considered.")};continue
            }
            if block.contains(name){newline()}
            guard stack.count<128 else{throw TextPDF.error("HTML nesting exceeds 128 levels. Simplify the document.")}
            let previous=attributes
            if ["b","strong"].contains(name){attributes[.font]=NSFontManager.shared.convert(attributes[.font] as! NSFont,toHaveTrait:.boldFontMask)}
            if ["i","em"].contains(name){attributes[.font]=NSFontManager.shared.convert(attributes[.font] as! NSFont,toHaveTrait:.italicFontMask)}
            if name=="u"{attributes[.underlineStyle]=NSUnderlineStyle.single.rawValue}
            if name.hasPrefix("h"),let level=Int(name.dropFirst()),(1...6).contains(level){attributes[.font]=NSFont.boldSystemFont(ofSize:CGFloat(26-level*2))}
            if name=="font",let face=values["face"]{inspectFonts("font-family:"+face)}
            if name=="pre"{preformatted=true;attributes[.font]=NSFont.monospacedSystemFont(ofSize:12,weight:.regular)}
            if name=="li"{append("• ")}
            if name=="td" || name=="th"{append("  ");warn("HTML tables are rendered as sequential text cells, not a browser table layout.")}
            if name=="a",values["href"] != nil{warn("HTML links are rendered as text; navigation is not executed or embedded.")}
            var style=css[name] ?? ""
            for cls in (values["class"] ?? "").split(separator:" "){style+=";"+(css["."+cls] ?? "")}
            if let id=values["id"]{style+=";"+(css["#"+id] ?? "")};style+=";"+(values["style"] ?? "")
            if style.contains("url(") || style.contains("@import"){inspectCSS(style)}
            apply(style)
            let after=style.range(of:"(?:page-break-after|break-after)\\s*:\\s*(?:always|page)\\b",options:[.regularExpression,.caseInsensitive]) != nil
            stack.append((name,previous,after))
        }
        warn("Safe HTML supports text/paragraphs/headings/basic emphasis, lists, local images and basic alignment/color/break rules. Browser layout, web fonts, scripts, forms, background images and complex CSS are not reproduced.")
        return result
    }
}
