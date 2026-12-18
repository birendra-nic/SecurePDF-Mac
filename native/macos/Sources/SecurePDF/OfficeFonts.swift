import AppKit
import CoreText

struct OfficeFontStage:Sendable{
    let available:[String]
    let missing:[String]
    let protected:[ProtectedSource]
    let copiedFiles:Int
}

// Discover registered fonts AND local Office-private fonts. No font activation,
// installation, network fetch or persistent system registration is performed.
enum OfficeFonts{
    struct Face:Sendable{let url:URL;let aliases:Set<String>;let postscript:String}
    static func key(_ name:String)->String{
        String(String.UnicodeScalarView(name.folding(options:[.caseInsensitive,.widthInsensitive],locale:Locale(identifier:"en_US_POSIX")).unicodeScalars.filter{CharacterSet.alphanumerics.contains($0)}))
    }
    static func roots(home:URL=FileManager.default.homeDirectoryForCurrentUser)->[URL]{
        [home.appendingPathComponent("Library/Fonts"),URL(fileURLWithPath:"/Library/Fonts"),
         home.appendingPathComponent("Library/Group Containers/UBF8T346G9.Office/FontCache")]
        + ["Microsoft Word","Microsoft PowerPoint","Microsoft Excel","LibreOffice"].flatMap{name->[URL] in
            if name=="LibreOffice"{return [URL(fileURLWithPath:"/Applications/LibreOffice.app/Contents/Resources/fonts")]}
            return [URL(fileURLWithPath:"/Applications/\(name).app/Contents/Resources/DFonts"),home.appendingPathComponent("Applications/\(name).app/Contents/Resources/DFonts")]
        }
    }
    static func descriptors(_ descriptors:[CTFontDescriptor],url:URL)->[Face]{
        let legacy=legacyFamilies(url)
        return descriptors.compactMap{d in
            let names=[kCTFontNameAttribute,kCTFontDisplayNameAttribute].compactMap{CTFontDescriptorCopyAttribute(d,$0) as? String}
                + (legacy.isEmpty ? [CTFontDescriptorCopyAttribute(d,kCTFontFamilyNameAttribute) as? String].compactMap{$0}:legacy)
            var aliases=Set(names.map(key).filter{!$0.isEmpty})
            // CoreText groups legacy Office families such as Aptos Display
            // under typographic family Aptos. Keep their complete style set.
            if let ps=CTFontDescriptorCopyAttribute(d,kCTFontNameAttribute) as? String{
                let n=key(ps)
                for suffix in ["extrabolditalic","semibolditalic","bolditalic","lightitalic","regular","extrabold","semibold","italic","bold","light"] where n.hasSuffix(suffix) && n.count>suffix.count{
                    aliases.insert(String(n.dropLast(suffix.count)));break
                }
            }
            guard !aliases.isEmpty else{return nil}
            return Face(url:url,aliases:aliases,postscript:(CTFontDescriptorCopyAttribute(d,kCTFontNameAttribute) as? String) ?? names[0])
        }
    }
    // Office uses legacy family names (SFNT name ID 1), whereas CoreText may
    // group Aptos, Aptos Narrow and Aptos Display under typographic "Aptos".
    // Importing all three for a plain Aptos request makes weight/width lookup
    // ambiguous. Read names only; never rewrite or activate the font.
    static func legacyFamilies(_ url:URL)->[String]{
        guard let file=try? FileHandle(forReadingFrom:url) else{return []}
        defer{try? file.close()}
        guard let header=try? file.read(upToCount:16384) else{return []}
        let h=[UInt8](header)
        func u16(_ b:[UInt8],_ i:Int)->Int?{guard i>=0,i+2<=b.count else{return nil};return Int(b[i])<<8|Int(b[i+1])}
        func u32(_ b:[UInt8],_ i:Int)->Int?{guard let a=u16(b,i),let c=u16(b,i+2) else{return nil};return a<<16|c}
        // TTC descriptors can describe different faces: retain CoreText's
        // per-face names rather than applying the first face to every one.
        guard !h.starts(with:[0x74,0x74,0x63,0x66]),let count=u16(h,4),count<=512,12+count*16<=h.count else{return []}
        for i in 0..<count{
            let start=12+i*16
            guard h[start..<start+4].elementsEqual([0x6e,0x61,0x6d,0x65]),let offset=u32(h,start+8),let size=u32(h,start+12),size<=1024*1024 else{continue}
            guard (try? file.seek(toOffset:UInt64(offset))) != nil,let data=try? file.read(upToCount:size) else{return []}
            let b=[UInt8](data)
            guard let records=u16(b,2),let strings=u16(b,4),records<=4096,6+records*12<=b.count else{return []}
            var names=Set<String>()
            for j in 0..<records{
                let k=6+j*12
                guard u16(b,k+6)==1,let platform=u16(b,k),platform==0 || platform==3,let length=u16(b,k+8),let relative=u16(b,k+10),strings+relative+length<=b.count else{continue}
                if let name=String(data:Data(b[strings+relative..<strings+relative+length]),encoding:.utf16BigEndian),!name.isEmpty,name.count<=100{names.insert(name)}
            }
            return names.sorted()
        }
        return []
    }
    static func discover(cancellation:WorkCancellation,extraRoots:[URL]?=nil)throws->[Face]{
        var faces:[Face]=[],seen=Set<URL>(),count=0
        let collection=CTFontCollectionCreateFromAvailableFonts(nil)
        if let ds=CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor]{
            for d in ds{
                try cancellation.check()
                guard let url=CTFontDescriptorCopyAttribute(d,kCTFontURLAttribute) as? URL,!url.pathComponents.contains("PreviewFont") else{continue}
                // Keep all descriptors of a TTC; the later scan deduplicates URLs.
                faces+=descriptors([d],url:url.resolvingSymlinksInPath());seen.insert(url.resolvingSymlinksInPath())
            }
        }
        for root in extraRoots ?? roots(){
            try cancellation.check()
            // Preserve the Office cache fallback (some installed families exist
            // only there), but avoid enumerating absent/unreadable directories.
            guard FileManager.default.isReadableFile(atPath:root.path) else{continue}
            guard let it=FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.isRegularFileKey,.fileSizeKey],options:[.skipsHiddenFiles],errorHandler:{_,_ in true}) else{continue}
            while let url=it.nextObject() as? URL{
                try cancellation.check()
                if url.pathComponents.contains("PreviewFont"){it.skipDescendants();continue}
                guard ["ttf","otf","ttc","otc"].contains(url.pathExtension.lowercased()) else{continue}
                count+=1;guard count<=6000 else{throw DocumentError.preservation("The local font catalog is unusually large. Close unused font libraries and try again.")}
                let real=url.resolvingSymlinksInPath()
                guard seen.insert(real).inserted,let info=try? real.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey]),info.isRegularFile==true,let bytes=info.fileSize,bytes>0,bytes<=32*1024*1024 else{continue}
                faces += autoreleasepool{descriptors((CTFontManagerCreateFontDescriptorsFromURL(real as CFURL) as? [CTFontDescriptor]) ?? [],url:real)}
            }
        }
        // Registry/enumerator order varies between processes. Resolve duplicate
        // PostScript identities consistently, preferring complete app fonts to
        // Office preview/cache copies and variable-font named instances.
        return faces.sorted{
            func rank(_ face:Face)->Int{
                let p=face.url.path
                if p.hasPrefix("/System/") || p.hasPrefix("/Library/Fonts/"){return 0}
                if p.contains("/DFonts/"){return 1}
                if p.contains("/CloudFonts/"){return 2}
                return 3
            }
            let a=rank($0),b=rank($1)
            if a != b{return a<b}
            if $0.url.path != $1.url.path{return $0.url.path<$1.url.path}
            return $0.postscript<$1.postscript
        }
    }
    static func stage(_ requested:[String],in root:URL,cancellation:WorkCancellation,faces supplied:[Face]?=nil)throws->OfficeFontStage{
        let faces=try supplied ?? discover(cancellation:cancellation)
        let directory=root.appendingPathComponent("fonts");try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        var missing:[String]=[],available:[String]=[],used=Set<URL>(),postscript=Set<String>(),protection:[ProtectedSource]=[],total=0
        for name in Set(requested).sorted(){
            try cancellation.check();let normalized=key(name)
            guard !normalized.isEmpty else{continue}
            var matches=faces.filter{$0.aliases.contains(normalized)}
            // Registering both a variable file and static faces of the same
            // family gives Quartz/LibreOffice inconsistent synthetic weights.
            // Prefer installed static faces; retain variable-only families.
            let staticFaces=matches.filter{!isVariable($0.url)}
            if !staticFaces.isEmpty{matches=staticFaces}
            if matches.isEmpty{missing.append(name);continue}
            available.append(name)
            for face in matches{
                // Prefer already registered/local earlier faces over duplicate
                // Office app copies with the same PostScript identity.
                guard postscript.insert(key(face.postscript)).inserted else{continue}
                let path=face.url.resolvingSymlinksInPath().path
                if path.hasPrefix("/System/") || path.hasPrefix("/Library/Fonts/"){continue}
                guard used.insert(face.url).inserted else{continue}
                let source=try ProtectedSource(url:face.url)
                let size=(try face.url.resourceValues(forKeys:[.fileSizeKey])).fileSize ?? Int.max
                guard size<=32*1024*1024,used.count<=256,total+size<=128*1024*1024 else{throw DocumentError.preservation("This document needs an unusually large font set. Reduce unused font styles and try again.")}
                let target=directory.appendingPathComponent("font-\(used.count)."+face.url.pathExtension.lowercased())
                try FileManager.default.copyItem(at:face.url,to:target)
                try FileManager.default.setAttributes([.posixPermissions:0o400],ofItemAtPath:target.path)
                total+=size;protection.append(source)
            }
        }
        return OfficeFontStage(available:available,missing:missing,protected:protection,copiedFiles:used.count)
    }
    static func isVariable(_ url:URL)->Bool{
        guard let file=try? FileHandle(forReadingFrom:url) else{return false}
        defer{try? file.close()}
        guard let data=try? file.read(upToCount:16384) else{return false}
        let b=[UInt8](data)
        func u16(_ i:Int)->Int?{guard i>=0,i+2<=b.count else{return nil};return Int(b[i])<<8|Int(b[i+1])}
        func u32(_ i:Int)->Int?{guard let a=u16(i),let c=u16(i+2) else{return nil};return a<<16|c}
        var offset=0
        if b.starts(with:[0x74,0x74,0x63,0x66]){guard let first=u32(12) else{return false};offset=first}
        guard let count=u16(offset+4),count<=512,offset+12+count*16<=b.count else{return false}
        return (0..<count).contains{i in
            let start=offset+12+i*16
            return b[start..<start+4].elementsEqual([0x66,0x76,0x61,0x72])
        }
    }
}
