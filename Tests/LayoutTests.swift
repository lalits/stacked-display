// Tests for Layout.swift. Run with ./test.sh (needs only the Xcode Command Line Tools).
import CoreGraphics
import Foundation

var failures = 0
func expect(_ got: CGRect, _ want: CGRect, _ what: String, line: UInt = #line) {
    if got != want { failures += 1; print("FAIL line \(line): \(what)\n  got  \(got)\n  want \(want)") }
}
func expect(_ got: CGSize, _ want: CGSize, _ what: String, line: UInt = #line) {
    if got != want { failures += 1; print("FAIL line \(line): \(what)\n  got  \(got)\n  want \(want)") }
}
func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
func canvas(_ rects: [String: CGRect]) -> CGSize { union(Array(rects.values)).size }

@main struct LayoutTests {
    static func main() {
        // union
        expect(union([]), .zero, "union of nothing is zero")
        expect(union([r(10, 20, 30, 40)]), r(10, 20, 30, 40), "union of one is itself")
        expect(union([r(0, 0, 1920, 1080), r(1920, 0, 1920, 1080)]), r(0, 0, 3840, 1080), "union side by side")

        // normalise: monitors sit to the right of and below the main screen
        let placed = normalise(["a": r(1512, 200, 1920, 1080), "b": r(3432, 200, 1920, 1080)])
        expect(placed["a"]!, r(0, 0, 1920, 1080), "normalise moves the first monitor to the origin")
        expect(placed["b"]!, r(1920, 0, 1920, 1080), "normalise keeps the second beside it")

        // normalise: monitors left of and above the main screen have negative coordinates
        let negative = normalise(["top": r(-1920, -2160, 1920, 1080), "bottom": r(-1920, -1080, 1920, 1080)])
        expect(negative["top"]!, r(0, 0, 1920, 1080), "normalise handles negative origins (top)")
        expect(negative["bottom"]!, r(0, 1080, 1920, 1080), "normalise handles negative origins (bottom)")

        // applyGap: no gap changes nothing
        let pair = ["a": r(0, 0, 1920, 1080), "b": r(1920, 0, 1920, 1080)]
        expect(applyGap(pair, gap: 0)["b"]!, pair["b"]!, "gap 0 leaves the layout alone")

        // applyGap: side by side
        let sideBySide = applyGap(pair, gap: 20)
        expect(sideBySide["a"]!, r(0, 0, 1920, 1080), "side by side: left monitor stays")
        expect(sideBySide["b"]!, r(1940, 0, 1920, 1080), "side by side: right monitor moves one gap")
        expect(canvas(sideBySide), CGSize(width: 3860, height: 1080), "side by side: canvas grows by one gap")

        // applyGap: stacked
        let stacked = applyGap(["top": r(0, 0, 1920, 1080), "bottom": r(0, 1080, 1920, 1080)], gap: 30)
        expect(stacked["top"]!, r(0, 0, 1920, 1080), "stacked: top monitor stays")
        expect(stacked["bottom"]!, r(0, 1110, 1920, 1080), "stacked: bottom monitor moves one gap")
        expect(canvas(stacked), CGSize(width: 1920, height: 2190), "stacked: canvas grows by one gap")

        // applyGap: three in a row, the third crosses two bezels
        let row = applyGap(["a": r(0, 0, 1000, 800), "b": r(1000, 0, 1000, 800), "c": r(2000, 0, 1000, 800)], gap: 10)
        expect(row["b"]!, r(1010, 0, 1000, 800), "row of three: middle moves one gap")
        expect(row["c"]!, r(2020, 0, 1000, 800), "row of three: last moves two gaps")

        // applyGap: two by two grid
        let grid = applyGap(["tl": r(0, 0, 1000, 800), "tr": r(1000, 0, 1000, 800),
                             "bl": r(0, 800, 1000, 800), "br": r(1000, 800, 1000, 800)], gap: 10)
        expect(grid["tl"]!, r(0, 0, 1000, 800), "grid: top left stays")
        expect(grid["tr"]!, r(1010, 0, 1000, 800), "grid: top right moves across")
        expect(grid["bl"]!, r(0, 810, 1000, 800), "grid: bottom left moves down")
        expect(grid["br"]!, r(1010, 810, 1000, 800), "grid: bottom right moves both ways")
        expect(canvas(grid), CGSize(width: 2010, height: 1610), "grid: canvas grows by one gap each way")

        // sliceFrame: the layer is the full canvas, shifted so this monitor's part shows
        let tall = CGSize(width: 1920, height: 2160)
        expect(sliceFrame(rel: r(0, 0, 1920, 1080), canvas: tall), r(0, -1080, 1920, 2160), "slice for the top monitor of a stack")
        expect(sliceFrame(rel: r(0, 1080, 1920, 1080), canvas: tall), r(0, 0, 1920, 2160), "slice for the bottom monitor of a stack")
        let wide = CGSize(width: 3840, height: 1080)
        expect(sliceFrame(rel: r(1920, 0, 1920, 1080), canvas: wide), r(-1920, 0, 3840, 1080), "slice for the right monitor of a pair")

        if failures > 0 { print("\(failures) test(s) failed"); exit(1) }
        print("all layout tests passed")
    }
}
