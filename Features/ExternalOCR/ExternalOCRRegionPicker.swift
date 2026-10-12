import SwiftUI

struct ExternalOCRRegionPicker: View {
    let image: CGImage
    let onSelect: (CGRect?) -> Void
    let onCancel: () -> Void
    @State private var selection: CGRect?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose OCR Region").font(.title2.bold())
            Text("Drag over the text area to exclude window controls.").foregroundStyle(.secondary)
            GeometryReader { geometry in
                let imageRect = fittedImageRect(in: geometry.size)
                ZStack(alignment: .topLeading) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .frame(width: imageRect.width, height: imageRect.height)
                        .position(x: imageRect.midX, y: imageRect.midY)
                    if let selection {
                        Rectangle().stroke(.red, lineWidth: 2)
                            .frame(width: selection.width * imageRect.width, height: selection.height * imageRect.height)
                            .position(x: imageRect.minX + selection.midX * imageRect.width,
                                      y: imageRect.minY + selection.midY * imageRect.height)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard imageRect.contains(value.startLocation) else { return }
                        selection = ExternalOCRRegionGeometry.normalizedRect(from: value.startLocation, to: value.location, imageRect: imageRect)
                    })
            }
            .frame(minHeight: 300, idealHeight: 480)
            HStack {
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Use Entire Window") { onSelect(nil) }
                Button("Use Selected Region") { onSelect(selection) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!validSelection)
            }
        }
        .padding(24)
        .frame(minWidth: 620, idealWidth: 800, minHeight: 440, idealHeight: 640)
    }

    private var validSelection: Bool {
        guard let selection else { return false }
        return (try? ExternalOCRRegionGeometry.crop(image: image, screenFrame: CGRect(x: 0, y: 0, width: image.width, height: image.height), normalizedRect: selection)) != nil
    }

    private func fittedImageRect(in size: CGSize) -> CGRect {
        let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }
}
