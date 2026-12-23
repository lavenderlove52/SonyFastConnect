#if os(iOS) && canImport(Foundation)
import Foundation

/// 10 classic film presets ported from PCIEARIA/A6400-Extra-Menu (`camera/author_film.c` & `camera/author_curves.h`,
/// PolyForm Noncommercial 1.0.0 — for personal noncommercial use only).
/// Bakes into standard RGBA Float32 `ParsedCubeLUT` (R-fastest, G-middle, B-slowest) so both
/// CoreImage (`RAWColorGradingEngine` / `LivePhotoExporter`) and Metal (`LiveViewMetalRenderer`) share one source.
enum A6400FilmPreset: Int, CaseIterable, Identifiable, Sendable {
    case portra400 = 0
    case cineStill800T = 1
    case fujiProvia = 2
    case kodakGold = 3
    case triX400 = 4
    case classicChrome = 5
    case agfaUltra100 = 6
    case polaroid669 = 7
    case fujiAcros = 8
    case polaroidPX680 = 9

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .portra400:     return "Portra 400"
        case .cineStill800T: return "CineStill 800T"
        case .fujiProvia:    return "Fuji Provia"
        case .kodakGold:     return "Kodak Gold"
        case .triX400:       return "Tri-X 400"
        case .classicChrome: return "Classic Chrome"
        case .agfaUltra100:  return "Agfa Ultra 100"
        case .polaroid669:   return "Polaroid 669"
        case .fujiAcros:     return "Fuji Acros"
        case .polaroidPX680: return "Polaroid PX680+"
        }
    }

    func bakeParsedCubeLUT(dimension dim: Int = 17) -> ParsedCubeLUT {
        let data = A6400FilmPresetTables.bakeRGBAFloat32(preset: rawValue, dim: dim)
        return ParsedCubeLUT(name: displayName, dimension: dim, cubeData: data)
    }
}

private enum A6400FilmPresetTables {
    private static let filmCurveToe: [Int] = [
        8,8,8,9,9,9,10,10,11,11,12,12,13,13,14,14,
        15,15,16,16,17,18,18,19,19,20,21,21,22,23,23,24,
        25,26,26,27,28,29,30,30,31,32,33,34,34,35,36,37,
        38,39,40,41,42,42,43,44,45,46,47,48,49,50,51,52,
        53,54,55,56,57,58,59,61,62,63,64,65,66,67,68,69,
        70,71,73,74,75,76,77,78,79,81,82,83,84,85,86,88,
        89,90,91,92,94,95,96,97,98,100,101,102,103,105,106,107,
        108,109,111,112,113,114,116,117,118,119,121,122,123,124,126,127,
        128,129,131,132,133,134,136,137,138,139,141,142,143,144,146,147,
        148,149,150,152,153,154,155,157,158,159,160,161,163,164,165,166,
        167,169,170,171,172,173,174,176,177,178,179,180,181,182,184,185,
        186,187,188,189,190,191,192,193,194,196,197,198,199,200,201,202,
        203,204,205,206,207,208,209,210,211,212,213,213,214,215,216,217,
        218,219,220,221,221,222,223,224,225,225,226,227,228,229,229,230,
        231,232,232,233,234,234,235,236,236,237,237,238,239,239,240,240,
        241,241,242,242,243,243,244,244,245,245,246,246,246,247,247,247
    ]

    private static let filmCurveShoulder: [Int] = [
        6,6,6,6,7,7,7,7,7,8,8,8,8,8,9,9,
        9,10,10,10,10,11,11,11,12,12,12,13,13,13,14,14,
        14,15,15,16,16,17,17,18,18,19,19,20,20,21,21,22,
        22,23,24,24,25,26,26,27,28,28,29,30,31,32,32,33,
        34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,
        51,52,53,54,56,57,58,59,61,62,64,65,66,68,69,71,
        72,74,75,77,79,80,82,83,85,87,88,90,92,94,95,97,
        99,101,103,104,106,108,110,112,113,115,117,119,121,123,125,127,
        128,130,132,134,136,138,140,142,143,145,147,149,151,152,154,156,
        158,160,161,163,165,167,168,170,172,173,175,176,178,180,181,183,
        184,186,187,189,190,191,193,194,196,197,198,199,201,202,203,204,
        206,207,208,209,210,211,212,213,214,215,216,217,218,219,220,221,
        222,223,223,224,225,226,227,227,228,229,229,230,231,231,232,233,
        233,234,234,235,235,236,236,237,237,238,238,239,239,240,240,241,
        241,241,242,242,242,243,243,243,244,244,244,245,245,245,245,246,
        246,246,247,247,247,247,247,248,248,248,248,248,249,249,249,249
    ]

    private static let cubeCurves: [[[Int]]] = [
        // 0 -> preset 5: classic_chrome
        [
            [3, 6, 19, 36, 57, 74, 96, 118, 138, 157, 174, 188, 201, 213, 224, 231, 246],
            [5, 5, 15, 35, 52, 73, 93, 114, 134, 152, 169, 182, 195, 206, 217, 227, 239],
            [0, 10, 26, 43, 58, 76, 93, 114, 133, 152, 169, 184, 199, 212, 223, 232, 244]
        ],
        // 1 -> preset 6: agfa_ultra_100
        [
            [5, 15, 21, 32, 48, 70, 92, 112, 131, 149, 166, 182, 197, 213, 228, 241, 253],
            [1, 6, 11, 19, 36, 57, 80, 106, 129, 152, 172, 189, 205, 219, 233, 244, 252],
            [12, 21, 27, 37, 53, 70, 89, 109, 129, 148, 165, 180, 193, 206, 220, 238, 254]
        ],
        // 2 -> preset 7: polaroid_669
        [
            [10, 23, 29, 41, 57, 77, 98, 115, 132, 150, 165, 180, 194, 208, 220, 232, 232],
            [36, 42, 45, 50, 60, 74, 91, 109, 125, 143, 161, 180, 197, 211, 226, 235, 247],
            [92, 92, 92, 92, 92, 92, 92, 105, 123, 144, 165, 185, 201, 215, 225, 231, 237]
        ],
        // 3 -> preset 9: polaroid_px680
        [
            [58, 58, 58, 58, 58, 60, 83, 109, 133, 159, 178, 192, 203, 213, 221, 227, 234],
            [55, 55, 56, 58, 59, 64, 77, 104, 132, 155, 171, 184, 195, 204, 211, 216, 223],
            [57, 57, 57, 57, 59, 74, 94, 117, 135, 148, 160, 168, 174, 187, 195, 200, 204]
        ]
    ]

    private static let cubeMatrix: [[Int]] = [
        [247, -27, 66, 46, 153, 78, 38, 17, 229, 19, 3205, 870],
        [218, 121, -72, -61, 311, -33, -6, 49, 225, -3929, 697, -5668],
        [233, 13, 29, 16, 162, 93, 6, -14, 234, -3579, 3262, 6106],
        [165, 18, 70, 52, 114, 57, 26, 24, 110, 9582, 12128, 9929]
    ]

    private static let acrosCurve: [Int] = [
        4, 12, 31, 55, 79, 101, 122, 141, 158, 173, 187, 200, 213, 225, 236, 247, 252
    ]

    private static func clamp255(_ v: Int) -> Int {
        v < 0 ? 0 : (v > 255 ? 255 : v)
    }

    private static func interp17(_ k: [Int], _ i: Int) -> Int {
        let idx = (i * 16) / 255
        if idx >= 16 { return k[16] }
        let rem = (i * 16) % 255
        return (k[idx] * (255 - rem) + k[idx + 1] * rem + 127) / 255
    }

    private static func colorSlot(_ preset: Int) -> Int {
        switch preset {
        case 5: return 0
        case 6: return 1
        case 7: return 2
        case 9: return 3
        default: return -1
        }
    }

    static func bakeRGBAFloat32(preset: Int, dim: Int) -> Data {
        var red = [Int](repeating: 0, count: 256)
        var green = [Int](repeating: 0, count: 256)
        var blue = [Int](repeating: 0, count: 256)
        let slot = colorSlot(preset)

        for i in 0...255 {
            if slot >= 0 {
                red[i] = interp17(cubeCurves[slot][0], i)
                green[i] = interp17(cubeCurves[slot][1], i)
                blue[i] = interp17(cubeCurves[slot][2], i)
            } else if preset == 8 {
                let v = interp17(acrosCurve, i)
                red[i] = v; green[i] = v; blue[i] = v
            } else if preset == 0 {
                red[i] = filmCurveToe[clamp255(((i * 276) >> 8) + 6)]
                green[i] = filmCurveToe[clamp255(((i * 261) >> 8) + 2)]
                blue[i] = filmCurveToe[clamp255(((i * 241) >> 8) + 4)]
            } else if preset == 1 {
                red[i] = filmCurveToe[clamp255((i * 243) >> 8)]
                green[i] = filmCurveToe[clamp255((i * 251) >> 8)]
                blue[i] = filmCurveToe[clamp255(((i * 286) >> 8) + 5)]
            } else if preset == 2 {
                let s = filmCurveShoulder[i]
                red[i] = clamp255((s * 246) >> 8)
                green[i] = clamp255((s * 271) >> 8)
                blue[i] = clamp255((s * 276) >> 8)
            } else if preset == 3 {
                red[i] = filmCurveToe[clamp255(((i * 294) >> 8) + 8)]
                green[i] = filmCurveToe[clamp255(((i * 266) >> 8) + 4)]
                blue[i] = filmCurveToe[clamp255((i * 225) >> 8)]
            } else {
                let s = filmCurveShoulder[i]
                red[i] = s; green[i] = s; blue[i] = s
            }
        }

        var floats = [Float](repeating: 0, count: dim * dim * dim * 4)
        let maxIdx = dim - 1
        var outIdx = 0
        for bIdx in 0..<dim {
            let b0 = (bIdx * 255 + maxIdx / 2) / maxIdx
            for gIdx in 0..<dim {
                let g0 = (gIdx * 255 + maxIdx / 2) / maxIdx
                for rIdx in 0..<dim {
                    let r0 = (rIdx * 255 + maxIdx / 2) / maxIdx
                    let rOut: Int
                    let gOut: Int
                    let bOut: Int
                    if preset == 4 {
                        let lum = (77 * r0 + 150 * g0 + 29 * b0) >> 8
                        let c = red[lum]
                        rOut = c; gOut = c; bOut = c
                    } else if preset == 8 {
                        let alum = clamp255((79 * r0 + 97 * g0 + 80 * b0) >> 8)
                        let c = red[alum]
                        rOut = c; gOut = c; bOut = c
                    } else if slot >= 0 {
                        let m = cubeMatrix[slot]
                        let zr = clamp255((m[0] * r0 + m[1] * g0 + m[2] * b0 + m[9] + 128) >> 8)
                        let zg = clamp255((m[3] * r0 + m[4] * g0 + m[5] * b0 + m[10] + 128) >> 8)
                        let zb = clamp255((m[6] * r0 + m[7] * g0 + m[8] * b0 + m[11] + 128) >> 8)
                        rOut = red[zr]; gOut = green[zg]; bOut = blue[zb]
                    } else if preset == 2 {
                        let r = red[r0]; let g = green[g0]; let b = blue[b0]
                        let l2 = (77 * r + 150 * g + 29 * b) >> 8
                        rOut = clamp255(l2 + (((r - l2) * 307) >> 8))
                        gOut = clamp255(l2 + (((g - l2) * 307) >> 8))
                        bOut = clamp255(l2 + (((b - l2) * 307) >> 8))
                    } else if preset == 1 {
                        let lum = (77 * r0 + 150 * g0 + 29 * b0) >> 8
                        var r = red[r0]
                        if lum > 195 { r = clamp255(r + (((lum - 195) * 160) >> 8)) }
                        rOut = r; gOut = green[g0]; bOut = blue[b0]
                    } else {
                        rOut = red[r0]; gOut = green[g0]; bOut = blue[b0]
                    }
                    floats[outIdx] = Float(rOut) / 255.0
                    floats[outIdx + 1] = Float(gOut) / 255.0
                    floats[outIdx + 2] = Float(bOut) / 255.0
                    floats[outIdx + 3] = 1.0
                    outIdx += 4
                }
            }
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
#endif
