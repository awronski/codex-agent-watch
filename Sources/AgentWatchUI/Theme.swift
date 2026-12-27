import SwiftUI

enum Palette {
    static let blue = Color(red: 0.18, green: 0.29, blue: 0.88)
    static let green = Color(red: 0.10, green: 0.72, blue: 0.22)
    static let amber = Color(red: 0.96, green: 0.61, blue: 0.07)
    static let rule = Color(nsColor: .separatorColor)
    static let selection = Color.indigo.opacity(0.16)
}

extension Palette {
    static let accent = Color(light: blue, dark: Color(red: 0.58, green: 0.67, blue: 1.0))
    static let sidebar = Color(
        light: Color(red: 0.926, green: 0.94, blue: 0.966),
        dark: Color(red: 0.125, green: 0.136, blue: 0.17)
    )
    static let surface = Color(light: Color.white, dark: Color(red: 0.10, green: 0.105, blue: 0.124))
    static let subdued = Color(light: Color(white: 0.34), dark: Color(white: 0.76))
    static let hover = Color.primary.opacity(0.045)
    static let selected = Color(light: Color(red: 0.765, green: 0.825, blue: 1), dark: .indigo.opacity(0.43))
}

extension Color {
    init(light: Color, dark: Color) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(dark) : NSColor(light)
        })
    }
}
