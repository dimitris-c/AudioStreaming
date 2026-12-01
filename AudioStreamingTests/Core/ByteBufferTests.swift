//
// Copyright © Blockchain Luxembourg S.A. All rights reserved.

import XCTest
@testable import AudioStreaming

final class ByteBufferTests: XCTestCase {
    func testWriteAndReadBytes() {
        var buffer = ByteBuffer(size: 10)

        // Write bytes to the buffer
        let testData = Data([0x01, 0x02, 0x03, 0x04])
        buffer.writeBytes(testData)
        buffer.rewind()

        // Read the written bytes
        do {
            let readData = try buffer.readBytes(4)
            XCTAssertEqual(readData, testData)
        } catch {
            XCTFail("Error reading bytes: \(error)")
        }
    }

    func testWriteAndReadInteger() {
        var buffer = ByteBuffer(size: 8)

        // Write integer to the buffer
        let testInteger: UInt32 = 123_456_789
        buffer.put(testInteger)
        buffer.rewind()

        // Read the written integer
        do {
            let readInteger: UInt32 = try buffer.getInteger()
            XCTAssertEqual(readInteger, testInteger.bigEndian)
        } catch {
            XCTFail("Error reading integer: \(error)")
        }
    }

    func testWriteAndReadFloat() {
        var buffer = ByteBuffer(size: 8)

        // Write float to the buffer
        let testFloat: Float = 123.456
        buffer.put(testFloat)
        buffer.rewind()

        // Read the written float
        do {
            let readFloat: Float = try buffer.getFloat()
            XCTAssertEqual(readFloat, testFloat, accuracy: 0.001)
        } catch {
            XCTFail("Error reading float: \(error)")
        }
    }

    func testWriteAndReadDouble() {
        var buffer = ByteBuffer(size: 8)

        // Write double to the buffer
        let testDouble = 123.456
        buffer.put(testDouble)
        buffer.rewind()

        // Read the written double
        do {
            let readDouble: Double = try buffer.getDouble()
            XCTAssertEqual(readDouble, testDouble, accuracy: 0.001)
        } catch {
            XCTFail("Error reading double: \(error)")
        }
    }
}

final class MisalignedReadTests: XCTestCase {
    // An mp4 atom header (size, type) followed by a 64-bit extended size, placed one
    // byte past an 8-byte-aligned address so every integer field is misaligned.
    private let atomBytes: [UInt8] = [
        0x00, 0x00, 0x00, 0x01, // size = 1 (extended size follows)
        0x6D, 0x6F, 0x6F, 0x76, // "moov"
        0x00, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, // extended size
    ]

    private func withMisalignedBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: atomBytes.count + 1, alignment: 8)
        defer { storage.deallocate() }
        let misaligned = UnsafeMutableRawBufferPointer(rebasing: storage[1...])
        misaligned.copyBytes(from: atomBytes)
        XCTAssertNotEqual(Int(bitPattern: misaligned.baseAddress) % MemoryLayout<UInt32>.alignment, 0)
        return try body(UnsafeRawBufferPointer(misaligned))
    }

    func test_LoadBigEndian_Reads_Atom_Fields_From_Misaligned_Buffer() {
        withMisalignedBytes { bytes in
            XCTAssertEqual(bytes.loadBigEndian(fromByteOffset: 0, as: UInt32.self), 1)
            XCTAssertEqual(bytes.loadBigEndian(fromByteOffset: 4, as: UInt32.self), 0x6D6F_6F76)
            XCTAssertEqual(bytes.loadBigEndian(fromByteOffset: 8, as: UInt64.self), 0x0000_0001_0203_0405)
        }
    }

    func test_Integer_From_Data_Reads_Misaligned_Slices() {
        let data = Data([0xFF] + atomBytes)
        XCTAssertEqual(UInt32(data: data[1 ..< 5]).bigEndian, 1)
        XCTAssertEqual(UInt32(data: data[5 ..< 9]).bigEndian, 0x6D6F_6F76)
        XCTAssertEqual(UInt64(data: data[9 ..< 17]).bigEndian, 0x0000_0001_0203_0405)
        // Shorter input is zero-padded at the front.
        XCTAssertEqual(UInt32(data: Data([0x01, 0x02])), UInt32(littleEndian: 0x0201_0000))
    }
}
