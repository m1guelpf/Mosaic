import WebKit
import CryptoKit
import Foundation

enum ExtensionCompatScript: Sendable {
	static let internalPortID = "mosaic-internal-compat"
	static let compatFilename = "_mosaic_compat.js"
	static let bootstrapFilename = "_mosaic_sw_bootstrap.js"
	static let contentCleanupFilename = "_mosaic_content_cleanup.js"
	static let suppressInstallCap = "suppressInstall"

	private static let body = loadResource("extension-compat")
	private static let contentCleanupStamped: (stamp: Data, payload: Data) = {
		let bodyData = Data(loadResource("extension-content-cleanup").utf8)
		let stamp = Data("// mosaic-sha256: \(SHA256.hash(data: bodyData).hexString)\n".utf8)
		return (stamp, stamp + bodyData)
	}()

	@MainActor static let embeddedExtensionFrameUserScript = WKUserScript(
		source: "(() => {\n  const SCHEME = \(URL.webExtensionScheme.jsonEncoded);\n\(loadResource("extension-frame-relay"))})();\n",
		injectionTime: .atDocumentStart, forMainFrameOnly: false
	)

	@MainActor static let sharedMultiHostBodyScript = WKUserScript(
		source: """
		(() => {
		  if (typeof location === 'undefined' || location.protocol !== '\(URL.webExtensionScheme):') return;
		  const CAPS = globalThis.__mosaicCapsByHost?.[location.hostname.toLowerCase()];
		  if (!CAPS) return;
		  const PORT_ID = \(internalPortID.jsonEncoded);
		\(body)})();
		""",
		injectionTime: .atDocumentStart,
		forMainFrameOnly: false
	)

	static func makeScript(permissions: Set<String>, suppressInstall: Bool = false) -> String {
		var caps = Dictionary(uniqueKeysWithValues: permissions.map { ($0, true) })
		if suppressInstall { caps[suppressInstallCap] = true }
		return "(() => {\n  const CAPS = \(encodeJSON(caps));\n  const PORT_ID = \(internalPortID.jsonEncoded);\n\(body)})();\n"
	}

	@MainActor
	static func makeMultiHostConfigScript(capsByHost: [String: Set<String>]) -> WKUserScript {
		let map = Dictionary(uniqueKeysWithValues: capsByHost.map { host, perms in
			(host.lowercased(), Dictionary(uniqueKeysWithValues: perms.map { ($0, true) }))
		})
		return WKUserScript(
			source: "globalThis.__mosaicCapsByHost = \(encodeJSON(map));\n",
			injectionTime: .atDocumentStart,
			forMainFrameOnly: false
		)
	}

	static func writeCompatScript(in directoryURL: URL, permissions: Set<String>, suppressInstall: Bool = false) throws {
		let bodyData = Data(makeScript(permissions: permissions, suppressInstall: suppressInstall).utf8)
		let stamp = Data("// mosaic-sha256: \(SHA256.hash(data: bodyData).hexString)\n".utf8)
		try writeStampedData(stamp + bodyData, stamp: stamp, filename: compatFilename, in: directoryURL)
	}

	static func writeContentCleanupScript(in directoryURL: URL) throws {
		try writeStampedData(contentCleanupStamped.payload, stamp: contentCleanupStamped.stamp, filename: contentCleanupFilename, in: directoryURL)
	}

	private static func writeStampedData(_ payload: Data, stamp: Data, filename: String, in directoryURL: URL) throws {
		let url = directoryURL.appending(path: filename, directoryHint: .notDirectory)
		if let handle = try? FileHandle(forReadingFrom: url) {
			defer { try? handle.close() }
			if let prefix = try? handle.read(upToCount: stamp.count), prefix == stamp {
				return
			}
		}
		try MosaicPaths.writePrivateFile(payload, to: url)
	}

	static func writeFiles(
		in directoryURL: URL,
		permissions: Set<String>,
		originalServiceWorker: String?,
		isModuleWorker: Bool
	) throws {
		try writeCompatScript(in: directoryURL, permissions: permissions)
		if let sw = originalServiceWorker {
			let normalized = sw.hasPrefix("/") ? String(sw.dropFirst()) : sw
			let relCompat = "./\(compatFilename)".jsonEncoded
			let relWorker = "./\(normalized)".jsonEncoded
			let bootstrap = isModuleWorker
				? "import \(relCompat);\nimport \(relWorker);\n"
				: "importScripts(\(relCompat), \(relWorker));\n"
			try MosaicPaths.writePrivateFile(
				Data(bootstrap.utf8),
				to: directoryURL.appending(path: bootstrapFilename, directoryHint: .notDirectory)
			)
		}
	}

	private static func loadResource(_ name: String) -> String {
		guard let url = Bundle.module.url(forResource: name, withExtension: "js"),
		      let content = try? String(contentsOf: url, encoding: .utf8) else
		{
			preconditionFailure("Missing bundled \(name).js resource")
		}
		return content
	}

	private static func encodeJSON<T: Encodable>(_ value: T) -> String {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys]
		return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
	}
}
