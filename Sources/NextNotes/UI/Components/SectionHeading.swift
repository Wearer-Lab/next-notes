import SwiftUI
import NextNotesOrbGeometry

/// A heading in the landing page's shape: a small capitalised label, then the heading, then
/// the sentence that qualifies it.
///
/// The page uses this everywhere and it is the reason its sections read as chapters rather
/// than as a stack of boxes. The eyebrow does the work a bold heading would otherwise have
/// to: it names the category, so the heading itself is free to be about the content.
///
/// The orb is optional and, by default, **still**. A mark beside a heading is a mark, not a
/// status — it says which part of the app you are in, and one that animated forever would
/// be four canvases running on a screen where nothing is happening. Pass `isOrbAnimated`
/// only while the work that orb names is genuinely running.
struct SectionHeading: View {
    let title: String
    var eyebrow: String?
    var subtitle: String?
    /// Optional serif-italic accent span appended to the title ("Be present." +
    /// "Keep your promises."). Caller supplies lead and accent as separate strings —
    /// never split by word, punctuation, localized text, tool output, or meeting
    /// title, and never for dynamic content (titles stay plain). Nil keeps the
    /// existing plain heading.
    var accent: String? = nil
    /// Explicit compact level for pane chrome; dynamic headings keep their plain style.
    var accentLevel: ThemeHeadline.Level = .section
    /// From the vocabulary in `AGENTS.md` — what this section of the app is *about*.
    var orb: OrbGeometry.State?
    var orbSize: CGFloat = DS.Size.orbSmall
    var isOrbAnimated = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.orbGap) {
            if let orb {
                ThinkingOrb(
                    state: orb,
                    size: orbSize,
                    isAnimated: isOrbAnimated,
                    timeScale: DS.Motion.orbAmbientScale
                )
                .accessibilityHidden(true)
                // A canvas has no text in it, so it has no baseline of its own to align on.
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            }

            VStack(alignment: .leading, spacing: DS.Space.xs) {
                if let eyebrow {
                    Text(eyebrow)
                        .font(DS.Font.eyebrow)
                        .tracking(DS.Font.eyebrowTracking)
                        .textCase(.uppercase)
                        .foregroundStyle(DS.Color.textSecondary)
                }
                if let accent {
                    ThemeHeadline(lead: title, accent: accent, level: accentLevel)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(title)
                        .font(DS.Font.title3)
                        .tracking(DS.Font.wordTracking)
                        .foregroundStyle(DS.Color.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let subtitle {
                    Text(subtitle)
                        .font(DS.Font.subheadline)
                        .tracking(DS.Font.wordTracking)
                        .foregroundStyle(DS.Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
