import SwiftUI
import AppKit

enum AppAppearance: String, CaseIterable {
    case system, light, dark

    static let key = "appAppearance"

    static func saved(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .system
    }

    var name: NSAppearance.Name? {
        switch self {
        case .system: return nil  // Keep inheriting future macOS appearance changes.
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

struct AppearancePicker: View {
    @AppStorage(AppAppearance.key) private var selection = AppAppearance.system

    var body: some View {
        HStack(spacing: 16) {
            ForEach(AppAppearance.allCases, id: \.self) { mode in
                let selected = selection == mode
                Button {
                    selection = mode
                } label: {
                    VStack(spacing: 8) {
                        preview(mode)
                            .frame(width: 72, height: 46)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.12)))
                            .overlay(RoundedRectangle(cornerRadius: 11).inset(by: -3)
                                .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
                        Text(mode.title).font(.system(size: 12, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .onChange(of: selection) { AppActivationPolicy.updateAppearance($0) }
    }

    private func preview(_ mode: AppAppearance) -> some View {
        ZStack {
            miniature(dark: mode == .dark)
            if mode == .system {
                miniature(dark: true).mask(HStack(spacing: 0) { Color.clear; Color.black })
            }
        }
        .accessibilityHidden(true)
    }

    // Use fixed swatches so both options stay recognizable in either appearance.
    private func miniature(dark: Bool) -> some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: dark ? [Color(white: 0.12), .indigo, .purple] :
                                           [.cyan, .blue.opacity(0.65), .pink.opacity(0.65)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RoundedRectangle(cornerRadius: 5)
                .fill(Color(white: dark ? 0.15 : 1))
                .frame(width: 56, height: 36)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 2) {
                            ForEach(0..<3) { _ in Circle().frame(width: 3, height: 3) }
                        }
                        Capsule().frame(width: 42, height: 3)
                        Capsule().frame(width: 24, height: 3)
                    }
                    .foregroundStyle(Color(white: dark ? 0.58 : 0.68))
                    .padding(5)
                }
                .offset(y: 5)
        }
    }
}
