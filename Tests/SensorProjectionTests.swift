import Foundation
import Testing
import simd
@testable import LipSyncCore

struct SensorProjectionTests {
    let k = simd_float3x3([800, 0, 0], [0, 800, 0], [96, 80, 1])
    let resolution = CGSize(width: 192, height: 160)
    let point: SIMD4<Float> = [0.01, 0.02, -0.4, 1]

    @Test func pixelCentersAndNativeAxesMatchAcrossDifferentResolutions() throws {
        let rgb = try #require(SensorProjection(intrinsics: k, resolution: resolution, width: 192, height: 160))
        let colorPoint = try #require(rgb.project(point))
        #expect(distance(colorPoint, [116, 40]) < 1e-5)
        for factor in [2, 3, 4] {
            let depth = try #require(rgb.resized(width: 192 / factor, height: 160 / factor))
            let scale = SIMD2<Float>(Float(192 / factor) / 192, Float(160 / factor) / 160)
            let pixel = try #require(depth.project(point))
            #expect(distance(pixel, (colorPoint + 0.5) * scale - 0.5) < 1e-5)
        }
        #expect(rgb.project([0, 0, 0.1, 1]) == nil)
        #expect(rgb.project([.nan, 0, -0.4, 1]) == nil)
        #expect(rgb.project([.infinity, 0, -0.4, 1]) == nil)
        #expect(rgb.project([0.05, 0, -0.4, 1]) == nil)
        #expect(rgb.resized(width: 80, height: 96) == nil)
    }

    @Test func usesForwardLensTableAroundItsOwnCenterBeforeResizing() throws {
        let rgb = try #require(SensorProjection(intrinsics: k, resolution: resolution, width: 192, height: 160,
                                                lensCenter: CGPoint(x: 90, y: 84), lensTable: [0, 0.1, 0.15]))
        let ray = SIMD2<Float>(116.5, 40.5) - [90, 84]
        let radius = length(ray) / length(SIMD2<Float>(102, 84))
        let source = SIMD2<Float>(116, 40) + ray * (radius * 0.2)
        let depth = try #require(rgb.resized(width: 96, height: 80))
        let sample = try #require(depth.project(point))
        #expect(distance(sample, (source + 0.5) / 2 - 0.5) < 1e-5)
        #expect(distance(try #require(rgb.project(point)), source) < 1e-5)
        #expect(SensorProjection(intrinsics: k, resolution: resolution, width: 96, height: 80,
                                 lensCenter: CGPoint(x: 90, y: 84), lensTable: [.nan, 0]) == nil)
    }

    @Test func sparseLensUpdatesDoNotToggleRegistrationOrFreezeIntrinsics() throws {
        var sensor = SensorRegistration()
        let data = [Float(0.1), 0.1].withUnsafeBytes { Data($0) }
        let lens = SensorRegistration.Lens(reference: CGSize(width: 384, height: 320),
                                           center: CGPoint(x: 193, y: 161), data: data)
        let calibratedValue = sensor.projection(intrinsics: k, resolution: resolution, update: lens)
        let calibrated = try #require(calibratedValue)
        let pixel = try #require(calibrated.project(point))
        #expect(distance(pixel, [118, 36]) < 1e-5)
        let sparseValue = sensor.projection(intrinsics: k, resolution: resolution, update: nil)
        let sparse = try #require(sparseValue)
        #expect(sparse.project(point) == pixel)
        var shifted = k
        shifted.columns.2.x += 1
        let changedValue = sensor.projection(intrinsics: shifted, resolution: resolution, update: nil)
        let changed = try #require(changedValue)
        #expect(distance(try #require(changed.project(point)), [119.1, 36]) < 1e-5)
        let bad = SensorRegistration.Lens(reference: resolution, center: .zero, data: Data([1, 2, 3]))
        let invalidLens = sensor.projection(intrinsics: k, resolution: resolution, update: bad)
        #expect(invalidLens == nil)
        let fallbackValue = sensor.projection(intrinsics: k, resolution: resolution, update: nil)
        let fallback = try #require(fallbackValue)
        #expect(!fallback.hasLens)
        let invalidSize = sensor.projection(intrinsics: k, resolution: CGSize(width: CGFloat.nan, height: 12), update: nil)
        #expect(invalidSize == nil)
    }

    @Test func metricRaysUndoRadialWarpAndRejectFoldedCalibration() throws {
        for table: [Float] in [[], [0, 0.01, 0.06, 0.08], [0, -0.01, -0.05, -0.1]] {
            let sensor = try #require(SensorProjection(intrinsics: k, resolution: resolution, width: 192, height: 160,
                                                        lensCenter: CGPoint(x: 90, y: 82), lensTable: table))
            for pixel: SIMD2<Float> in [[89.5, 81.5], [27.5, 131.7], [106, 90], [155, 31]] {
                let ray = try #require(sensor.ray(at: pixel))
                #expect(ray.z == -1)
                let sample = try #require(sensor.project(SIMD4(ray * 0.398, 1)))
                #expect(distance(sample, pixel) < 0.0001)
            }
            #expect(sensor.ray(at: [.nan, 90]) == nil)
            #expect(sensor.ray(at: [-0.1, 90]) == nil)
        }
        #expect(SensorProjection(intrinsics: k, resolution: resolution, width: 192, height: 160,
                                 lensCenter: CGPoint(x: 90, y: 82), lensTable: [0, 0, -0.9]) == nil)
    }
}
