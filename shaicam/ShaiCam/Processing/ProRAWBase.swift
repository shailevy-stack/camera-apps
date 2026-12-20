import Foundation
import CoreImage

/// ProRAW developed exactly like sensor RAW (Shai, 2026-12-20, from Apparat Lab's chart runs).
///
/// Measured with a ColorChecker Classic, sensor RAW and ProRAW brackets on the main camera of an
/// iPhone18,1 (iOS 27.2.1), at 3040 K and 4780 K: developed flat (Core Image's tone curve, shadow boost
/// and Smart HDR off), ProRAW and sensor RAW are the same picture — colour ΔE2000 0.4 apart on
/// average, the six greys within 0.03 stops of each other (black patch 0.2, sensor RAW's noise floor).
/// The whole difference Apparat showed between the two came from the develop: Core Image applies a
/// different default curve to each format, and Smart HDR on top held ProRAW's white about 1.2 stops
/// down (the grey highlights). So ProRAW is now developed flat and then given the curve Core Image
/// gives sensor RAW — the develop Apparat's looks were built on — so a look lands the same on both.
///
/// The curve: stops Core Image's sensor RAW default adds to each channel, by the channel's own linear
/// value (log2, −12 … +3 in half stops), from every patch of every frame of both brackets. The three
/// channels follow the same curve (within 0.03 stops); one curve reproduces Core Image's develop within
/// 0.04 stops (median; 90 % within 0.13). Above +1.5 (well past white) it adds nothing.
///
/// From develop 2 (2026-12-20) sensor RAW goes the same way: flat, its automatic black point off, then
/// the fixed black point and this curve. Photos shot before keep theirs (EditRecipe.proRAWBase 0 / 1).
enum ProRAWBase {
    static let x0: Float = -12
    static let step: Float = 0.5
    static let delta: [Float] = [-0.453, -0.448, -0.441, -0.430, -0.418, -0.406, -0.390, -0.363, -0.326, -0.275,
                                 -0.207, -0.118, -0.002, 0.148, 0.329, 0.529, 0.726, 0.894, 1.011, 1.055,
                                 1.014, 0.893, 0.718, 0.522, 0.338, 0.188, 0.084, 0.000, 0.000, 0.000, 0.000]

    /// Whether this RAW filter is set up for the flat develop (by EditPipeline.setSourceDetail), either format.
    static func isFlat(_ raw: CIRAWFilter) -> Bool { raw.boostAmount == 0 }

    /// One fixed black point for both formats (Lab test 3, 2026-12-20): what Core Image's automatic one
    /// (sensor RAW shadow bias 5) takes off at a normal exposure — 0.0049 of the linear data, ≈ 3 % of a
    /// mid grey (0.17–0.19 in the Lab's metered frames) — so the LUTs keep the blacks they were built on,
    /// but the same for every exposure and both formats (Core Image's was fixed in the data, so it ate
    /// more of the shadows the darker the shot). Subtracted before the curve.
    static let black: Float = 0.0052

    /// The curve on a flat ProRAW develop; anything else unchanged.
    static func applyIfFlat(_ image: CIImage, raw: CIRAWFilter) -> CIImage {
        isFlat(raw) ? apply(image) : image
    }

    static func apply(_ image: CIImage) -> CIImage {
        guard let k = kernel else { return image }
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return image }
        let ce = curve.extent
        let out = k.apply(extent: e, roiCallback: { i, r in i == 0 ? r : ce },
                          arguments: [image, curve.samplingLinear(), x0, step, Float(delta.count), black])
        return out?.cropped(to: e) ?? image
    }

    private static let curve: CIImage = {
        var px = [Float](repeating: 0, count: delta.count * 4)
        for i in 0..<delta.count { px[i * 4] = delta[i]; px[i * 4 + 3] = 1 }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: delta.count * 16,
                       size: CGSize(width: delta.count, height: 1), format: .RGBAf, colorSpace: nil)
    }()

    /// Per channel: value × 2^curve(log2 value). Zero or below: the curve's bottom gain.
    private static let kernel = CIKernel(source: """
        float shaiBaseGain(sampler curve, float v, float x0, float step, float n) {
            float x = v > 0.0000001 ? clamp((log2(v) - x0) / step, 0.0, n - 1.0) : 0.0;
            return exp2(sample(curve, samplerTransform(curve, vec2(x + 0.5, 0.5))).r);
        }
        kernel vec4 shaiProRAWBase(sampler src, sampler curve, float x0, float step, float n, float black) {
            vec4 p = sample(src, samplerCoord(src));
            p.rgb = max(p.rgb - black, vec3(0.0));
            return vec4(p.r * shaiBaseGain(curve, p.r, x0, step, n),
                        p.g * shaiBaseGain(curve, p.g, x0, step, n),
                        p.b * shaiBaseGain(curve, p.b, x0, step, n), p.a);
        }
        """)
}
