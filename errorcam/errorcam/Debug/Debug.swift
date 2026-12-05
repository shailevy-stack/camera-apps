import CoreImage
import Foundation
import UIKit

/// Lab notes: every press writes a text log and a small JPEG to Documents/Debug
/// (pulled to the Mac with "Get Debug.command").
enum Debug {
    static let folder: URL = {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Debug")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    final class Log {
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            return f.string(from: Date())
        }()
        private var lines: [String] = []
        private let lock = NSLock()

        func add(_ line: String) {
            lock.withLock { lines.append(line) }
            write()
        }

        private func write() {
            let text = lock.withLock { lines.joined(separator: "\n") } + "\n"
            try? text.write(to: Debug.folder.appendingPathComponent("\(stamp)-log.txt"), atomically: true, encoding: .utf8)
        }

        func save(image: CIImage) {
            let e = image.extent
            guard e.width > 0 else { return }
            let s = 1200 / max(e.width, e.height)
            let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
            if let jpg = ErrorDeveloper.context.jpegRepresentation(of: small, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                                   options: [:]) {
                try? jpg.write(to: Debug.folder.appendingPathComponent("\(stamp)-final.jpg"))
            }
        }
    }
}
