import AppKit
import SwiftUI

extension DS {
    enum Motion {
        static let standard = Animation.snappy(duration: 0.2)
        static let emphasis = Animation.smooth(duration: 0.3)
        static let recordPulse = Animation.easeInOut(duration: 1.0).repeatForever(autoreverses: true)

        /// The app's default for anything that changes shape or position rather than
        /// merely appearing: a spring, so a change that lands while another is still
        /// settling continues from where it is instead of restarting.
        static let fluid = Animation.spring(response: 0.45, dampingFraction: 0.78)
        /// Same spring, under-damped, for something that has just arrived and wants to be
        /// noticed once. Never used for anything the user is dragging or reading.
        static let bouncy = Animation.spring(response: 0.4, dampingFraction: 0.62)
        /// The island growing out of the notch, and collapsing back into it. Expanding is
        /// the gesture the eye follows, so it overshoots; collapsing gets out of the way.
        static let islandExpand = Animation.spring(response: 0.42, dampingFraction: 0.72)
        static let islandCollapse = Animation.spring(response: 0.32, dampingFraction: 0.9)
        /// How long the island's expand keyframes run. Matches `islandExpand`'s settle so
        /// the keyed scale and the sprung size finish together.
        static let islandExpandDuration: TimeInterval = 0.42
        static let islandFade: TimeInterval = 0.18
        /// How long an island notice that nobody answers stays up. Long enough to read a
        /// meeting title across a desk, short enough not to sit over the menu bar.
        static let islandNotice: TimeInterval = 8
        /// One in-and-out of the orb's breath, while it is collapsed to a badge.
        static let orbBreath: TimeInterval = 2.4
        static let copiedFeedback: TimeInterval = 1.4
        /// How often the permissions checklist re-reads TCC. There is no notification for
        /// a grant, so a visible checklist has to look.
        static let permissionPoll: TimeInterval = 2

        /// VU ballistics. A real VU meter reaches 99% of a step in ~300ms and overshoots
        /// slightly; that lag *is* the instrument's character, so the needle is damped
        /// rather than tracking the signal directly.
        static let needleAttack: TimeInterval = 0.30
        static let needleRelease: TimeInterval = 0.42
        /// Peak overshoot as a fraction of the step, before settling.
        static let needleOvershoot: Double = 0.06
        /// How long a meter keeps drawing after capture stops, so the fall to rest is
        /// animated rather than cut off. Longer than the release: the damping is
        /// exponential, so the last of the travel takes several time constants.
        static let needleSettle: TimeInterval = 1.6

        /// Bar meters are faster than a needle, and hold their peak briefly.
        static let barAttack: TimeInterval = 0.05
        static let barRelease: TimeInterval = 0.25
        static let peakHold: TimeInterval = 1.0
        /// Release plus the peak-hold decay, for the same reason as `needleSettle`.
        static let barSettle: TimeInterval = 2.0

        // MARK: Ambient orbs

        /// How fast a backdrop orb runs against its own clock.
        ///
        /// A backdrop is decoration in the corner of the eye, and decoration that moves at
        /// working speed reads as something demanding attention. Quartering the clock also
        /// quarters how often the picture meaningfully changes, which is what makes the
        /// reduced redraw rate below invisible.
        static let orbBackdropScale: Double = 0.25
        /// The same idea, one step less slowed, for an orb that is decorative but sits in
        /// the reading path — an empty state's mark.
        static let orbAmbientScale: Double = 0.5

        /// Redraw cap for a backdrop orb, in place of the display's own cadence.
        ///
        /// A 320pt canvas of five hundred dots is the most expensive thing this app draws,
        /// and at a quarter speed there is nothing in it that 20 frames a second loses.
        static let orbBackdropFrameInterval: TimeInterval = 1.0 / 20
        /// The same cap for an ambient orb at reading size.
        static let orbAmbientFrameInterval: TimeInterval = 1.0 / 30

        // MARK: Agent avatar

        /// The redraw cap for an avatar in an ambient state — idle, waiting, asleep. These
        /// can sit in a window all afternoon; a working avatar follows the display, the way
        /// a working orb does.
        static let avatarAmbientFrameInterval: TimeInterval = 1.0 / 20
        /// How long with no agent activity before the avatar stops attending. Ten minutes:
        /// long enough that nobody catches it napping mid-thought, short enough that a
        /// window left open over lunch is asleep when its owner comes back.
        static let avatarSleepAfter: TimeInterval = 600

        /// Content arriving over a backdrop. Slower than `standard` and without a spring:
        /// something appearing in front of a slowly moving field should not also bounce.
        static let reveal = Animation.smooth(duration: 0.35)
        /// Live dictation text changing under the reader: new words arriving about once a
        /// second, or the label moving from "Writing it out…" to "Tidying up…". Short and
        /// without a spring, so the text settles rather than bounces while it is being read.
        static let liveText = Animation.easeOut(duration: 0.18)
        /// The meeting panel changing what it is about. One curve, quick, and its own
        /// value: the rail's selection moves and the content crossfades, and if those two
        /// ran on different curves they would arrive at the same time as two animations
        /// fighting over the same pixels.
        static let consoleSectionChange = Animation.smooth(duration: 0.22)
        /// A backdrop or a field crossfading as a screen changes what it is about.
        static let ambient = Animation.easeInOut(duration: 1.2)

        /// The map recentring on a node that was just clicked. A spring rather than a
        /// curve, so clicking a second node while the first is still arriving continues
        /// from where the map is instead of snapping back and starting again.
        static let graphFocus = Animation.spring(response: 0.42, dampingFraction: 0.84)
        /// A dot growing, an edge lighting up, a label arriving. Short: this runs on every
        /// node the pointer crosses.
        static let graphHover = Animation.easeOut(duration: 0.14)
    }

    /// The words a hold has produced so far, as the HUD and the island show them while the
    /// key is down and while the tail finishes. Two lines and the newest words: the point is
    /// "it heard me", and the start of a long sentence is the part the person already knows.
    enum LiveText {
        /// Lines of live text, on both surfaces. Reserved even when one line is enough, so
        /// the second line arriving does not move anything.
        static let lines = 2
        /// How many characters of the newest words the island keeps before it shortens
        /// from the front. About two lines of callout in the expanded card; the view still
        /// truncates from the head if a run of wide glyphs needs it.
        static let islandTailCharacters = 140
        /// The same budget for the bottom capsule's narrower caption column.
        static let hudTailCharacters = 96
        /// How far back from the cut the tail looks for a word boundary, so it opens on a
        /// whole word rather than half of one.
        static let wordBoundarySlack = 18
    }

    enum Meter {
        /// Total sweep of the needle, centered on vertical.
        static let needleSweep: Angle = .degrees(96)
        /// Where 0 VU sits along the scale, 0...1 — the red zone begins here.
        static let zeroPoint: Double = 0.72
        /// Where a bar meter turns from nominal to hot.
        static let hotPoint: Double = 0.7
        /// Where a bar meter turns from hot to peak.
        static let peakPoint: Double = 0.9
        static let tickMajorInset: CGFloat = 0.78
        static let tickMinorInset: CGFloat = 0.86
        static let needleLength: CGFloat = 0.98
    }

    /// The first-run window. One question per screen, centred, with nothing else on it —
    /// so its measurements are its own rather than a settings form's, and live together.
    enum Onboarding {
        /// The window. Fixed: every screen is centred in it, and a resizable window would
        /// let one screen's card stretch to a width no other screen's content justifies.
        static let window = CGSize(width: 720, height: 600)
        /// How wide the centred column runs — headline, sentence, card and button.
        static let contentWidth: CGFloat = 460
        /// The tinted symbol above the headline.
        static let icon: CGFloat = 30
        /// Between the icon, the headline and the grey sentence.
        static let headerSpacing: CGFloat = 10
        /// Between the header, the card and the button.
        static let blockSpacing: CGFloat = 26
        /// One permission or setting row inside the card.
        static let rowMinHeight: CGFloat = 44
        /// The primary pill.
        static let pillHeight: CGFloat = 32
        static let pillWidth: CGFloat = 200
        /// The small "Allow" pill at the end of a row.
        static let allowPillWidth: CGFloat = 62
        static let allowPillHeight: CGFloat = 22
        /// A progress dot under the button, and the gap between two of them.
        static let dot: CGFloat = 5
        static let dotSpacing: CGFloat = 6
        /// The back / forward chevrons in the top corner.
        static let chevron: CGFloat = 26
        /// The card's own rows scroll past this rather than growing the window.
        static let listHeight: CGFloat = 180
        /// The setup-progress bar on the assistant screen.
        static let barWidth: CGFloat = 300
        /// How long a user may stare at an ungranted Accessibility toggle before the screen
        /// offers the stale-signature explanation. Long enough to cross to System Settings
        /// and flip a switch; short enough that nobody sits there believing it is broken.
        static let staleGrantHint: TimeInterval = 14
        /// How often the screens re-read a grant while nothing has told them to.
        static let poll: TimeInterval = 1.5
    }

    /// The site's fixed light theme as tokens. Normative spec: `site/DESIGN-SYSTEM.md`
    /// §§1-4,7 (verified against `site/src/index.css` `:root.light`, tracking/leading
    /// scale, `.liquid-glass`, and `site/src/lib/motion.ts` during UX-11).
    ///
    /// Tokens only: adding these changes no rendered surface by itself. Later slices
    /// consume them; no view reads them yet. Existing semantic tokens above (`Color`,
    /// `Font`, `Space`, `Radius`, `Material`, `Motion`) are untouched, so nothing that
    /// renders today moves. Reconciliation of old-vs-new values (e.g. `Font.eyebrowTracking`)
    /// belongs to the slice that paints, not to this foundation.
    ///
    /// Two rules from the spec that bind every consumer:
    /// - Fixed light, set by the app rather than inherited (see `ThemeFixed.apply()`).
    ///   Dark mode and the user's accent colour do not apply in-app.
    /// - Status colour does not exist on the site: red still means recording and meters
    ///   stay instrumentation (`Color.record`, `meterNominal/Hot/Peak`), unchanged.
    enum Theme {

        // MARK: Palette (§1 — `:root.light` HSL triplets, rendered here as sRGB)

        enum Palette {
            /// `0 0% 100%` — page substrate.
            static let background = SwiftUI.Color(red: 1, green: 1, blue: 1)
            /// `0 0% 4%` — ink.
            static let foreground = SwiftUI.Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 10.0 / 255.0)
            /// `0 0% 97%` — card fill.
            static let card = SwiftUI.Color(red: 247.0 / 255.0, green: 247.0 / 255.0, blue: 247.0 / 255.0)
            /// `0 0% 4%` — ink on cards.
            static let cardForeground = foreground
            /// `0 0% 4%` — filled buttons, active pills.
            static let primary = foreground
            /// `0 0% 100%` — ink on filled elements.
            static let primaryForeground = background
            /// `0 0% 92%` — user message bubbles, muted fills.
            static let secondary = SwiftUI.Color(red: 235.0 / 255.0, green: 235.0 / 255.0, blue: 235.0 / 255.0)
            /// `0 0% 25%` — ink on secondary.
            static let secondaryForeground = SwiftUI.Color(red: 64.0 / 255.0, green: 64.0 / 255.0, blue: 64.0 / 255.0)
            /// `0 0% 94%` — quiet fills.
            static let muted = SwiftUI.Color(red: 240.0 / 255.0, green: 240.0 / 255.0, blue: 240.0 / 255.0)
            /// `0 0% 40%` — secondary text, captions.
            static let mutedForeground = SwiftUI.Color(red: 102.0 / 255.0, green: 102.0 / 255.0, blue: 102.0 / 255.0)
            /// `170 20% 32%` — sparing highlights. The only chromatic token.
            static let accent = SwiftUI.Color(red: 65.0 / 255.0, green: 98.0 / 255.0, blue: 92.0 / 255.0)
            /// `0 0% 100%` — ink on accent. In the spec's table by omission; present in
            /// `:root.light` as `--accent-foreground`, same value as `primaryForeground`.
            static let accentForeground = background
            /// `0 0% 86%` — hairlines, used at 40–60% opacity (see `Layout`).
            static let border = SwiftUI.Color(red: 219.0 / 255.0, green: 219.0 / 255.0, blue: 219.0 / 255.0)
            /// `0 0% 84%` — field edges. In `:root.light` as `--input`; not in the
            /// spec's table, carried because a text field needs an edge distinct from `border`.
            static let input = SwiftUI.Color(red: 214.0 / 255.0, green: 214.0 / 255.0, blue: 214.0 / 255.0)
            /// `0 0% 60%` — focus rings.
            static let ring = SwiftUI.Color(red: 153.0 / 255.0, green: 153.0 / 255.0, blue: 153.0 / 255.0)
            /// `210 10% 20%` — hero sub-copy.
            static let heroSubtitle = SwiftUI.Color(red: 46.0 / 255.0, green: 51.0 / 255.0, blue: 56.0 / 255.0)
            /// `0 0% 4%` — the ONE orb ink. Depth comes from radius + opacity, never hue.
            static let orbInk = foreground
        }

        // MARK: Type (§2)

        enum Typography {
            /// Bundled theme fonts, registered at launch by `ThemeFixed` (see
            /// `FontResources`). Each helper below uses the real face when its
            /// PostScript name is in `ThemeFixed.registeredPostScriptNames` and
            /// falls back to the system face otherwise — so a missing bundle,
            /// a bare self-test binary, or a failed registration degrades to
            /// legible system type instead of a missing-font pass.
            static func sans(_ size: CGFloat, weight: SwiftUI.Font.Weight = .regular) -> SwiftUI.Font {
                if let name = FontResources.interName(for: weight),
                   ThemeFixed.registeredPostScriptNames.contains(name) {
                    return SwiftUI.Font.custom(name, size: size)
                }
                return SwiftUI.Font.system(size: size, weight: weight)
            }

            /// Inter at a semantic native text style, preserving the existing size
            /// and relative scaling instead of imposing the site's 18pt prose size on
            /// compact controls. Uses the same registered faces as the display helper.
            /// No file read or registration happens here; launch owns both.
            static func sans(
                _ style: SwiftUI.Font.TextStyle,
                weight: SwiftUI.Font.Weight = .regular
            ) -> SwiftUI.Font {
                let nativeStyle: NSFont.TextStyle
                switch style {
                case .largeTitle: nativeStyle = .largeTitle
                case .title: nativeStyle = .title1
                case .title2: nativeStyle = .title2
                case .title3: nativeStyle = .title3
                case .headline: nativeStyle = .headline
                case .subheadline: nativeStyle = .subheadline
                case .body: nativeStyle = .body
                case .callout: nativeStyle = .callout
                case .footnote: nativeStyle = .footnote
                case .caption: nativeStyle = .caption1
                case .caption2: nativeStyle = .caption2
                default:
                    // Unmapped styles retain their native metrics, never a guessed size.
                    return SwiftUI.Font.system(style, weight: weight)
                }
                guard let name = FontResources.interName(for: weight),
                      ThemeFixed.registeredPostScriptNames.contains(name) else {
                    return SwiftUI.Font.system(style, weight: weight)
                }
                let nativeSize = NSFont.preferredFont(forTextStyle: nativeStyle, options: [:]).pointSize
                return SwiftUI.Font.custom(name, size: nativeSize, relativeTo: style)
            }

            /// Instrument Serif 400. Real face when registered, else system serif.
            /// Always an italic span inside an otherwise-sans headline — use
            /// `serifItalic(_:)` for the accent span rather than synthesizing slant.
            static func serif(_ size: CGFloat, weight: SwiftUI.Font.Weight = .regular) -> SwiftUI.Font {
                if ThemeFixed.registeredPostScriptNames.contains(FontResources.instrumentSerifRegular),
                   weight == .regular {
                    return SwiftUI.Font.custom(FontResources.instrumentSerifRegular, size: size)
                }
                return SwiftUI.Font.system(size: size, weight: weight, design: .serif)
            }

            /// The headline accent span: the real InstrumentSerif-Italic face when
            /// registered, else system serif with true italic styling (never a
            /// faux-slanted regular).
            static func serifItalic(_ size: CGFloat) -> SwiftUI.Font {
                if ThemeFixed.registeredPostScriptNames.contains(FontResources.instrumentSerifItalic) {
                    return SwiftUI.Font.custom(FontResources.instrumentSerifItalic, size: size)
                }
                return SwiftUI.Font.system(size: size, design: .serif).italic()
            }

            /// Tracking scale, in points (CSS px == pt on macOS). `caption` is relative:
            /// use `captionTracking(for:)` with the point size.
            static let trackingDisplay: CGFloat = -2
            static let trackingSection: CGFloat = -1.5
            static let trackingHeadline: CGFloat = -1
            static let trackingEyebrow: CGFloat = 3
            static let trackingCaptionFactor: CGFloat = 0.14

            static func captionTracking(for pointSize: CGFloat) -> CGFloat {
                pointSize * trackingCaptionFactor
            }

            /// Leading scale, as multipliers.
            static let leadingDisplay: CGFloat = 1.02
            static let leadingSection: CGFloat = 1.05

            /// Usage-pattern sizes. H1/H2 are ranges (48→96, 36→72) across breakpoints;
            /// a slice picks the size for its surface, never a value outside the range.
            /// Body leading ("relaxed") has no numeric value in the spec — a slice must
            /// not invent one here; the number, when chosen, lands in this enum with its
            /// evidence cited.
            static let eyebrowSize: CGFloat = 12
            static let microSize: CGFloat = 11
            static let buttonSize: CGFloat = 14
            static let bodySize: CGFloat = 18
            static let h1Min: CGFloat = 48
            static let h1Max: CGFloat = 96
            static let h2Min: CGFloat = 36
            static let h2Max: CGFloat = 72

            // MARK: Bundled font resources (UX-11 font plan)

            enum FontResources {
                /// Resource subdirectory inside the app bundle, populated by the
                /// Makefile resource-copy stanza. Absent in bare self-test binaries —
                /// registration then reports every file missing and type stays system.
                static let subdirectory = "ThemeFonts"
                static let interRegular = "Inter-Regular"
                static let interMedium = "Inter-Medium"
                static let interSemiBold = "Inter-SemiBold"
                static let interBold = "Inter-Bold"
                static let instrumentSerifRegular = "InstrumentSerif-Regular"
                static let instrumentSerifItalic = "InstrumentSerif-Italic"

                /// The six bundled files, in PostScript-name form. The UI root owns
                /// the copy; these names must match `Resources/ThemeFonts/*.ttf`
                /// exactly or registration reports them missing (honestly, not silently).
                static let bundledPostScriptNames = [
                    interRegular, interMedium, interSemiBold, interBold,
                    instrumentSerifRegular, instrumentSerifItalic,
                ]

                /// Inter file for a UI weight. Weights outside the four bundled
                /// files (light, black, …) deliberately return nil so callers fall
                /// back to system rather than approximating with a wrong cut.
                static func interName(for weight: SwiftUI.Font.Weight) -> String? {
                    switch weight {
                    case .regular: interRegular
                    case .medium: interMedium
                    case .semibold: interSemiBold
                    case .bold: interBold
                    default: nil
                    }
                }
            }
        }

        // MARK: Layout (§3)

        enum Layout {
            /// Page gutters across breakpoints: 24 → 32 → 64 → 112.
            static let gutterCompact: CGFloat = 24
            static let gutterMedium: CGFloat = 32
            static let gutterLarge: CGFloat = 64
            static let gutterFull: CGFloat = 112
            /// Section rhythm, vertical: 112 → 160.
            static let sectionRhythmMin: CGFloat = 112
            static let sectionRhythmMax: CGFloat = 160
            /// Content width cap; prose caps for wide / mid / narrow measures.
            static let contentMaxWidth: CGFloat = 1280
            static let proseWide: CGFloat = 672
            static let proseMid: CGFloat = 576
            static let proseNarrow: CGFloat = 512
            /// Radii: inner cards 16; panels and hero card 24. Pills and buttons are
            /// fully round — a `Capsule` at the use site, not a number, so there is no
            /// pill-radius token to drift.
            static let radiusInnerCard: CGFloat = 16
            static let radiusPanel: CGFloat = 24
            static let radiusHeroCard: CGFloat = 24
            /// Borders: 1px theme border at 40–60% opacity between regions. Cards carry
            /// their edge via the glass rim (`Glass`), not via border strokes.
            static let borderWidth: CGFloat = 1
            static let borderOpacityLow: Double = 0.4
            static let borderOpacityHigh: Double = 0.6
            /// Primary button: filled ink pill, 28 horizontal × 16 vertical padding,
            /// lifts 3 on hover.
            static let primaryButtonPadH: CGFloat = 28
            static let primaryButtonPadV: CGFloat = 16
            static let primaryButtonHoverLift: CGFloat = 3
        }

        // MARK: Glass (§4 — `liquid-glass`, the one surface treatment)

        enum Glass {
            /// Fill: black at 2% opacity. Backdrop blur 4.
            static let fill = SwiftUI.Color.black.opacity(0.02)
            static let blurRadius: CGFloat = 4
            /// Top/bottom inner highlight at 8%.
            static let highlightOpacity: Double = 0.08
            /// Rim light, not a stroke: 1.4 masked edge, full strength at the top/bottom
            /// lips fading to transparent at 40–60% height, 20% strength with an 8% echo.
            static let rimWidth: CGFloat = 1.4
            static let rimOpacity: Double = 0.2
            static let rimSoftOpacity: Double = 0.08
            static let rimFadeStart: Double = 0.4
            static let rimFadeEnd: Double = 0.6

            /// Swift mapping, per the spec: reproduce with the system glass material
            /// tuned to these values, never a CSS-style gradient stroke. Under Reduce
            /// Transparency: solid theme surfaces (`Palette.card` / `Palette.background`),
            /// never the system material that would break the fixed look.
            /// Closest expressible tuning of the spec's 2% fill + 4px blur: regular
            /// glass with a whisper of ink tint. The `Glass` API exposes no blur or
            /// fill numbers, so this is the approximation, stated as one.
            static let tinted = SwiftUI.Glass.regular.tint(
                Palette.foreground.opacity(0.05))
            /// Solid theme surface under Reduce Transparency (spec rule). Never a
            /// system material here — that would break the fixed look.
            static let solidFallback = Palette.card
        }

        // MARK: Motion (§7)

        enum Motion {
            /// Entrances: fade + 20 rise, 0.6 ease-out, staggered ~0.1 down the page.
            /// Never animate text layout; never move an action button under the pointer;
            /// entrance reveals fire once. Under Reduce Motion: opacity only.
            static let entranceDuration: TimeInterval = 0.6
            static let entranceRise: CGFloat = 20
            static let entranceStagger: TimeInterval = 0.1
            static let entrance = Animation.easeOut(duration: 0.6)

            /// The hero demo's 16s appear → hold → leave loop and its ~46ms/char typing
            /// are storytelling devices, deliberately NOT tokens: production answer text
            /// streams in real chunks, and completed text is never replayed per-character.
        }

        // MARK: Headline sizes (§2 usage patterns)

        enum Headline {
            /// Range midpoints of the spec's H1 48→96 and H2 36→72. A slice picks the
            /// size for its surface from the spec range; these defaults are the middle
            /// of each range, not tuned values. Onboarding H2 uses `sectionSize`.
            static let displaySize: CGFloat = 72
            static let sectionSize: CGFloat = 54
        }

        /// Ambient backdrop from site spec §5; inline marks retain their existing sizes.
        enum Orb {
            static let backdropSize: CGFloat = 560
            static let backdropOpacity: Double = 0.2
        }

        // MARK: Border beam (§6, library defaults where the site is silent)

        enum Beam {
            /// Hairline edge opacity: spec §3 border range midpoint.
            static let edgeOpacity: Double = 0.5
            /// Beam stroke width: site `size "md"`.
            static let lineWidth: CGFloat = 2
            /// Layer opacity class: site `strength 0.7`.
            static let strength: Double = 0.7
            /// Full travel loop: the `border-beam` package default for borders.
            static let period: TimeInterval = 1.96
            /// Comet span: one quarter turn.
            static let arcFraction: Double = 0.25
            /// Glow spread of the blurred copy.
            static let glowRadius: CGFloat = 12
            /// Redraw cadence (ambient class, not display rate).
            static let frameInterval: TimeInterval = 1.0 / 30.0
            /// Parked head under Reduce Motion / paused: top of the card.
            static let stillPhase: Double = -0.25
            /// Colorful-family anchors, tail → head. Preset values (the package's
            /// exact stops are unpublished): blue → violet → pink. No anchor
            /// sustains record red, so a travelling glow can never read as status.
            static let inkA = SwiftUI.Color(red: 59.0 / 255.0, green: 130.0 / 255.0, blue: 246.0 / 255.0)
            static let inkB = SwiftUI.Color(red: 168.0 / 255.0, green: 85.0 / 255.0, blue: 247.0 / 255.0)
            static let inkC = SwiftUI.Color(red: 236.0 / 255.0, green: 72.0 / 255.0, blue: 153.0 / 255.0)
        }

        // MARK: Voice glow (§6, preset defaults)

        enum Voice {
            /// Single theme ink, shared with the beam family (one definition).
            static let ink = Beam.inkB
            /// Master opacity class: site `strength 0.7`.
            static let strength: Double = 0.7
            /// Band thickness on the composer's bottom lip.
            static let edgeHeight: CGFloat = 3
            /// Gathered-beam sweep: the beam line default.
            static let workPeriod: TimeInterval = 2.4
            /// Level-to-shimmer gain: full voice reaches full band.
            static let shimmerGain: Double = 0.75
            /// Quiet edge presence at rest.
            static let idleOpacity: Double = 0.25
            /// Redraw cadence (ambient class, not display rate).
            static let frameInterval: TimeInterval = 1.0 / 30.0
            /// Parked sweep under Reduce Motion / paused.
            static let stillPhase: Double = 0.0
            /// Gathered beam width as a fraction of the edge.
            static let beamFraction: Double = 0.5
        }
    }
}
