import Foundation
import Testing
import CLibRaw

@Suite("LibRawTests")
struct LibRawTests {
    @Test("CLibRaw returns clean error for missing file without crashing")
    func testMissingFileReturnsError() {
        var result = "/nonexistent/path/test.ARW".withCString { cPath in
            sfc_libraw_decode_file(cPath, 1)
        }
        defer { sfc_libraw_free_result(&result) }
        #expect(result.error_code != 0)
        #expect(result.rgba16_data == nil)
    }

    @Test("CLibRaw decodes real A7M5 ARW into 16-bit RGBA when external sample is mounted")
    func testRealA7M5ARWIfAvailable() {
        let samplePath = "/Volumes/p图专用/20261205深圳/DSC02431.ARW"
        guard FileManager.default.fileExists(atPath: samplePath) else {
            return
        }
        var result = samplePath.withCString { cPath in
            sfc_libraw_decode_file(cPath, 1)
        }
        defer { sfc_libraw_free_result(&result) }
        #expect(result.error_code == 0)
        #expect(result.rgba16_data != nil)
        #expect(result.width > 1000)
        #expect(result.height > 1000)
        let model = withUnsafePointer(to: &result.camera_model) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
        }
        #expect(model.contains("ILCE-7M5"))
    }
}
