import SwiftUI

enum ModelCardBadge: Equatable {
    case active
    case downloaded

    var title: String {
        switch self {
        case .active: "Active"
        case .downloaded: "Downloaded"
        }
    }
}

/// One model in Settings, laid out like the Mac's model cards: logo, name and
/// size, a one-line description, languages, credits, a status badge, then the
/// card's own controls.
struct ModelCard<Logo: View, Controls: View>: View {
    let title: String
    var size: String?
    let description: String
    var languages: [String] = []
    var languagesNote: String?
    var credits: String?
    var badge: ModelCardBadge?
    @ViewBuilder var logo: Logo
    /// A family card's Variant menu, a full-width row under the heading.
    var variantPicker: (() -> AnyView)?
    @ViewBuilder var controls: Controls
    @State private var isLanguageListExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                logo
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    heading
                    Text(description)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if let badge {
                    badgeView(badge)
                }
            }
            variantPicker?()
            languageList
            if let credits {
                Text(LocalizedStringKey(credits))
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .tint(MuesliTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            controls
        }
        .padding(MuesliTheme.spacing16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerLarge, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerLarge, style: .continuous)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
    }

    /// The name and size share a line and wrap together on narrow screens.
    private var heading: some View {
        var text = Text(title)
            .font(MuesliTheme.headline())
            .foregroundColor(MuesliTheme.textPrimary)
        if let size {
            text = text + Text("  " + size)
                .font(MuesliTheme.caption())
                .foregroundColor(MuesliTheme.textTertiary)
        }
        return text.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var languageList: some View {
        Group {
            if languages.isEmpty {
                if let languagesNote { Text(languagesNote) }
            } else if languages.count <= 5 {
                Text("Languages: " + languages.joined(separator: ", "))
            } else {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { isLanguageListExpanded.toggle() }
                    } label: {
                        Label("Languages (\(languages.count))", systemImage: "chevron.right")
                            .labelStyle(LeadingChevronLabelStyle(isExpanded: isLanguageListExpanded))
                            .frame(minHeight: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(isLanguageListExpanded ? "Expanded" : "Collapsed")
                    if isLanguageListExpanded {
                        Text(languages.joined(separator: ", "))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .font(MuesliTheme.caption())
        .foregroundStyle(MuesliTheme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func badgeView(_ badge: ModelCardBadge) -> some View {
        Text(badge.title)
            .font(MuesliTheme.captionMedium())
            .foregroundStyle(badge == .active ? MuesliTheme.success : MuesliTheme.textTertiary)
            .padding(.horizontal, MuesliTheme.spacing8)
            .padding(.vertical, 3)
            .background(badge == .active ? MuesliTheme.success.opacity(0.15) : MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

/// The Mac's "Set Active" / "Download" button and trash icon.
struct ModelCardButton: View {
    let title: String
    var systemImage: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
            }
            .font(MuesliTheme.captionMedium())
            .foregroundStyle(MuesliTheme.accent)
            .padding(.horizontal, MuesliTheme.spacing12)
            .frame(minHeight: 36)
            .background(MuesliTheme.accentSubtle)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall, style: .continuous)
                    .strokeBorder(MuesliTheme.accent.opacity(0.3), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(MuesliPressableButtonStyle())
    }
}

struct ModelCardDeleteButton: View {
    let modelName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MuesliTheme.destructive)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(MuesliPressableButtonStyle())
        .accessibilityLabel("Remove \(modelName)")
    }
}

private struct LeadingChevronLabelStyle: LabelStyle {
    let isExpanded: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
                .font(.system(size: 11, weight: .semibold))
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
            configuration.title
        }
    }
}
