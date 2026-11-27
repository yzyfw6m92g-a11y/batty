// swiftc -parse-as-library -D WIDGET_PREVIEW Sources/BatteryWidget/BatteryWidget.swift tools/widget-preview.swift
import SwiftUI
import WidgetKit

@main
struct Preview {
    @MainActor static func main() async {
        let out = CommandLine.arguments.dropFirst().first ?? "widget-preview.png"
        let live = CommandLine.arguments.contains("--live")
        let rows = live ? await Source.load() : Source.sampleRows
        let entry = Entry(date: .now, rows: rows)
        let bg = Color(red: 0x0B / 255, green: 0x0B / 255, blue: 0x0C / 255)
        func tile(_ family: WidgetFamily, _ w: CGFloat, _ h: CGFloat) -> some View {
            WidgetView(entry: entry, familyOverride: family)
                .padding(16)
                .frame(width: w, height: h)
                .background(bg)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.white.opacity(0.06)))
        }
        let canvas = HStack(alignment: .top, spacing: 28) {
            tile(.systemSmall, 170, 170)
            tile(.systemMedium, 364, 170)
            tile(.systemLarge, 364, 382)
        }
        .padding(36)
        .background(LinearGradient(colors: [Color(red: 0.11, green: 0.17, blue: 0.23), Color(red: 0.04, green: 0.07, blue: 0.13), Color(red: 0.16, green: 0.12, blue: 0.21)], startPoint: .topLeading, endPoint: .bottomTrailing))
        .environment(\.colorScheme, .dark)
        let r = ImageRenderer(content: canvas)
        r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: out))
            print("wrote \(out)")
        }
    }
}
