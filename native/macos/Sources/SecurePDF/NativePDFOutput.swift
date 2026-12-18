import Foundation

// Compatibility repair ONLY for freshly serialized Core Graphics/PDFKit
// stages, never originals, input snapshots or unmodified byte-copy exports. This SDK emits unused reserved xref slots
// as offset-zero "in use" entries. Mark them free without moving any PDF object,
// changing streams/fonts, or touching valid entries. Reopen/render follows.
enum NativePDFOutput {
    @discardableResult static func repairReservedSlots(_ url:URL,onlyIfSupported:Bool=false)throws->Int {
        func unsupported(_ reason:String)throws->Int{if onlyIfSupported{return 0};throw TextPDF.error(reason)}
        let handle=try FileHandle(forUpdating:url);defer{try? handle.close()}
        let size=try handle.seekToEnd();guard size<=104857600 else{return try unsupported("Created PDF exceeds 100 MiB. Use a smaller input.")}
        try handle.seek(toOffset:size>2048 ? size-2048:0)
        // A PDF tail can include UTF-16 note strings or compressed stream bytes.
        // Search startxref using a lossless byte-to-scalar projection; decoding
        // arbitrary binary as UTF-8 trips strict runtime encoding diagnostics.
        let tail=String(String.UnicodeScalarView((try handle.readToEnd() ?? Data()).map{UnicodeScalar(UInt32($0))!}))
        let re=try NSRegularExpression(pattern:"startxref\\s+([0-9]+)\\s+%%EOF\\s*$")
        guard let match=re.firstMatch(in:tail,range:NSRange(tail.startIndex...,in:tail)),let offset=UInt64((tail as NSString).substring(with:match.range(at:1))),offset<size,size-offset<=2*1024*1024 else{return try unsupported("Native PDF cross-reference verification failed. No destination was replaced.")}
        try handle.seek(toOffset:offset)
        let bytes=try handle.readToEnd() ?? Data()
        guard let table=String(data:bytes,encoding:.ascii) else{return try unsupported("Unsupported native PDF cross-reference format.")}
        let lines=table.components(separatedBy:"\n")
        guard lines.count>3,lines[0]=="xref",lines[1].hasPrefix("0 "),let count=Int(lines[1].dropFirst(2)),count>0,count<=100000,lines.count>count+2 else{return try unsupported("Unsupported native PDF cross-reference format.")}
        var entries:[(UInt64,Int,String)]=[],reserved=0
        for index in 0..<count{
            let line=lines[index+2],fields=line.split(separator:" ")
            guard line.utf8.count==19,fields.count==3,let position=UInt64(fields[0]),let generation=Int(fields[1]),generation<=65535,["f","n"].contains(String(fields[2])) else{return try unsupported("Native PDF cross-reference entries failed validation.")}
            let flag=String(fields[2]);if index>0,position==0,flag=="n"{reserved+=1;entries.append((0,generation,"f"))}else{entries.append((position,generation,flag))}
        }
        guard reserved>0 else{return 0}
        guard entries[0].2=="f" else{return try unsupported("Native PDF free-list validation failed.")}
        let free=entries.indices.filter{entries[$0].2=="f"}
        for (index,id) in free.enumerated(){entries[id].0=index+1<free.count ? UInt64(free[index+1]):0}
        var replacement=""
        for entry in entries{replacement+=String(format:"%010llu %05d %@ \n",entry.0,entry.1,entry.2)}
        guard replacement.utf8.count==count*20 else{return try unsupported("Native PDF cross-reference size changed.")}
        try handle.seek(toOffset:offset+UInt64(lines[0].utf8.count+lines[1].utf8.count+2));try handle.write(contentsOf:Data(replacement.utf8))
        return reserved
    }
}
