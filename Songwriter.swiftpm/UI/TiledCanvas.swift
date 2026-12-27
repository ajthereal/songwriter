import SwiftUI

/// A Canvas split into fixed-width tiles, so a very wide drawing (a long song at high zoom) never needs
/// one huge picture, which can exceed the GPU's texture size and fail to draw. The drawing closure
/// works in the coordinates of the full width; it gets the x range of the tile being drawn and should
/// skip anything outside it.
struct TiledCanvas: View {
    var width: CGFloat
    var tileWidth: CGFloat = 1024
    var draw: (inout GraphicsContext, CGSize, ClosedRange<CGFloat>) -> Void

    var body: some View {
        let w = max(0, width)
        let count = max(1, Int(ceil(w / tileWidth)))
        HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { i in
                let x0 = CGFloat(i) * tileWidth
                let tw = max(0, min(tileWidth, w - x0))
                Canvas { ctx, size in
                    ctx.translateBy(x: -x0, y: 0)
                    draw(&ctx, CGSize(width: w, height: size.height), x0...(x0 + tw))
                }
                .frame(width: tw)
            }
        }
        .frame(width: w, alignment: .leading)
    }
}
