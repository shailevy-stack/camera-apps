import SwiftUI

/// KORN's guide: its lab look and its words (onboarding doc, 2026-12-17). No replay for now.
enum KornGuide {
    static let seenKey = "guideSeenBuild"

    static let style = GuideStyle(
        font: { size, bold in Mono.font(size, bold: bold) },
        text: Theme.text,
        secondary: Theme.muted,
        accent: Theme.accent,
        panel: Color(hex: 0x080808),
        line: Theme.border,
        skip: "[SKIP]",
        next: "[NEXT]",
        start: "[START]",
        showMe: "[HOW IT WORKS]",
        corner: 0,
        title: Mono.font(34, bold: true),
        subtitleFont: Mono.font(11, bold: true),
        headlineFont: Mono.font(19, bold: true),
        body: Mono.font(14),
        bodyLeading: 6,
        note: Mono.font(12),
        noteLeading: 4,
        capsule: false)

    static let steps: [GuideStep] = [
        GuideStep(
            text: "Phones polish away what the sensor really sees. KORN shows it. Starve it of light and it answers with grain, colour noise and broken edges. The grit is real.\n\nThe live view is neutral, like an optical finder. The result is meant to surprise you.",
            title: "KORN",
            subtitle: "EXPERIMENTAL CAMERA",
            headline: "The truth under your camera's hood.",
            isIntro: true),
        GuideStep(
            section: "02 / PUSH",
            text: "**PUSH**: how hungry the sensor goes. PUSH takes light away from the sensor and develops it back up, the way you'd push a film. ZERO is the cleanest picture this sensor can make. The further you push, the more the sensor shows its grain.\n\nDouble-tap to go back to ZERO.",
            targets: ["push"],
            place: .above),
        GuideStep(
            section: "03 / SHUTTER · ISO",
            text: "**SHUTTER · ISO**: trade time for grit. A slow shutter blurs motion and keeps ISO low. A fast one freezes it and drives ISO up, and the sensor starts to show. Brightness stays where it is.\n\nOn AUTO, KORN picks the cleanest pair.\n\n**EXP.COMP**: brightness. Also drag up or down on the live view.",
            targets: ["shutter", "expcomp"],
            place: .above),
        GuideStep(
            section: "04 / LONG EXPOSURES",
            text: "**[CONFETTI] / [LIVE ND]**: past one frame, KORN builds a long exposure. Tap to choose how:\n\n**CONFETTI** shoots many short frames and takes each pixel from a random one. Gritty and broken.\n\n**LIVE ND** averages the frames into one smooth blur, like an ND filter. Clean.\n\nLong exposures are saved as JPG. The switch is here whenever the shutter is off AUTO.",
            targets: ["longmode"],
            fallback: ["telemetry"],
            place: .below),
        GuideStep(
            section: "05 / TOP",
            text: "**[RAW+JPG] / [JPG]**: what gets saved.",
            targets: ["save"],
            place: .below),
        GuideStep(
            section: "06 / BOTTOM",
            text: "**COL / B&W**: colour or black & white.\n\nTap the live view to focus. Double-tap any control to reset it.",
            targets: ["colour"],
            place: .above),
    ]
}
