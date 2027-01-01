import SealedSealCore
import SwiftUI

/// The colored picture of a folder, or of a file without a thumbnail. Drawn for this app, in a square of 36 units.
enum ItemIcon: CaseIterable {
    case folder, picture, video, pdf, document, archive, sound, other

    init(_ entry: CatalogEntry) {
        self =
            switch entry.kind {
            case .folder: .folder
            case .photo: .picture
            case .video: .video
            case .pdf: .pdf
            case .text: .document
            case .other: Self(FileSort(forFilename: entry.name))
            }
    }

    init(_ sort: FileSort) {
        self =
            switch sort {
            case .picture: .picture
            case .video: .video
            case .sound: .sound
            case .archive: .archive
            case .document: .document
            case .other: .other
            }
    }

    /// The part of the square that is drawn. The longer side is the same for folders and files.
    private var bounds: CGRect {
        self == .folder ? CGRect(x: 2, y: 6, width: 32, height: 24) : CGRect(x: 6.3, y: 2, width: 23.7, height: 32)
    }

    /// The size without any margin, when the longer side is `side`.
    func size(side: CGFloat) -> CGSize {
        let scale = side / max(bounds.width, bounds.height)
        return CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    func draw(in context: GraphicsContext, size: CGSize, isContrastIncreased: Bool) {
        var context = context
        context.scaleBy(x: size.width / bounds.width, y: size.height / bounds.height)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        typealias Colors = Theme.ItemIcons
        func fill(_ path: Path, _ gradient: Gradient) {
            let box = path.boundingRect
            context.fill(
                path,
                with: .linearGradient(
                    gradient, startPoint: CGPoint(x: 0, y: box.minY), endPoint: CGPoint(x: 0, y: box.maxY)))
        }
        if self == .folder {
            fill(Self.folderBack, Colors.folderBack)
            fill(Self.folderFront, Colors.folderFront)
            context.stroke(
                Self.folderEdge, with: .color(Colors.folderEdge), style: StrokeStyle(lineWidth: 0.8, lineCap: .round))
        } else {
            fill(Self.sheet, Colors.sheet)
            fill(Self.corner, Colors.folderFront)
            let color = isContrastIncreased ? Colors.signWithIncreasedContrast : Colors.sign
            if let filled = filledSign { context.fill(filled, with: .color(color)) }
            if let lines = lineSign {
                let width = self == .pdf ? 1.5 : 1.8
                context.stroke(
                    lines, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private var filledSign: Path? {
        switch self {
        case .archive: Self.zip
        case .sound: Self.note
        case .picture: Self.landscape
        case .video: Self.play
        case .other: Self.dots
        case .folder, .document, .pdf: nil
        }
    }

    private var lineSign: Path? {
        switch self {
        case .document: Self.textLines
        case .pdf: Self.pdfLetters
        default: nil
        }
    }
}

// MARK: Shapes

extension ItemIcon {
    private static let folderBack = Path { path in
        path.move(to: CGPoint(x: 2, y: 24))
        path.addLine(to: CGPoint(x: 2, y: 9.2))
        path.addArc(tangent1End: CGPoint(x: 2, y: 6), tangent2End: CGPoint(x: 5.2, y: 6), radius: 3.2)
        path.addLine(to: CGPoint(x: 12.5, y: 6))
        path.addCurve(
            to: CGPoint(x: 14.8, y: 6.9), control1: CGPoint(x: 13.4, y: 6), control2: CGPoint(x: 14.2, y: 6.3))
        path.addLine(to: CGPoint(x: 16.7, y: 8.6))
        path.addCurve(
            to: CGPoint(x: 18.2, y: 9.2), control1: CGPoint(x: 17.1, y: 9), control2: CGPoint(x: 17.6, y: 9.2))
        path.addLine(to: CGPoint(x: 30.8, y: 9.2))
        path.addArc(tangent1End: CGPoint(x: 34, y: 9.2), tangent2End: CGPoint(x: 34, y: 12.4), radius: 3.2)
        path.addLine(to: CGPoint(x: 34, y: 24))
        path.closeSubpath()
    }

    private static let folderFront = Path(
        roundedRect: CGRect(x: 2, y: 12, width: 32, height: 18), cornerRadius: 3.2, style: .circular)

    private static let folderEdge = line(from: CGPoint(x: 5.2, y: 12.5), to: CGPoint(x: 30.8, y: 12.5))

    private static let sheet = Path { path in
        path.move(to: CGPoint(x: 9.5, y: 2))
        path.addLine(to: CGPoint(x: 20.5, y: 2))
        path.addLine(to: CGPoint(x: 30, y: 11.5))
        path.addArc(tangent1End: CGPoint(x: 30, y: 34), tangent2End: CGPoint(x: 26.8, y: 34), radius: 3.2)
        path.addArc(tangent1End: CGPoint(x: 6.3, y: 34), tangent2End: CGPoint(x: 6.3, y: 30.8), radius: 3.2)
        path.addArc(tangent1End: CGPoint(x: 6.3, y: 2), tangent2End: CGPoint(x: 9.5, y: 2), radius: 3.2)
        path.closeSubpath()
    }

    private static let corner = Path { path in
        path.move(to: CGPoint(x: 20.5, y: 2))
        path.addLine(to: CGPoint(x: 30, y: 11.5))
        path.addArc(tangent1End: CGPoint(x: 20.5, y: 11.5), tangent2End: CGPoint(x: 20.5, y: 8.7), radius: 2.8)
        path.closeSubpath()
    }

    private static let textLines = Path { path in
        for (height, end) in [(16.5, 24.0), (20.5, 24), (24.5, 19.5)] {
            path.addPath(line(from: CGPoint(x: 12, y: height), to: CGPoint(x: end, y: height)))
        }
    }

    private static let zip = Path { path in
        for (index, top) in [13, 15.2, 17.4, 19.6].enumerated() {
            path.addRect(CGRect(x: index.isMultiple(of: 2) ? 15 : 18, y: top, width: 3, height: 2.2))
        }
        path.addRoundedRect(
            in: CGRect(x: 15, y: 22.6, width: 6, height: 5.4), cornerSize: CGSize(width: 1.2, height: 1.2))
    }

    private static let note = circle(at: CGPoint(x: 14.3, y: 25.3), radius: 2.5)
        .union(circle(at: CGPoint(x: 22.3, y: 23.5), radius: 2.5))
        .union(
            polygon([
                (15.3, 25.3), (15.3, 16.2), (24.8, 14), (24.8, 23.5), (23.1, 23.5), (23.1, 17.9), (17, 19.3),
                (17, 25.3),
            ]))

    private static let dots = Path { path in
        for center in [13.0, 18, 23] { path.addPath(circle(at: CGPoint(x: center, y: 21.5), radius: 1.7)) }
    }

    private static let landscape = circle(at: CGPoint(x: 13.6, y: 16.4), radius: 1.8)
        .union(polygon([(10.4, 27), (15.6, 19.8), (18.7, 24), (21, 21.2), (25.8, 27)]))

    private static let play = polygon([(14.3, 15.6), (24, 21.4), (14.3, 27.2)])

    private static let pdfLetters = Path { path in
        path.move(to: CGPoint(x: 11, y: 25))
        path.addLine(to: CGPoint(x: 11, y: 18))
        path.addLine(to: CGPoint(x: 12.4, y: 18))
        path.addArc(
            center: CGPoint(x: 12.4, y: 19.9), radius: 1.9, startAngle: .degrees(-90), endAngle: .degrees(90),
            clockwise: false)
        path.addLine(to: CGPoint(x: 11, y: 21.8))

        path.move(to: CGPoint(x: 16.7, y: 18))
        path.addCurve(
            to: CGPoint(x: 16.7, y: 25), control1: CGPoint(x: 21.2, y: 18), control2: CGPoint(x: 21.2, y: 25))
        path.closeSubpath()

        path.move(to: CGPoint(x: 22.6, y: 25))
        path.addLine(to: CGPoint(x: 22.6, y: 18))
        path.addLine(to: CGPoint(x: 25.6, y: 18))
        path.move(to: CGPoint(x: 22.6, y: 21.4))
        path.addLine(to: CGPoint(x: 25, y: 21.4))
    }

    private static func line(from start: CGPoint, to end: CGPoint) -> Path {
        Path { path in
            path.move(to: start)
            path.addLine(to: end)
        }
    }

    private static func circle(at center: CGPoint, radius: Double) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
    }

    private static func polygon(_ points: [(Double, Double)]) -> Path {
        Path { path in
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
        }
    }
}

/// An icon without margins, so its edges are where the ones of a thumbnail would be. VoiceOver does not read it: the
/// name and the type are always next to it.
struct ItemIconView: View {
    let icon: ItemIcon
    /// The longer side.
    let side: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let size = icon.size(side: side)
        Canvas { context, size in
            icon.draw(in: context, size: size, isContrastIncreased: contrast == .increased)
        }
        .frame(width: size.width, height: size.height)
        .accessibilityHidden(true)
    }
}
