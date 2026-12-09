import Photos
import UIKit

/// Puts edits into photos as Photos edits (the original stays underneath and can be reverted).
/// Everything here blocks: call it off the main thread.
enum EditWriter {
    static let adjustmentFormat = "ws.shai.errorcam.process"

    private struct Failure: Error { let text: String }

    /// One photo's edit, rendered and ready for Photos.
    private enum Prepared {
        case revert(PHAsset)
        case edit(PHAsset, PHContentEditingOutput)
    }

    /// Writes `r` into the photo. Returns an error text, or nil when saved.
    static func write(_ r: EditRecipe, base: EditBase, to asset: PHAsset) -> String? {
        do {
            let p = try prepare(r, base: base, asset: asset)
            return apply([p])
        } catch let f as Failure {
            return f.text
        } catch {
            return "ERR \(error.localizedDescription)"
        }
    }

    /// The copied edit onto each photo (each keeps its own framing). All of them go into Photos in one
    /// change, so Photos asks once. `progress` and `done` run on the main thread.
    static func paste(_ copied: EditRecipe, onto assets: [PHAsset],
                      progress: @escaping (Int) -> Void,
                      done: @escaping (_ pasted: Int, _ error: String?) -> Void) {
        queue.async {
            var ready: [(id: String, recipe: EditRecipe, change: Prepared)] = []
            var lastError: String?
            for (i, asset) in assets.enumerated() {
                DispatchQueue.main.async { progress(i + 1) }
                let id = asset.localIdentifier
                let r = EditClipboard.merge(copied, onto: MasterStore.recipe(for: id) ?? EditRecipe())
                autoreleasepool {
                    guard let base = Self.loadBase(asset) else { lastError = "ERR could not load a photo"; return }
                    do {
                        let change = try Self.prepare(r, base: base, asset: asset)
                        ready.append((id: id, recipe: r, change: change))
                    } catch let f as Failure {
                        lastError = f.text
                    } catch {
                        lastError = "ERR \(error.localizedDescription)"
                    }
                }
            }
            var pasted = 0
            if !ready.isEmpty {
                if let e = Self.apply(ready.map({ $0.change })) {
                    lastError = e
                } else {
                    for item in ready {
                        MasterStore.save(item.recipe, for: item.id)
                        MasterStore.saveApplied(item.recipe, for: item.id)
                    }
                    pasted = ready.count
                }
            }
            let result = pasted
            let err = lastError
            DispatchQueue.main.async { done(result, err) }
        }
    }

    private static let queue = DispatchQueue(label: "errorcam.paste", qos: .userInitiated)

    // MARK: - Steps

    /// The editor's starting point for a photo (its master, or the original JPG).
    private static func loadBase(_ asset: PHAsset) -> EditBase? {
        let base = Box<EditBase?>(nil)
        let s = DispatchSemaphore(value: 0)
        // Asked from the main thread, so Photos never answers on the thread that waits here.
        DispatchQueue.main.async {
            EditPipeline.loadBase(asset: asset) { b in
                base.value = b
                s.signal()
            }
        }
        s.wait()
        return base.value
    }

    private static func prepare(_ r: EditRecipe, base: EditBase, asset: PHAsset) throws -> Prepared {
        if r == EditRecipe() { return .revert(asset) }
        guard let jpeg = EditPipeline.export(base, r), let adjustment = try? JSONEncoder().encode(r) else {
            throw Failure(text: "ERR render failed")
        }
        let o = PHContentEditingInputRequestOptions()
        o.isNetworkAccessAllowed = true
        o.canHandleAdjustmentData = { $0.formatIdentifier == EditWriter.adjustmentFormat }
        let box = Box<PHContentEditingInput?>(nil)
        let s = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            asset.requestContentEditingInput(with: o) { i, _ in
                box.value = i
                s.signal()
            }
        }
        s.wait()
        guard let input = box.value else { throw Failure(text: "ERR Photos refused the edit") }
        let out = PHContentEditingOutput(contentEditingInput: input)
        out.adjustmentData = PHAdjustmentData(formatIdentifier: adjustmentFormat, formatVersion: "1", data: adjustment)
        do {
            try jpeg.write(to: out.renderedContentURL)
        } catch {
            throw Failure(text: "ERR write: \(error.localizedDescription)")
        }
        return .edit(asset, out)
    }

    private static func apply(_ changes: [Prepared]) -> String? {
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                for c in changes {
                    switch c {
                    case .revert(let a):
                        PHAssetChangeRequest(for: a).revertAssetContentToOriginal()
                    case .edit(let a, let out):
                        PHAssetChangeRequest(for: a).contentEditingOutput = out
                    }
                }
            }
            return nil
        } catch {
            return "ERR save: \(error.localizedDescription)"
        }
    }
}

/// A value that closures running elsewhere can fill in.
final class Box<T> {
    var value: T
    init(_ value: T) { self.value = value }
}
