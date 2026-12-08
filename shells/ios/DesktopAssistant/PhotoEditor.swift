import SwiftUI
import UIKit

enum PhotoCropRatio: String, CaseIterable, Identifiable {
    case original = "原图"
    case square = "1:1"
    case fourThree = "4:3"
    case threeFour = "3:4"

    var id: String { rawValue }

    var value: CGFloat? {
        switch self {
        case .original: return nil
        case .square: return 1
        case .fourThree: return 4.0 / 3.0
        case .threeFour: return 3.0 / 4.0
        }
    }
}

struct PhotoEditorView: View {
    let source: UIImage
    var onCancel: () -> Void
    var onDone: (UIImage) -> Void

    @State private var quarterTurns = 0
    @State private var ratio: PhotoCropRatio = .original

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Spacer(minLength: 0)

                Image(uiImage: rendered())
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 12)

                HStack(spacing: 10) {
                    Button {
                        quarterTurns = (quarterTurns + 3) % 4
                    } label: {
                        Label("左转", systemImage: "rotate.left")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        quarterTurns = (quarterTurns + 1) % 4
                    } label: {
                        Label("右转", systemImage: "rotate.right")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        quarterTurns = 0
                        ratio = .original
                    } label: {
                        Label("还原", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                }

                Picker("裁剪比例", selection: $ratio) {
                    ForEach(PhotoCropRatio.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .navigationTitle("编辑照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { onDone(rendered()) }
                }
            }
        }
    }

    private func rendered() -> UIImage {
        var image = source.normalizedImage()
        if quarterTurns != 0 {
            image = image.rotated(quarterTurns: quarterTurns)
        }
        if let value = ratio.value {
            image = image.centerCropped(aspect: value)
        }
        return image
    }
}

extension UIImage {
    func normalizedImage() -> UIImage {
        if imageOrientation == .up { return self }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func rotated(quarterTurns: Int) -> UIImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0 else { return self }

        let radians = CGFloat(turns) * .pi / 2
        let newSize = turns % 2 == 0
            ? size
            : CGSize(width: size.height, height: size.width)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale

        return UIGraphicsImageRenderer(size: newSize, format: format).image { context in
            let cg = context.cgContext
            cg.translateBy(x: newSize.width / 2, y: newSize.height / 2)
            cg.rotate(by: radians)
            draw(in: CGRect(
                x: -size.width / 2,
                y: -size.height / 2,
                width: size.width,
                height: size.height
            ))
        }
    }

    func centerCropped(aspect: CGFloat) -> UIImage {
        guard aspect > 0, let cg = cgImage else { return self }
        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        let current = width / height

        let cropRect: CGRect
        if current > aspect {
            let targetWidth = height * aspect
            cropRect = CGRect(x: (width - targetWidth) / 2, y: 0, width: targetWidth, height: height)
        } else {
            let targetHeight = width / aspect
            cropRect = CGRect(x: 0, y: (height - targetHeight) / 2, width: width, height: targetHeight)
        }

        guard let cropped = cg.cropping(to: cropRect.integral) else { return self }
        return UIImage(cgImage: cropped, scale: scale, orientation: .up)
    }
}