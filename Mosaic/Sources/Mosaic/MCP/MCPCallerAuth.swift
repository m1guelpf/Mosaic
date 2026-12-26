import os
import AppKit
import Darwin
import Security
import CryptoKit
import Foundation
import Observation

enum MCPClientTrustKey: Hashable, Codable, Sendable {
	case signed(teamID: String, signingID: String)
	case unsigned(path: String, sha256: String)

	var allowsPermanentGrant: Bool {
		if case .signed = self {
			true
		} else {
			false
		}
	}
}

enum MCPClientApprovalDecision: Equatable, Sendable {
	case alwaysAllow, allowFor24Hours, deny
}

struct MCPClientGrant: Identifiable, Equatable, Codable, Sendable {
	let key: MCPClientTrustKey
	var displayName: String
	var expiresAt: Date?

	var id: MCPClientTrustKey {
		key
	}

	func isActive(at now: Date) -> Bool {
		expiresAt.map { $0 > now } ?? true
	}
}

struct MCPCallerIdentity: Equatable, Sendable {
	let pid: pid_t
	let pidVersion: Int32
	let directPID: pid_t
	let directPIDVersion: Int32
	let bridgePID: pid_t?
	let binaryPath: String
	let displayName: String
	let reportedClientName: String?
	let organizationName: String?
	let trustKey: MCPClientTrustKey

	var isSigned: Bool {
		trustKey.allowsPermanentGrant
	}

	var resolvedAgentName: String {
		let binary = URL(fileURLWithPath: binaryPath).lastPathComponent.lowercased()
		let runtimes: Set = ["node", "bun", "deno", "python", "python3", "ruby", "uv"]
		if runtimes.contains(binary), let reported = reportedClientName?.nonEmptyTrimmed {
			return reported
		}
		return NSRunningApplication(processIdentifier: pid)?.localizedName ?? displayName
	}

	/// Re-checks that the direct caller (its `--mcp` bridge parent link, if any) and resolved root process have not exited or changed.
	func isProcessStillIntact() -> Bool {
		if let bridgePID, Self.parentPID(of: bridgePID) != directPID {
			return false
		}
		guard let directTok = Self.auditToken(for: directPID), Self.pidVersion(of: directTok) == directPIDVersion else { return false }
		if pid != directPID {
			guard let rootTok = Self.auditToken(for: pid), Self.pidVersion(of: rootTok) == pidVersion else { return false }
		}
		return true
	}

	static func resolve(peerToken: audit_token_t, fallbackClientName: String? = nil) -> MCPCallerIdentity? {
		let peerPID = pid(of: peerToken)
		let peerSigning = signingDetails(for: peerToken)

		// If the peer is our own Hardened-Runtime `Mosaic --mcp` helper, authenticate its kernel parent process.
		var directToken = peerToken
		var bridgePID: pid_t?
		if peerPID != getpid(), isOwnBridgeBinary(peerSigning) {
			bridgePID = peerPID
			guard let ppid = parentPID(of: peerPID), let parentToken = auditToken(for: ppid) else { return nil }
			directToken = parentToken
		}

		let directPID = pid(of: directToken)
		let directPIDVersion = pidVersion(of: directToken)

		// Walk up ancestors sharing the exact same verified Team ID (e.g. helper subprocess -> parent .app).
		var rootToken = directToken
		var rootSigning = signingDetails(for: rootToken)
		if let team = rootSigning.verifiedTeamID {
			var cursorPID = directPID
			for _ in 0..<16 {
				guard let ppid = parentPID(of: cursorPID), let parentTok = auditToken(for: ppid) else { break }
				let parentSigning = signingDetails(for: parentTok)
				guard parentSigning.verifiedTeamID == team else { break }
				rootToken = parentTok
				rootSigning = parentSigning
				cursorPID = ppid
			}
		}

		let rawPath = binaryPath(for: rootToken) ?? ""
		let canonicalPath = rawPath.isEmpty ? "" : URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
		let trustKey: MCPClientTrustKey
		if let teamID = rootSigning.verifiedTeamID, let signingID = rootSigning.signingIdentifier, !signingID.isEmpty {
			trustKey = .signed(teamID: teamID, signingID: signingID)
		} else if !canonicalPath.isEmpty, let digest = sha256Hex(ofFileAt: canonicalPath) {
			trustKey = .unsigned(path: canonicalPath, sha256: digest)
		} else {
			return nil
		}

		return MCPCallerIdentity(
			pid: pid(of: rootToken),
			pidVersion: pidVersion(of: rootToken),
			directPID: directPID,
			directPIDVersion: directPIDVersion,
			bridgePID: bridgePID,
			binaryPath: canonicalPath,
			displayName: resolvedDisplayName(binaryPath: canonicalPath, fallback: fallbackClientName),
			reportedClientName: fallbackClientName?.nonEmptyTrimmed,
			organizationName: rootSigning.organizationName,
			trustKey: trustKey
		)
	}

	// MARK: - Darwin & Security.framework Primitives

	private struct SigningDetails: Sendable {
		var isValidLiveCode = false
		var verifiedTeamID: String?
		var signingIdentifier: String?
		var organizationName: String?
		var cdHash: Data?
	}

	private static let currentProcessSigning: SigningDetails = auditToken(for: getpid()).map(signingDetails(for:)) ?? SigningDetails()

	private static func isOwnBridgeBinary(_ peer: SigningDetails) -> Bool {
		guard peer.isValidLiveCode else { return false }
		if let peerCD = peer.cdHash, peerCD == currentProcessSigning.cdHash {
			return true
		}
		if let team = currentProcessSigning.verifiedTeamID,
		   let id = currentProcessSigning.signingIdentifier,
		   peer.verifiedTeamID == team, peer.signingIdentifier == id
		{
			return true
		}
		return false
	}

	static func pid(of token: audit_token_t) -> pid_t {
		pid_t(bitPattern: token.val.5)
	}

	static func pidVersion(of token: audit_token_t) -> Int32 {
		Int32(bitPattern: token.val.7)
	}

	static func parentPID(of pid: pid_t) -> pid_t? {
		var info = proc_bsdinfo()
		let size = Int32(MemoryLayout<proc_bsdinfo>.size)
		guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid > 1 else { return nil }
		return pid_t(info.pbi_ppid)
	}

	static func auditToken(for pid: pid_t) -> audit_token_t? {
		guard pid > 0 else { return nil }
		var taskName: mach_port_name_t = 0
		guard task_name_for_pid(mach_task_self_, pid, &taskName) == KERN_SUCCESS else { return nil }
		defer { mach_port_deallocate(mach_task_self_, taskName) }
		var token = audit_token_t()
		var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
		let kr = withUnsafeMutablePointer(to: &token) {
			$0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
				task_info(taskName, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
			}
		}
		return kr == KERN_SUCCESS ? token : nil
	}

	static func binaryPath(for token: audit_token_t) -> String? {
		var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
		var mutableToken = token
		let len = proc_pidpath_audittoken(&mutableToken, &buf, UInt32(buf.count))
		guard len > 0 else { return nil }
		return String(decoding: buf.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
	}

	private static func signingInfo(for code: SecCode) -> [String: Any]? {
		var staticCode: SecStaticCode?
		guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
		var infoCF: CFDictionary?
		guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess else { return nil }
		return infoCF as? [String: Any]
	}

	private nonisolated(unsafe) static let appleGenericRequirement: SecRequirement? = {
		var req: SecRequirement?
		return SecRequirementCreateWithString("anchor apple generic" as CFString, [], &req) == errSecSuccess ? req : nil
	}()

	private static func signingDetails(for token: audit_token_t) -> SigningDetails {
		var code: SecCode?
		let attrs = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
		guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else { return SigningDetails() }

		var details = SigningDetails()
		details.isValidLiveCode = SecCodeCheckValidity(code, [], nil) == errSecSuccess
		if let info = signingInfo(for: code) {
			let isAdhoc = ((info[kSecCodeInfoFlags as String] as? UInt32 ?? 0) & 0x2) != 0
			let isAppleChain = appleGenericRequirement.map { SecCodeCheckValidity(code, [], $0) == errSecSuccess } == true
			if details.isValidLiveCode, isAppleChain, !isAdhoc,
			   let team = info[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty
			{
				details.verifiedTeamID = team
				details.organizationName = organizationName(from: info)
			}
			details.signingIdentifier = info[kSecCodeInfoIdentifier as String] as? String
			details.cdHash = info[kSecCodeInfoUnique as String] as? Data
		}
		return details
	}

	private static func organizationName(from info: [String: Any]) -> String? {
		guard let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first,
		      let values = SecCertificateCopyValues(leaf, [kSecOIDX509V1SubjectName] as CFArray, nil) as? [String: Any],
		      let subject = values[kSecOIDX509V1SubjectName as String] as? [String: Any],
		      let entries = subject[kSecPropertyKeyValue as String] as? [[String: Any]],
		      let org = entries.first(where: { ($0[kSecPropertyKeyLabel as String] as? String) == (kSecOIDOrganizationName as String) })?[kSecPropertyKeyValue as String] as? String else { return nil }
		return org.nonEmptyTrimmed
	}

	static func sha256Hex(ofFileAt path: String) -> String? {
		(try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)).map { SHA256.hash(data: $0).hexString }
	}

	private static func enclosingAppBundleURL(for binaryPath: String) -> URL? {
		var url = URL(fileURLWithPath: binaryPath)
		while url.pathComponents.count > 1 {
			if url.pathExtension == "app" {
				return url
			}
			url.deleteLastPathComponent()
		}
		return nil
	}

	private static func resolvedDisplayName(binaryPath: String, fallback: String?) -> String {
		if !binaryPath.isEmpty {
			if let appURL = enclosingAppBundleURL(for: binaryPath),
			   let bundle = Bundle(url: appURL),
			   let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
			   ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String),
			   !name.isEmpty
			{
				return name
			}
			let name = URL(fileURLWithPath: binaryPath).lastPathComponent
			if !name.isEmpty {
				return name
			}
		}
		return fallback?.nonEmptyTrimmed ?? "Unknown Client"
	}
}

@MainActor
@Observable
final class MCPClientTrustStore {
	enum Storage: Sendable {
		case keychain(service: String = "build.miguel.Mosaic.mcp", account: String = "allowed-clients")
		case inMemory(OSAllocatedUnfairLock<Data?>)

		static var memory: Self {
			.inMemory(OSAllocatedUnfairLock(initialState: nil))
		}
	}

	static let grant24HourTTL: TimeInterval = 24 * 60 * 60

	private(set) var grants: [MCPClientGrant] = []
	@ObservationIgnored private let storage: Storage
	@ObservationIgnored private let now: () -> Date
	@ObservationIgnored private var inFlightPrompts: [MCPClientTrustKey: Task<Bool, Never>] = [:]
	@ObservationIgnored private var lastPromptTask: Task<Void, Never>?
	@ObservationIgnored var promptHandler: @MainActor (MCPCallerIdentity) async -> MCPClientApprovalDecision

	init(
		storage: Storage = .keychain(),
		now: @escaping () -> Date = { .now },
		promptHandler: (@MainActor (MCPCallerIdentity) async -> MCPClientApprovalDecision)? = nil
	) {
		self.storage = storage
		self.now = now
		self.promptHandler = promptHandler ?? { Self.presentApprovalAlert(for: $0) }
		if let data = loadData(), let decoded = try? JSONDecoder().decode([MCPClientGrant].self, from: data) {
			let current = now()
			grants = decoded.filter { $0.isActive(at: current) }
		}
	}

	func authorize(caller: MCPCallerIdentity) async -> Bool {
		let key = caller.trustKey
		pruneExpired()
		if grants.contains(where: { $0.key == key }) {
			return true
		}
		if let existing = inFlightPrompts[key] {
			return await existing.value
		}

		let previous = lastPromptTask
		let task = Task { @MainActor in
			await previous?.value
			defer { self.inFlightPrompts.removeValue(forKey: key) }
			return self.apply(decision: await self.promptHandler(caller), caller: caller)
		}
		inFlightPrompts[key] = task
		lastPromptTask = Task { _ = await task.value }
		return await task.value
	}

	func revoke(key: MCPClientTrustKey) {
		grants.removeAll { $0.key == key }
		save()
	}

	func revokeAll() {
		grants.removeAll()
		save()
	}

	private func apply(decision: MCPClientApprovalDecision, caller: MCPCallerIdentity) -> Bool {
		switch decision {
			case .alwaysAllow where caller.isSigned:
				recordGrant(key: caller.trustKey, name: caller.displayName, expiresAt: nil)
				return true
			case .alwaysAllow, .allowFor24Hours:
				recordGrant(key: caller.trustKey, name: caller.displayName, expiresAt: now().addingTimeInterval(Self.grant24HourTTL))
				return true
			case .deny: return false
		}
	}

	private func recordGrant(key: MCPClientTrustKey, name: String, expiresAt: Date?) {
		grants.removeAll { $0.key == key }
		grants.append(MCPClientGrant(key: key, displayName: name, expiresAt: expiresAt))
		save()
	}

	private func pruneExpired() {
		let current = now()
		let before = grants.count
		grants.removeAll { !$0.isActive(at: current) }
		if grants.count != before {
			save()
		}
	}

	private func loadData() -> Data? {
		switch storage {
			case let .keychain(service, account):
				var query = keychainQuery(service: service, account: account)
				query[kSecReturnData as String] = true
				query[kSecMatchLimit as String] = kSecMatchLimitOne
				var result: CFTypeRef?
				return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess ? (result as? Data) : nil
			case let .inMemory(box):
				return box.withLock { $0 }
		}
	}

	private func save() {
		let data: Data? = grants.isEmpty ? nil : (try? JSONEncoder().encode(grants))
		switch storage {
			case let .keychain(service, account):
				let query = keychainQuery(service: service, account: account)
				guard let data else { _ = SecItemDelete(query as CFDictionary); return }
				if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
					var add = query
					add[kSecValueData as String] = data
					add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
					_ = SecItemAdd(add as CFDictionary, nil)
				}
			case let .inMemory(box):
				box.withLock { $0 = data }
		}
	}

	private func keychainQuery(service: String, account: String) -> [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecUseDataProtectionKeychain as String: true,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecAttrSynchronizable as String: false,
		]
	}

	static func approvalTitle(for caller: MCPCallerIdentity, appName: String? = nil) -> String {
		let name = appName ?? caller.displayName
		if let org = caller.organizationName {
			return "Allow \(name) from \(org) to use Mosaic?"
		}
		return "Allow agents from \(name) to use Mosaic?"
	}

	private static func presentApprovalAlert(for caller: MCPCallerIdentity) -> MCPClientApprovalDecision {
		let alert = NSAlert()
		let appName = NSRunningApplication(processIdentifier: caller.pid)?.localizedName
		alert.alertStyle = .informational
		alert.messageText = approvalTitle(for: caller, appName: appName)
		alert.informativeText = "Allowing access lets agents read pages, open tabs, and interact with websites."

		var actions: [MCPClientApprovalDecision] = []
		if caller.isSigned {
			alert.addButton(withTitle: "Always Allow"); actions.append(.alwaysAllow)
		}
		alert.addButton(withTitle: "Allow for 24 Hours"); actions.append(.allowFor24Hours)
		alert.addButton(withTitle: "Don’t Allow"); actions.append(.deny)
		for button in alert.buttons {
			button.keyEquivalent = ""
		}
		alert.buttons.last?.keyEquivalent = "\u{1b}"

		NSApp.activateSuppressingFullscreenRestore()
		let idx = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
		return actions.indices.contains(idx) ? actions[idx] : .deny
	}
}
