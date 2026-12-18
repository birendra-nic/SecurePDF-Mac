import Foundation

struct SplitOutput:Equatable,Sendable {
    let filename:String
    let positions:[Int]
}
struct SplitPlan:Equatable,Sendable {
    let outputs:[SplitOutput]
    var pageCount:Int {outputs.reduce(0){$0+$1.positions.count}}
    static func individual(_ positions:[Int],stem:String,count:Int) throws -> SplitPlan {
        try validate(positions,count:count)
        let names=SplitCoordinator.filenames(stem:safeStem(stem),positions:positions,pageCount:count)
        return SplitPlan(outputs:zip(names,positions).map{SplitOutput(filename:$0.0,positions:[$0.1])})
    }
    static func every(_ n:Int,positions:[Int],stem:String,count:Int) throws -> SplitPlan {
        try validate(positions,count:count)
        guard n>0,n<=count else {throw PageRangeError(reason:"Enter a group size from 1 to \(count).",limit:count)}
        let groups=stride(from:0,to:positions.count,by:n).map{Array(positions[$0..<min($0+n,positions.count)])}
        return parts(groups,stem:stem)
    }
    // A semicolon separates output PDFs; commas/hyphens retain strict PageRanges semantics.
    static func ranges(_ text:String,stem:String,count:Int) throws -> SplitPlan {
        guard text.utf8.count<=16384 else {throw PageRangeError(reason:"Range input is too long (maximum 16 KiB).",limit:count)}
        let tokens=text.components(separatedBy:";")
        guard tokens.count<=count else {throw PageRangeError(reason:"Use at most \(count) non-overlapping output groups.",limit:count)}
        let groups=try tokens.map{try PageRanges.parse($0,count:count)}
        var used=Set<Int>()
        for group in groups {
            guard used.isDisjoint(with:group) else {throw PageRangeError(reason:"Output ranges overlap. Put each page in only one range group.",limit:count)}
            used.formUnion(group)
        }
        return parts(groups.sorted{$0[0]<$1[0]},stem:stem)
    }
    static func validate(_ positions:[Int],count:Int) throws {
        guard count>0,!positions.isEmpty,positions==Array(Set(positions)).sorted(),positions.allSatisfy({$0>0 && $0<=count}) else {throw DocumentError.invalidCommand}
    }
    func validate(count:Int) throws {
        guard !outputs.isEmpty,outputs.count<=1000,Set(outputs.map(\.filename)).count==outputs.count else {throw DocumentError.invalidCommand}
        var seen=Set<Int>()
        for output in outputs {
            try Self.validate(output.positions,count:count)
            let name=output.filename
            guard !name.isEmpty,name.utf8.count<=240,!name.unicodeScalars.contains(where:{$0.value<32}),!name.contains("/"),!name.contains(":"),!name.contains("\\"),name.hasSuffix(".pdf"),!name.hasPrefix("."),seen.isDisjoint(with:output.positions) else {throw DocumentError.invalidCommand}
            seen.formUnion(output.positions)
        }
    }
    private static func parts(_ groups:[[Int]],stem:String) -> SplitPlan {
        let name=safeStem(stem),width=max(4,String(groups.count).count)
        return SplitPlan(outputs:groups.enumerated().map{SplitOutput(filename:"\(name)_part-\(String(format:"%0*d",width,$0.offset+1)).pdf",positions:$0.element)})
    }
    private static func safeStem(_ stem:String)->String {
        let value=stem.unicodeScalars.map{$0.value<32 ? "_":String($0)}.joined().replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:":",with:"_").replacingOccurrences(of:"\\",with:"_")
        var result=""
        for character in value where result.utf8.count+String(character).utf8.count<=160 {result.append(character)}
        return result.isEmpty || result.hasPrefix(".") ? "document":result
    }
}
