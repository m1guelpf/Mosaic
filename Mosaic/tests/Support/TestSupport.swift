import Darwin
import Testing
import Security
import CryptoKit
import Foundation
import Compression
@testable import Mosaic
import Dependencies
import ZIPFoundation
import DependenciesTestSupport

let testBaseDate = Date(timeIntervalSince1970: 1_750_000_000)

enum CoreSuite {
	@Suite(
		.dependencies {
			$0.uuid = .incrementing
			$0.date = .constant(testBaseDate)
			try $0.bootstrapDatabase()
		}
	)
	struct Store {}
}

@Suite(
	.dependencies {
		$0.uuid = .init { UUID() }
		$0.date = .constant(testBaseDate)
		$0.continuousClock = ContinuousClock()
		try $0.bootstrapDatabase()
	}
)
struct LiveSuite {}

func withTempDirectory<T>(_ prefix: String = "mosaic-test", _ body: (URL) throws -> T) throws -> T {
	let dir = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
	try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
	defer { try? FileManager.default.removeItem(at: dir) }
	return try body(dir)
}

func withTempDirectory<T>(
	_ prefix: String = "mosaic-test",
	isolation _: isolated (any Actor)? = #isolation,
	_ body: (URL) async throws -> T
) async throws -> T {
	let dir = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
	try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
	defer { try? FileManager.default.removeItem(at: dir) }
	return try await body(dir)
}

@MainActor
func eventually(
	timeout: Duration = .seconds(10),
	interval: Duration = .milliseconds(25),
	_ condition: @MainActor () async -> Bool
) async -> Bool {
	let deadline = ContinuousClock.now + timeout
	while ContinuousClock.now < deadline {
		if await condition() {
			return true
		}
		try? await Task.sleep(for: interval)
	}
	return await condition()
}

@MainActor
final class TestGate {
	private var enteredCont: CheckedContinuation<Void, Never>?
	private var releaseCont: CheckedContinuation<Void, Never>?
	private var hasEntered = false
	private var isReleased = false

	func waitAndPass() async {
		hasEntered = true
		enteredCont?.resume()
		enteredCont = nil
		guard !isReleased else { return }
		await withCheckedContinuation { releaseCont = $0 }
	}

	func waitUntilEntered() async {
		guard !hasEntered else { return }
		await withCheckedContinuation { enteredCont = $0 }
	}

	func release() {
		isReleased = true
		releaseCont?.resume()
		releaseCont = nil
	}
}

// MARK: - Model Stubs

extension TabRecord {
	static func stub(
		id: UUID = UUID(),
		profileID: UUID = UUID(),
		spaceID: UUID? = UUID(),
		kind: TabKind = .today,
		title: String = "Page",
		url: String = "https://example.com/",
		pinnedURL: String? = nil,
		createdOffset: TimeInterval = -600,
		lastActivatedOffset: TimeInterval? = nil,
		lastNavigatedOffset: TimeInterval? = nil,
		customTitle: String? = nil
	) -> TabRecord {
		TabRecord(
			id: id, profileID: profileID, spaceID: spaceID, kind: kind, title: title, url: url,
			pinnedURL: pinnedURL,
			createdAt: testBaseDate.addingTimeInterval(createdOffset),
			lastActivatedAt: lastActivatedOffset.map { testBaseDate.addingTimeInterval($0) },
			lastNavigatedAt: lastNavigatedOffset.map { testBaseDate.addingTimeInterval($0) },
			customTitle: customTitle
		)
	}
}

extension HistoryVisit {
	static func stub(
		profileID: UUID = UUID(),
		url: String,
		title: String = "Page",
		host: String? = nil,
		visitedOffset: TimeInterval = 0,
		visitCount: Int = 1,
		typedCount: Int = 0
	) -> HistoryVisit {
		HistoryVisit(
			id: UUID(), profileID: profileID, url: url, title: title,
			host: host ?? URL(string: url)?.host ?? "",
			visitedAt: testBaseDate.addingTimeInterval(visitedOffset),
			visitCount: visitCount, typedCount: typedCount
		)
	}
}

extension TabLifecycleCandidate {
	static func stub(
		id: UUID = UUID(),
		kind: TabKind = .today,
		sleepState: TabSleepState = .warm,
		idleSeconds: TimeInterval = 30,
		isExempt: Bool = false,
		isHibernationProtected: Bool = false,
		footprintMB: UInt64 = 100,
		runningServiceWorkers: Bool = false,
		sharedProcessCount: Int = 1
	) -> TabLifecycleCandidate {
		TabLifecycleCandidate(
			tabID: id, kind: kind, sleepState: sleepState,
			idleSince: testBaseDate.addingTimeInterval(-idleSeconds),
			isExempt: isExempt,
			isHibernationProtected: isHibernationProtected,
			physicalFootprintBytes: footprintMB * 1024 * 1024,
			runningServiceWorkers: runningServiceWorkers,
			sharedProcessWebViewCount: sharedProcessCount
		)
	}
}

// MARK: - CRX3 & ZIP Fixtures

enum CRX3Fixture {
	static func zipFiles(_ files: [String: String]) throws -> Data {
		let archive = try Archive(accessMode: .create)
		for (path, content) in files.sorted(by: { $0.key < $1.key }) {
			let bytes = Data(content.utf8)
			try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { pos, size in
				bytes.subdata(in: Int(pos)..<min(Int(pos) + size, bytes.count))
			}
		}
		return try #require(archive.data)
	}

	static func buildSigned(files: [String: String]) throws -> (crxData: Data, chromeID: String) {
		let key = P256.Signing.PrivateKey()
		let crxID = CRX3Verifier.crxIDForPublicKey(key.publicKey.derRepresentation)
		let crx = try build(zip: zipFiles(files), crxID: crxID, ecdsaKeys: [key])
		return (crx, CRX3Verifier.encodeExtensionID(from: crxID))
	}

	static func build(
		zip: Data,
		crxID: Data,
		rsaKeys: [(SecKey, Data)] = [],
		ecdsaKeys: [P256.Signing.PrivateKey] = []
	) throws -> Data {
		let signedHeader = pbBytes(field: 1, data: crxID)
		var hasher = SHA256()
		hasher.update(data: Data("CRX3 SignedData\0".utf8))
		var len = UInt32(signedHeader.count).littleEndian
		withUnsafeBytes(of: &len) { hasher.update(bufferPointer: $0) }
		hasher.update(data: signedHeader)
		hasher.update(data: zip)
		let digest = hasher.finalize()

		var header = Data()
		for (priv, pubDER) in rsaKeys {
			var err: Unmanaged<CFError>?
			let sig = try #require(SecKeyCreateSignature(priv, .rsaSignatureDigestPKCS1v15SHA256, Data(digest) as CFData, &err) as Data?)
			header.append(pbBytes(field: 2, data: pbBytes(field: 1, data: pubDER) + pbBytes(field: 2, data: sig)))
		}
		for priv in ecdsaKeys {
			let sig = try priv.signature(for: digest).derRepresentation
			header.append(pbBytes(field: 3, data: pbBytes(field: 1, data: priv.publicKey.derRepresentation) + pbBytes(field: 2, data: sig)))
		}
		header.append(pbBytes(field: 10000, data: signedHeader))

		var out = Data("Cr24".utf8)
		appendLE(UInt32(3), to: &out)
		appendLE(UInt32(header.count), to: &out)
		out.append(header)
		out.append(zip)
		return out
	}

	static func wrapRSAPublicKeyAsSPKI(_ pkcs1: Data) -> Data {
		let rsaOID: [UInt8] = [0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00]
		func tlv(_ tag: UInt8, _ content: Data) -> Data {
			var out = Data([tag])
			if content.count < 128 {
				out.append(UInt8(content.count))
			} else if content.count < 256 {
				out.append(contentsOf: [0x81, UInt8(content.count)])
			} else {
				out.append(contentsOf: [0x82, UInt8((content.count >> 8) & 0xFF), UInt8(content.count & 0xFF)])
			}
			return out + content
		}
		return tlv(0x30, Data(rsaOID) + tlv(0x03, Data([0x00]) + pkcs1))
	}

	private static func pbBytes(field: UInt64, data: Data) -> Data {
		var out = Data()
		for var v in [(field << 3) | 2, UInt64(data.count)] {
			while v >= 0x80 {
				out.append(UInt8((v & 0x7F) | 0x80)); v >>= 7
			}
			out.append(UInt8(v))
		}
		return out + data
	}

	private static func appendLE(_ v: UInt32, to data: inout Data) {
		var le = v.littleEndian
		withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
	}
}

enum HostileZipBuilder {
	struct Entry {
		let name: String
		let data: Data
		var compress = false
		var unixMode: mode_t = S_IFREG | 0o644
		var overrideCRC: UInt32? = nil
		var overrideUncompressedSize: UInt32? = nil
	}

	static func build(_ entries: [Entry]) -> Data {
		func put16(_ v: UInt16, _ d: inout Data) {
			var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
		}
		func put32(_ v: UInt32, _ d: inout Data) {
			var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
		}
		func crc32(_ data: Data) -> UInt32 {
			~data.reduce(UInt32(0xFFFF_FFFF)) { acc, b in
				(0..<8).reduce(acc ^ UInt32(b)) { c, _ in (c >> 1) ^ (0xEDB8_8320 & (0 &- (c & 1))) }
			}
		}
		func deflate(_ input: Data) -> Data {
			let cap = max(1024, input.count + 256)
			let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
			defer { dst.deallocate() }
			let n = input.withUnsafeBytes { raw in
				raw.bindMemory(to: UInt8.self).baseAddress.map { compression_encode_buffer(dst, cap, $0, raw.count, nil, COMPRESSION_ZLIB) } ?? 0
			}
			return Data(bytes: dst, count: n)
		}

		var archive = Data(), central = Data()
		for e in entries {
			let name = Data(e.name.utf8)
			let method: UInt16 = e.compress ? 8 : 0
			let payload = e.compress ? deflate(e.data) : e.data
			let crc = e.overrideCRC ?? crc32(e.data)
			let uncomp = e.overrideUncompressedSize ?? UInt32(e.data.count)
			let offset = UInt32(archive.count)

			put32(0x0403_4B50, &archive); put16(20, &archive); put16(0, &archive); put16(method, &archive)
			put32(0, &archive); put32(crc, &archive); put32(UInt32(payload.count), &archive); put32(uncomp, &archive)
			put16(UInt16(name.count), &archive); put16(0, &archive)
			archive.append(name); archive.append(payload)

			put32(0x0201_4B50, &central); put16((3 << 8) | 20, &central); put16(20, &central); put16(0, &central); put16(method, &central)
			put32(0, &central); put32(crc, &central); put32(UInt32(payload.count), &central); put32(uncomp, &central)
			put16(UInt16(name.count), &central); put32(0, &central); put32(0, &central)
			put32(UInt32(e.unixMode) << 16, &central); put32(offset, &central)
			central.append(name)
		}
		let cdOffset = UInt32(archive.count)
		archive.append(central)
		put32(0x0605_4B50, &archive); put32(0, &archive)
		put16(UInt16(entries.count), &archive); put16(UInt16(entries.count), &archive)
		put32(UInt32(central.count), &archive); put32(cdOffset, &archive); put16(0, &archive)
		return archive
	}
}
