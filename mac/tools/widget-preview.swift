// Renders the desktop widget in every style and size to a PNG, offscreen.
// swiftc -parse-as-library -D WIDGET_PREVIEW Sources/BatteryWidget/BatteryWidget.swift tools/widget-preview.swift -o widget-preview
//   ./widget-preview out.png [--live]
//
// Rows: full colour (Batron's dark card); then the Liquid Glass styles, where macOS repaints the
// widget in one colour keeping only opacity: clear on a dark wallpaper, tinted, and clear on a
// light wallpaper. Offscreen renders can't run the system's own glass pass, so the glass tiles
// are drawn the way it treats them: content in one colour, frosted background.
import SwiftUI
import WidgetKit

@main
struct Preview {
    @MainActor static func main() async {
        let out = CommandLine.arguments.dropFirst().first ?? "widget-preview.png"
        let live = CommandLine.arguments.contains("--live")
        let rows = live ? await Source.load() : Source.sampleRows
        let entry = Entry(date: .now, rows: rows)
        let card = Color(red: 0x0B / 255, green: 0x0B / 255, blue: 0x0C / 255)

        func tile(_ family: WidgetFamily, _ w: CGFloat, _ h: CGFloat, glass: Bool, light: Bool) -> some View {
            WidgetView(entry: entry, familyOverride: family)
                .environment(\.widgetRenderingMode, glass ? .accented : .fullColor)
                .environment(\.colorScheme, light ? .light : .dark)
                .padding(16)
                .frame(width: w, height: h)
                .background(glass ? AnyShapeStyle(Color.white.opacity(light ? 0.35 : 0.10)) : AnyShapeStyle(card))
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(.white.opacity(glass ? 0.25 : 0.06), lineWidth: glass ? 1 : 1))
        }
        func row(_ title: String, glass: Bool, light: Bool, wallpaper: [Color]) -> some View {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(light ? .black : .white)
                HStack(alignment: .top, spacing: 28) {
                    tile(.systemSmall, 170, 170, glass: glass, light: light)
                    tile(.systemMedium, 364, 170, glass: glass, light: light)
                    tile(.systemLarge, 364, 382, glass: glass, light: light)
                }
            }
            .padding(28)
            .background(LinearGradient(colors: wallpaper, startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        let dark = [Color(red: 0.05, green: 0.12, blue: 0.22), Color(red: 0.02, green: 0.04, blue: 0.09), Color(red: 0.10, green: 0.18, blue: 0.30)]
        let light = [Color(red: 0.93, green: 0.88, blue: 0.80), Color(red: 0.78, green: 0.86, blue: 0.93), Color(red: 0.97, green: 0.95, blue: 0.90)]

        func render(_ view: some View, to path: String) {
            let r = ImageRenderer(content: view)
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                print("wrote \(path)")
            }
        }
        previewAccent = nil
        let first = VStack(spacing: 0) {
            row("Full colour", glass: false, light: false, wallpaper: dark)
            row("Clear (Liquid Glass), dark wallpaper", glass: true, light: false, wallpaper: dark)
        }
        render(first, to: out)
        previewAccent = Color(red: 1.0, green: 0.62, blue: 0.25)
        render(row("Tinted (Liquid Glass, orange tint)", glass: true, light: false, wallpaper: dark),
               to: out.replacingOccurrences(of: ".png", with: "-tinted.png"))
        previewAccent = nil
        render(row("Clear (Liquid Glass), light wallpaper", glass: true, light: true, wallpaper: light),
               to: out.replacingOccurrences(of: ".png", with: "-light.png"))
    }
}
