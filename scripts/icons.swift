// アプリのアイコンを、カスタム SF Symbol として書き出す。形とルールはここだけに書く（ルールは SPEC.md の「アイコン」）。
//
// 使い方: swift scripts/icons.swift
//
// 24 四方のマス目に、太さ 2.6（medium のとき）の線で描く。線の中心は 3〜21 に置く（余白は 2 弱）。
// 足すときは icons に 1 行書き、Sources/Tendril/Icon.swift にも同じ名前を足す。
import AppKit

/// 点と、その角の丸み
typealias P = (CGFloat, CGFloat, CGFloat)
struct Icon {
    var lines = CGMutablePath(), fills = CGMutablePath()
    /// 線の太さの倍率。Push と Pull だけ、目立つよう太くする
    var scale: CGFloat = 1
}
func poly(_ p: [P], closed: Bool = false) -> CGPath {
    let m = CGMutablePath(), n = p.count
    func pt(_ i: Int) -> CGPoint { CGPoint(x: p[i % n].0, y: p[i % n].1) }
    if closed {
        m.move(to: CGPoint(x: (pt(n-1).x + pt(0).x)/2, y: (pt(n-1).y + pt(0).y)/2))
        for i in 0..<n { m.addArc(tangent1End: pt(i), tangent2End: pt(i+1), radius: p[i].2) }
        m.closeSubpath()
    } else {
        m.move(to: pt(0))
        for i in 1..<n-1 { m.addArc(tangent1End: pt(i), tangent2End: pt(i+1), radius: p[i].2) }
        m.addLine(to: pt(n-1))
    }
    return m
}
func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> CGPath { CGPath(ellipseIn: CGRect(x: x-r, y: y-r, width: 2*r, height: 2*r), transform: nil) }
func box(_ x: CGFloat, _ y: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ r: CGFloat) -> CGPath { poly([(x,y,r),(x2,y,r),(x2,y2,r),(x,y2,r)], closed: true) }
func arc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGPath {
    let m = CGMutablePath(); m.addArc(center: CGPoint(x: x, y: y), radius: r, startAngle: a * .pi/180, endAngle: b * .pi/180, clockwise: false); return m }
func icon(_ lines: [CGPath], dots: [CGPath] = [], scale: CGFloat = 1) -> Icon { var i = Icon(); i.scale = scale; lines.forEach { i.lines.addPath($0) }; dots.forEach { i.fills.addPath($0) }; return i }
let ring = circle(12,12,9)
func dot(_ x: CGFloat, _ y: CGFloat) -> CGPath { circle(x,y,1.5) }
let cloud = circle(7.25,14.75,4.25).union(circle(11.5,10.5,5.5)).union(circle(17,15,4)).union(CGPath(rect: CGRect(x: 7.25, y: 11.5, width: 9.75, height: 7.5), transform: nil))
let pinBody = poly([(8.5,3,1),(15.5,3,1),(15,9,1.5),(18.5,14.5,1),(5.5,14.5,1),(9,9,1.5)], closed: true)
let icons: [(String, Icon)] = [
 ("folder", icon([poly([(3,20,3),(21,20,3),(21,7,3),(12,7,1.5),(9.5,4,1.5),(3,4,3)], closed: true)])),
 ("worktree", icon([poly([(7,16,3),(21,16,3),(21,6.5,2.5),(14.5,6.5,1),(12.5,4,1.5),(7,4,2.5)], closed: true), poly([(3,8,0),(3,20,3),(17,20,0)])])),
 ("changes", icon([poly([(5,21,3),(19,21,3),(19,8,1.5),(14,3,1.5),(5,3,3)], closed: true), poly([(13.5,3.3,0),(13.5,8.5,1.5),(18.7,8.5,0)])],
                 dots: [poly([(13.5,3.3,0),(18.7,8.5,0),(13.5,8.5,1.5)], closed: true)])), // 折り目の中は、小さいとつぶれるので塗る
 ("branch", icon([circle(6,6,3), circle(6,18,3), circle(18,6,3), poly([(6,9,0),(6,12,0),(6,15,0)]), poly([(18,9,0),(18,12,3),(6,12,0)])])),
 ("commit", icon([circle(12,12,4), poly([(3,12,0),(5,12,0),(8,12,0)]), poly([(16,12,0),(18,12,0),(21,12,0)])])),
 ("cloud", icon([cloud])),
 ("stash", icon([box(3,4,21,20,4), poly([(3,13,0),(8,13,1),(9.5,16,1),(14.5,16,1),(16,13,1),(21,13,0)])])),
 ("tag", icon([poly([(3,3,2.5),(12,3,1.2),(21,12,2),(12,21,2),(3,12,1.2)], closed: true)], dots: [dot(8,8)])),
 ("pin", icon([pinBody, poly([(12,15,0),(12,18,0),(12,21,0)])], dots: [pinBody])),
 ("fetch", icon([arc(12,12,9,20,340), poly([(21,4,0),(21,9,1),(16,9,0)])])),
 ("push", icon([poly([(12,20,0),(12,12,0),(12,4,0)]), poly([(5.5,10.5,0),(12,4,0.5),(18.5,10.5,0)])], scale: 1.46)),
 ("pull", icon([poly([(12,4,0),(12,12,0),(12,20,0)]), poly([(5.5,13.5,0),(12,20,0.5),(18.5,13.5,0)])], scale: 1.46)),
 ("warning", icon([poly([(12,1.2,3),(22.8,20,3),(1.2,20,3)], closed: true), poly([(12,9,0),(12,11,0),(12,13,0)])], dots: [dot(12,16.4)])),
 ("done", icon([ring, poly([(8,12.3,0),(11,15.2,0.3),(16,9.4,0)])])),
 ("info", icon([ring, poly([(12,12,0),(12,14,0),(12,16,0)])], dots: [dot(12,8.2)])),
 ("progress", icon([ring], dots: [dot(8,12),dot(12,12),dot(16,12)])),
 ("remove", icon([ring, poly([(8,12,0),(12,12,0),(16,12,0)])])),
 ("person", icon([ring, circle(12,10,3), arc(12,20.5,5.5,193.3,346.7)])),
 ("chevron.right", icon([poly([(9,6,0),(15,12,0.5),(9,18,0)])])),
 ("chevron.down", icon([poly([(6,9,0),(12,15,0.5),(18,9,0)])])),
 ("checkmark", icon([poly([(4.5,12.5,0),(9.8,17.8,0.5),(19.5,6.8,0)])])),
 ("cross", icon([poly([(6,6,0),(12,12,0),(18,18,0)]), poly([(18,6,0),(12,12,0),(6,18,0)])])),
 ("running", icon([], dots: [circle(12,12,6)])),
 ("globe", icon([ring, poly([(3,12,0),(12,12,0),(21,12,0)]), CGPath(ellipseIn: CGRect(x: 8, y: 3, width: 8, height: 18), transform: nil)])),
 ("terminal", icon([box(3,4,21,20,4), poly([(7,9,0),(10,12,0.3),(7,15,0)]), poly([(13,15,0),(15,15,0),(17,15,0)])])),
]
/// SF Symbols と同じく、文字の太さに合わせて線の太さを変える
let weights: [(String, CGFloat)] = [("Regular",2.3),("Medium",2.6),("Semibold",2.9),("Bold",3.2)]
/// 線を、塗りの輪郭に変える（SF Symbols は塗りだけを受け付ける）
func outline(_ i: Icon, _ w: CGFloat) -> CGPath {
    var r = i.lines.isEmpty ? CGMutablePath() as CGPath : i.lines.copy(strokingWithWidth: w * i.scale, lineCap: .round, lineJoin: .round, miterLimit: 4).normalized(using: .winding)
    if !i.fills.isEmpty { r = r.union(i.fills, using: .winding) }
    return r
}
func d(_ p: CGPath) -> String {
    var s = ""; func f(_ q: CGPoint) -> String { String(format: "%.3f %.3f", q.x, q.y) }
    p.applyWithBlock { e in let q = e.pointee.points
        switch e.pointee.type {
        case .moveToPoint: s += "M\(f(q[0]))"; case .addLineToPoint: s += "L\(f(q[0]))"
        case .addQuadCurveToPoint: s += "Q\(f(q[0])) \(f(q[1]))"; case .addCurveToPoint: s += "C\(f(q[0])) \(f(q[1])) \(f(q[2]))"
        case .closeSubpath: s += "Z"; @unknown default: break } }
    return s
}
// SF Symbols のテンプレートの座標（100pt の文字、Medium の段）。24 四方のマス目を size に広げる
let cap = 1055.54, base = 1126.0, size = 116.0
/// 小・中・大の段の位置と倍率。1 つでも欠けると、imageScale(.small) やツールバー（大）で何も出なくなる
let scales = [("S",-430.0,0.79), ("M",0,1), ("L",430,1.29)]
let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "Sources/Tendril/Resources/Icons.xcassets")
let info = #"{"info":{"author":"xcode","version":1}"#
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
try (info + "}\n").write(to: out.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
for (name, i) in icons {
    var g = "", s = ""
    for (z, shift, scale) in scales {
        let side = size * scale, y = (cap+base)/2 + shift
        for (n,(w,sw)) in weights.enumerated() {
            let x = 500.0 + Double(n)*300
            for (edge, e) in [("left",x),("right",x+side)] {
                g += "<line id=\"\(edge)-margin-\(w)-\(z)\" style=\"fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;\" x1=\"\(e)\" x2=\"\(e)\" y1=\"\(1030.79+shift)\" y2=\"\(1150.12+shift)\"/>\n"
            }
            // 大文字の高さの中央にそろえる
            s += "<g id=\"\(w)-\(z)\" transform=\"matrix(\(side/24) 0 0 \(side/24) \(x) \(y-side/2))\"><path d=\"\(d(outline(i,sw)))\"/></g>\n"
        }
        for (kind,line) in [("Capline",cap),("Baseline",base)] {
            g += "<line id=\"\(kind)-\(z)\" style=\"fill:none;stroke:#27AAE1;stroke-width:0.5;opacity:1.0;\" x1=\"263\" x2=\"3036\" y1=\"\(line+shift)\" y2=\"\(line+shift)\"/>\n"
        }
    }
    let svg = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\" width=\"3300\" height=\"2200\">\n<g id=\"Notes\"><rect height=\"2200\" id=\"artboard\" style=\"fill:white;opacity:1\" width=\"3300\" x=\"0\" y=\"0\"/><text id=\"template-version\" style=\"stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;\" transform=\"matrix(1 0 0 1 3036 1933)\">Template v.3.0</text></g>\n<g id=\"Guides\">\n\(g)</g>\n<g id=\"Symbols\">\n\(s)</g>\n</svg>\n"
    let f = out.appending(path: "tendril.\(name).symbolset")
    try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
    try svg.write(to: f.appending(path: "tendril.\(name).svg"), atomically: true, encoding: .utf8)
    try (info + ",\"symbols\":[{\"filename\":\"tendril.\(name).svg\",\"idiom\":\"universal\"}]}\n").write(to: f.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
}
print("\(icons.count) 個のアイコンを書き出しました")
