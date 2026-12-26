import CoreGraphics
import Foundation
import ImageIO
@testable import ReqlingKit
import UniformTypeIdentifiers
import XCTest

extension ResponseBodyShaperTests {
    func testABitmapDecodesNoLargerThanItIsShown() throws {
        for (width, height, expected) in [(3, 2, CGSize(width: 3, height: 2)), (8_192, 2_048, CGSize(width: 4_096, height: 1_024))] {
            let shaped = try ResponseBodyShaper.shape(try png(width: width, height: height), as: .image, mode: .raw)

            guard case .image(let image) = shaped.content else {
                return XCTFail("\(shaped.content)")
            }
            XCTAssertEqual(CGSize(width: image.width, height: image.height), expected)
            XCTAssertEqual(shaped.format, .image)
        }
    }

    func testCommonBitmapTypesDecode() throws {
        for type in [UTType.jpeg, .gif, .tiff, .bmp, .ico, .icns] {
            XCTAssertNotNil(ResponseImage.decode(try encoded(type, width: 32, height: 32)), type.identifier)
        }
        let webP = try XCTUnwrap(Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"))
        XCTAssertNotNil(ResponseImage.decode(webP))
    }

    func testAPhotoIsTurnedAsItsMetadataSays() throws {
        let photo = try encoded(.jpeg, width: 30, height: 20, properties: [kCGImagePropertyOrientation: 6])

        let image = try XCTUnwrap(ResponseImage.decode(photo))
        XCTAssertEqual([image.width, image.height], [20, 30])
    }

    func testAnImageOfTooManyPixelsIsNotDecoded() throws {
        let image = try png(width: 20, height: 10)

        XCTAssertNotNil(ResponseImage.decode(image, maximumPixels: 200))
        XCTAssertNil(ResponseImage.decode(image, maximumPixels: 199))
    }

    /// Drawing one can take forever: an SVG of nested `<use>` doubles its shapes at each level.
    func testAnImageMadeOfDrawingCommandsIsNeverDrawn() throws {
        let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"9\" height=\"9\"><rect width=\"9\" height=\"9\"/></svg>".utf8)
        XCTAssertEqual(ResponseBodyShaper.classify(svg, contentType: "image/svg+xml; charset=utf-8"), .xml)
        XCTAssertEqual(text(try ResponseBodyShaper.shape(svg, as: .image, mode: .raw)), String(bytes: svg, encoding: .utf8))

        let pdf = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 9, height: 9)
        let context = try XCTUnwrap(CGDataConsumer(data: pdf).flatMap { CGContext(consumer: $0, mediaBox: &page, nil) })
        context.beginPDFPage(nil)
        context.fill(page)
        context.endPDFPage()
        context.closePDF()
        XCTAssertNil(ResponseImage.decode(pdf as Data))

        // A PICT that paints one rectangle, after the 512 bytes that start every one.
        let words: [UInt16] = [
            0, 0, 0, 9, 9, 0x0011, 0x02FF, 0x0C00, 0xFFFE, 0, 0x0048, 0, 0x0048, 0, 0, 0, 9, 9, 0, 0,
            0x0001, 0x000A, 0, 0, 9, 9, 0x0031, 0, 0, 9, 9, 0x00FF
        ]
        let pict = Data(count: 512) + words.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        XCTAssertEqual(CGImageSourceCreateWithData(pict as CFData, nil).flatMap(CGImageSourceGetType) as String?, "com.apple.pict")
        XCTAssertNil(ResponseImage.decode(pict))
    }

    /// ImageIO decodes a JPEG XL's hidden layers too, and an AVIF's overlay as often as others use it.
    func testABitmapThatCanHideMoreWorkIsNotDecoded() throws {
        for (type, base64) in [
            ("public.jpeg-xl", "/wr4B/4NCIMEDABLIBg="),
            ("public.avif", """
            AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUEAAAE/bWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAAAAAAAOcGl0bQAAAAAA\
            AQAAACxpbG9jAAAAAEQAAAIAAQAAAAEAAAFnAAAAIgACAAAAAQAAAYkAAAAeAAAAOGlpbmYAAAAAAAIAAAAVaW5mZQIAAAAAAQAAaW92bAAAAAAVaW5mZQIA\
            AAEAAgAAYXYwMQAAAAAcaXJlZgAAAAAAAAAQZGltZwABAAIAAgACAAAAhGlwcnAAAABfaXBjbwAAABRpc3BlAAAAAAAAABAAAAAQAAAAEHBpeGkAAAAAAwgI\
            CAAAAAxhdjFDgSAAAAAAABNjb2xybmNseAABAA0ABoAAAAAUaXNwZQAAAAAAAAAQAAAAEAAAAB1pcG1hAAAAAAAAAAIAAQMFAgQAAgQBAoMEAAAASG1kYXQA\
            Af//////////AAAAEAAAABAAAAAAAAAAAAAAAAAAAAAAEgAKCDgM/9pAQ0GkMhAXgmMEwkkkkkgAAAA61vkE
            """)
        ] {
            let data = try XCTUnwrap(Data(base64Encoded: base64), type)
            XCTAssertEqual(CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) as String?, type)

            XCTAssertNil(ResponseImage.decode(data), type)
        }
    }

    func testAnOverlayIsFoundInEveryFormOfItsEntry() {
        for gap in [8, 10, 16, 18] {
            let file = Data("....infe".utf8) + Data(count: gap) + Data("iovl".utf8)

            XCTAssertTrue(ResponseImage.hasOverlay(file.dropFirst(4)), "\(gap)")
            XCTAssertFalse(ResponseImage.hasOverlay(file.dropFirst(5)), "\(gap)")
        }
    }

    private func png(width: Int, height: Int) throws -> Data {
        try encoded(.png, width: width, height: height)
    }

    private func encoded(_ type: UTType, width: Int, height: Int, properties: [CFString: Any] = [:]) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
