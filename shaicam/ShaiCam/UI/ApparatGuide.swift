import SwiftUI

/// Apparat's guide: its look and its words (onboarding doc, 2026-12-17).
enum ApparatGuide {
    static let seenKey = "guideSeenBuild"
    static let processTipKey = "tipProcessBuild"
    static let looksTipKey = "tipLooksBuild"

    static let style = GuideStyle(
        font: { size, bold in .system(size: size, weight: bold ? .semibold : .regular) },
        text: Theme.text,
        secondary: Theme.secondary,
        accent: Theme.accent,
        panel: Color(hex: 0x141414),
        line: Theme.line,
        skip: "Skip",
        next: "Next",
        start: "Start",
        showMe: "Show me",
        corner: 10,
        title: .system(size: 40, weight: .light),
        subtitleFont: .system(size: 11, weight: .medium),
        headlineFont: .system(size: 22, weight: .regular),
        body: .system(size: 16, weight: .regular),
        bodyLeading: 6,
        note: .system(size: 13, weight: .regular),
        noteLeading: 4,
        capsule: true)

    static let steps: [GuideStep] = [
        GuideStep(
            text: "Shoot RAW, develop it your way, and save the result as a look. Then load that look and shoot with it, like a film stock you made yourself.",
            title: "Apparat",
            headline: "A camera with its own lab.",
            note: "Apparat is built around RAW. Every iPhone it runs on shoots it; ProRAW needs a Pro (12 Pro or later).",
            isIntro: true),
        GuideStep(
            section: "1 · THE CAMERA",
            text: "**PRORAW / SENSOR RAW**: where each shot starts. Tap to switch: PRORAW for high resolution, smart and sensitive, or SENSOR RAW for fast and gritty.",
            targets: ["source"]),
        GuideStep(
            section: "1 · THE CAMERA",
            text: "**Manual control**, right on the focus square: tap to move it, drag up or down for exposure, sideways for white balance. The readouts show beside it.\n\nDouble-tap for a quick capture in full auto at maximum quality. Shoot now, fix it later.",
            targets: ["focus"],
            fallback: ["viewfinder"],
            place: .below),
        GuideStep(
            section: "1 · THE CAMERA",
            text: "Tap any value to set it. **AUTO** hands it back.",
            targets: ["controls"],
            place: .above),
        GuideStep(
            section: "2 · YOUR OWN FILM",
            text: "**Develop.** Open a photo and tap PROCESS. Work the RAW the way you like it. When it's right, go to PRESETS › Save as new preset.\n\n**Your looks.** ⚙ › Look Manager holds your presets, plus any LUTs you add (+ or AirDrop a .cube file). Rename, reorder, and switch off the ones you don't need.",
            loop: ["SHOOT", "DEVELOP", "SAVE", "SHOOT WITH IT"]),
        GuideStep(
            section: "3 · SHOOT WITH IT",
            text: "Tap **LOOK** and pick one. Hold its tile and slide up or down to set its strength. From now on every shot is developed through it, like loading your own film.",
            targets: ["look"],
            place: .above),
    ]

    static let processTip = "Like this edit? **PRESETS › Save as new preset**, then shoot with it from **LOOK** on the camera."
    static let looksTip = "Your presets and LUTs. Looks switched off here don't show in the camera's LOOK strip."
}
