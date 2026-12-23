import XCTest
import ImageIO
@testable import LiveWallpaper

final class TexDecoderTests: XCTestCase {

    func testJPEGWithEXIFRotationUsesOrientedTextureDimensions() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 16, bitsPerComponent: 8,
                                              bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()),
                                   [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let decoded = try XCTUnwrap(SceneRenderEngine.decodeEncodedRGBA(data as Data))
        XCTAssertEqual(decoded.w, 16)
        XCTAssertEqual(decoded.h, 8)
    }

    // MARK: - Helpers

    private func appendCString(_ s: String, to out: inout [UInt8]) {
        out.append(contentsOf: s.utf8)
        out.append(0)
    }

    private func appendI32(_ v: Int32, to out: inout [UInt8]) {
        let u = UInt32(bitPattern: v)
        out.append(UInt8(u & 0xFF))
        out.append(UInt8((u >> 8) & 0xFF))
        out.append(UInt8((u >> 16) & 0xFF))
        out.append(UInt8((u >> 24) & 0xFF))
    }

    private func makeTexV5B3(
        format: Int32 = 0,
        flags: Int32 = 0,
        texW: Int32 = 2,
        texH: Int32 = 2,
        imgW: Int32 = 2,
        imgH: Int32 = 2,
        imageCount: Int32 = 1,
        freeImageFormat: Int32 = -1,
        mipCount: Int32 = 1,
        mipW: Int32? = nil,
        mipH: Int32? = nil,
        compression: Int32 = 0,
        uncompressedSize: Int32? = nil,
        payload: [UInt8]
    ) -> Data {
        var bytes: [UInt8] = []
        appendCString("TEXV0005", to: &bytes)
        appendCString("TEXI0001", to: &bytes)
        appendI32(format, to: &bytes)
        appendI32(flags, to: &bytes)
        appendI32(texW, to: &bytes)
        appendI32(texH, to: &bytes)
        appendI32(imgW, to: &bytes)
        appendI32(imgH, to: &bytes)
        appendI32(0, to: &bytes) // unk
        appendCString("TEXB0003", to: &bytes)
        appendI32(imageCount, to: &bytes)
        appendI32(freeImageFormat, to: &bytes)
        appendI32(mipCount, to: &bytes)
        appendI32(mipW ?? texW, to: &bytes)
        appendI32(mipH ?? texH, to: &bytes)
        appendI32(compression, to: &bytes)
        appendI32(uncompressedSize ?? Int32(payload.count), to: &bytes)
        appendI32(Int32(payload.count), to: &bytes)
        bytes.append(contentsOf: payload)
        return Data(bytes)
    }

    // MARK: - LZ4 Block Decompression

    func testLZ4LiteralsOnlyShort() {
        let input: [UInt8] = [0x50, 0x48, 0x45, 0x4C, 0x4C, 0x4F] // litLen=5, "HELLO"
        let decoded = LZ4.decodeBlock(input, expectedSize: 5)
        XCTAssertEqual(decoded, [0x48, 0x45, 0x4C, 0x4C, 0x4F])
    }

    func testLZ4LiteralsOnlyExtendedLength() {
        let literals = Array(UInt8(0)..<UInt8(20))
        // token: litLen=15 (0xF0), extra byte 5 -> 20 literals
        var input: [UInt8] = [0xF0, 5]
        input.append(contentsOf: literals)
        let decoded = LZ4.decodeBlock(input, expectedSize: 20)
        XCTAssertEqual(decoded, literals)
    }

    func testLZ4MatchCopy() {
        // 4 literals [1,2,3,4], match offset=4, matchLen=0+4=4 -> repeats [1,2,3,4], then 2 literals [9,10]
        let input: [UInt8] = [
            0x40, 1, 2, 3, 4,   // 4 literals, match nibble=0 (+4 = 4)
            0x04, 0x00,         // offset = 4 (little-endian)
            0x20, 9, 10         // 2 trailing literals
        ]
        let decoded = LZ4.decodeBlock(input, expectedSize: 10)
        XCTAssertEqual(decoded, [1, 2, 3, 4, 1, 2, 3, 4, 9, 10])
    }

    func testLZ4OverlappingRLEMatchOffsetOne() {
        // 1 literal 0xAA, offset=1, matchLen=6+4=10 -> 11 copies of 0xAA
        let input: [UInt8] = [0x16, 0xAA, 0x01, 0x00]
        let decoded = LZ4.decodeBlock(input, expectedSize: 11)
        XCTAssertEqual(decoded, [UInt8](repeating: 0xAA, count: 11))
    }

    func testLZ4OverlappingRepeatingPatternOffsetTwo() {
        // 2 literals [0x12, 0x34], offset=2, matchLen=4+4=8 -> 10 bytes alternating
        let input: [UInt8] = [0x24, 0x12, 0x34, 0x02, 0x00]
        let decoded = LZ4.decodeBlock(input, expectedSize: 10)
        XCTAssertEqual(decoded, [0x12, 0x34, 0x12, 0x34, 0x12, 0x34, 0x12, 0x34, 0x12, 0x34])
    }

    func testLZ4RejectsCorruptAndOversizedInputs() {
        // Non-positive expectedSize
        XCTAssertNil(LZ4.decodeBlock([0x10, 0xAA], expectedSize: 0))
        XCTAssertNil(LZ4.decodeBlock([0x10, 0xAA], expectedSize: -1))

        // Zero offset is invalid in LZ4
        XCTAssertNil(LZ4.decodeBlock([0x10, 0xAA, 0x00, 0x00], expectedSize: 16))

        // Backreference offset past start of output buffer
        XCTAssertNil(LZ4.decodeBlock([0x10, 0xAA, 0x05, 0x00], expectedSize: 16))

        // Literals exceeding expectedSize
        XCTAssertNil(LZ4.decodeBlock([0x50, 1, 2, 3, 4, 5], expectedSize: 3))

        // Match expansion exceeding expectedSize (decompression bomb)
        XCTAssertNil(LZ4.decodeBlock([0x1F, 0xAA, 0x01, 0x00, 0xFF, 0x00], expectedSize: 16))
    }

    // MARK: - Header Parsing

    func testHeaderWHAndHeaderInfoWithMinimalTexV5B3() {
        let pixels = [UInt8](repeating: 0x80, count: 4 * 4 * 4)
        let blob = makeTexV5B3(
            format: 0,
            flags: Int32(TexFlags.noInterpolation | TexFlags.clampUVs),
            texW: 4,
            texH: 4,
            imgW: 3,
            imgH: 2,
            freeImageFormat: -1,
            payload: pixels
        )

        let wh = TexDecoder.headerWH(blob)
        XCTAssertNotNil(wh)
        XCTAssertEqual(wh?.texW, 4)
        XCTAssertEqual(wh?.texH, 4)
        XCTAssertEqual(wh?.imgW, 3)
        XCTAssertEqual(wh?.imgH, 2)

        let info = TexDecoder.headerInfo(blob)
        XCTAssertNotNil(info)
        XCTAssertEqual(info?.texW, 4)
        XCTAssertEqual(info?.texH, 4)
        XCTAssertEqual(info?.imgW, 3)
        XCTAssertEqual(info?.imgH, 2)
        XCTAssertEqual(info?.freeImage, false)
    }

    func testHeaderInfoDetectsFreeImageFormat() {
        let blob = makeTexV5B3(
            format: 0,
            texW: 8,
            texH: 8,
            imgW: 6,
            imgH: 5,
            freeImageFormat: 13, // PNG
            payload: [0x89, 0x50, 0x4E, 0x47]
        )
        let info = TexDecoder.headerInfo(blob)
        XCTAssertNotNil(info)
        XCTAssertEqual(info?.texW, 8)
        XCTAssertEqual(info?.texH, 8)
        XCTAssertEqual(info?.imgW, 6)
        XCTAssertEqual(info?.imgH, 5)
        XCTAssertEqual(info?.freeImage, true)
    }

    func testInvalidMagicAndTruncatedHeaderRejected() {
        let badMagic = Data("NOPE0001\0TEXI0001\0".utf8)
        XCTAssertNil(TexDecoder.headerWH(badMagic))
        XCTAssertNil(TexDecoder.headerInfo(badMagic))
        XCTAssertNil(TexDecoder.decodeFirstMip(badMagic))

        let empty = Data()
        XCTAssertNil(TexDecoder.headerWH(empty))
        XCTAssertNil(TexDecoder.headerInfo(empty))
        XCTAssertNil(TexDecoder.decodeFirstMip(empty))

        // Valid TEXV/TEXI magic but truncated before dimensions
        let truncated = Data("TEXV0005\0TEXI0001\0\u{00}\u{00}".utf8)
        XCTAssertNil(TexDecoder.headerWH(truncated))
        XCTAssertNil(TexDecoder.headerInfo(truncated))
        XCTAssertNil(TexDecoder.decodeFirstMip(truncated))
    }

    // MARK: - Mip Decoding

    func testDecodeTinyUncompressedRGBA8MipWithFlags() {
        let pixels: [UInt8] = [
            255,   0,   0, 255,   0, 255,   0, 255,
              0,   0, 255, 255, 255, 255, 255, 128
        ]
        let flagsRaw = Int32(TexFlags.noInterpolation | TexFlags.clampUVs)
        let blob = makeTexV5B3(
            format: 0,
            flags: flagsRaw,
            texW: 2,
            texH: 2,
            imgW: 2,
            imgH: 2,
            compression: 0,
            payload: pixels
        )

        guard let result = TexDecoder.decodeFirstMipWithFlags(blob) else {
            return XCTFail("Expected RGBA8 mip to decode")
        }
        XCTAssertTrue(result.flags.nearest)
        XCTAssertTrue(result.flags.clamp)

        guard case .rgba8(let outPixels, let width, let height) = result.tex else {
            return XCTFail("Expected .rgba8 decoded texture")
        }
        XCTAssertEqual(width, 2)
        XCTAssertEqual(height, 2)
        XCTAssertEqual(outPixels, pixels)
    }

    func testDecodeRGBA8CropsPOTContainerToImageDimensions() {
        // 4x4 container with imgW=2, imgH=2 in top-left quadrant
        var container = [UInt8](repeating: 0, count: 4 * 4 * 4)
        // Row 0: (10,20,30,40), (50,60,70,80), padding, padding
        container[0..<8] = [10, 20, 30, 40, 50, 60, 70, 80]
        // Row 1 (offset 16): (90,100,110,120), (130,140,150,160)
        container[16..<24] = [90, 100, 110, 120, 130, 140, 150, 160]

        let blob = makeTexV5B3(
            format: 0,
            texW: 4,
            texH: 4,
            imgW: 2,
            imgH: 2,
            compression: 0,
            payload: container
        )

        guard case .rgba8(let outPixels, let width, let height)? = TexDecoder.decodeFirstMip(blob) else {
            return XCTFail("Expected cropped .rgba8 texture")
        }
        XCTAssertEqual(width, 2)
        XCTAssertEqual(height, 2)
        XCTAssertEqual(outPixels, [
            10, 20, 30, 40, 50, 60, 70, 80,
            90, 100, 110, 120, 130, 140, 150, 160
        ])
    }

    func testDecodeLZ4CompressedRGBA8Mip() {
        // 2x2 RGBA8 (16 bytes) where all 4 pixels are [11, 22, 33, 44]
        // LZ4 block: 4 literals [11,22,33,44], offset=4, matchLen=8+4=12 -> total 16 bytes
        let lz4Payload: [UInt8] = [0x48, 11, 22, 33, 44, 0x04, 0x00]
        let blob = makeTexV5B3(
            format: 0,
            texW: 2,
            texH: 2,
            imgW: 2,
            imgH: 2,
            compression: 1,
            uncompressedSize: 16,
            payload: lz4Payload
        )

        guard case .rgba8(let outPixels, let width, let height)? = TexDecoder.decodeFirstMip(blob) else {
            return XCTFail("Expected LZ4-compressed .rgba8 texture to decode")
        }
        XCTAssertEqual(width, 2)
        XCTAssertEqual(height, 2)
        XCTAssertEqual(outPixels, [
            11, 22, 33, 44, 11, 22, 33, 44,
            11, 22, 33, 44, 11, 22, 33, 44
        ])
    }

    func testDecodeRejectsTruncatedOrCorruptLZ4Mip() {
        // Claims szU=16 but compressed block only yields 4 literal bytes
        let shortPayload: [UInt8] = [0x40, 1, 2, 3, 4]
        let shortBlob = makeTexV5B3(
            format: 0,
            texW: 2,
            texH: 2,
            imgW: 2,
            imgH: 2,
            compression: 1,
            uncompressedSize: 16,
            payload: shortPayload
        )
        XCTAssertNil(TexDecoder.decodeFirstMip(shortBlob))

        // Corrupt backreference offset=0
        let corruptPayload: [UInt8] = [0x10, 0xFF, 0x00, 0x00]
        let corruptBlob = makeTexV5B3(
            format: 0,
            texW: 2,
            texH: 2,
            imgW: 2,
            imgH: 2,
            compression: 1,
            uncompressedSize: 16,
            payload: corruptPayload
        )
        XCTAssertNil(TexDecoder.decodeFirstMip(corruptBlob))
    }

    func testDecodeRejectsExcessiveDimensionsWithoutOverflow() {
        let blob = makeTexV5B3(
            format: 0,
            texW: Int32.max,
            texH: Int32.max,
            imgW: Int32.max,
            imgH: Int32.max,
            mipW: Int32(TexDecoder.maxDimension + 1),
            mipH: Int32(TexDecoder.maxDimension + 1),
            compression: 0,
            payload: [1, 2, 3, 4]
        )
        XCTAssertNil(TexDecoder.decodeFirstMip(blob))
    }

    func testDecodeRG88ColorVsDataTextureSemantics() {
        // 1x1 RG88 pixel: R=200, G=100
        let blob = makeTexV5B3(
            format: 8,
            texW: 1,
            texH: 1,
            imgW: 1,
            imgH: 1,
            compression: 0,
            payload: [200, 100]
        )

        guard case .rgba8(let colorPixels, 1, 1)? = TexDecoder.decodeFirstMipWithFlags(blob, dataTexture: false)?.tex else {
            return XCTFail("Expected RG88 color texture")
        }
        XCTAssertEqual(colorPixels, [200, 200, 200, 100])

        guard case .rgba8(let dataPixels, 1, 1)? = TexDecoder.decodeFirstMipWithFlags(blob, dataTexture: true)?.tex else {
            return XCTFail("Expected RG88 data texture")
        }
        XCTAssertEqual(dataPixels, [200, 100, 0, 255])
    }
}

extension TexDecoderTests {
    func testVideoInNonZeroOffsetPackageSlice() {
        let mp4 = [UInt8](arrayLiteral: 0, 0, 0, 24) + Array("ftypisom".utf8) + [UInt8](repeating: 0, count: 1024)
        let tex = makeTexV5B3(flags: 32, freeImageFormat: 35, payload: mp4)
        let data = Data(repeating: 0, count: 70) + tex + Data(repeating: 255, count: 64)
        let view = data[70..<(70 + tex.count)]
        XCTAssertTrue(TexDecoder.isVideoTexture(view))
        XCTAssertFalse(TexDecoder.isVideoTexture(view.prefix(21)))
        XCTAssertFalse(TexDecoder.isVideoTexture(makeTexV5B3(payload: [0, 1, 2])))
        XCTAssertNil(TexDecoder.decodeFirstMip(view.dropLast()))
        guard case let .video(result)? = TexDecoder.decodeFirstMip(view) else {
            return XCTFail("Failed to decode video texture from package")
        }
        XCTAssertEqual(result, Data(mp4))
    }
}
