import Sharing

extension SharedKey where Self == AppStorageKey<Bool>.Default {
	static var sidebarCollapsed: Self {
		Self[.appStorage("sidebarCollapsed"), default: false]
	}

	static var warnBeforeQuitting: Self {
		Self[.appStorage("warnBeforeQuitting"), default: true]
	}

	static var automaticallyUpdate: Self {
		Self[.appStorage("automaticallyUpdate"), default: true]
	}

	static var autoPictureInPicture: Self {
		Self[.appStorage("autoPictureInPicture"), default: true]
	}

	static var adblockBlockAds: Self {
		Self[.appStorage("adblockBlockAds"), default: true]
	}

	static var adblockBlockTrackers: Self {
		Self[.appStorage("adblockBlockTrackers"), default: true]
	}

	static var adblockBlockCookieBanners: Self {
		Self[.appStorage("adblockBlockCookieBanners"), default: true]
	}

	static var mosaicLiteGlobalShortcut: Self {
		Self[.appStorage("mosaicLiteGlobalShortcut"), default: true]
	}

	static var mosaicLiteOptionCommandClick: Self {
		Self[.appStorage("mosaicLiteOptionCommandClick"), default: true]
	}

	static var mosaicLiteExternalLinks: Self {
		Self[.appStorage("mosaicLiteExternalLinks"), default: true]
	}

	static var peekOnShiftClick: Self {
		Self[.appStorage("peekOnShiftClick"), default: true]
	}

	static var peekOnExternalLinks: Self {
		Self[.appStorage("peekOnExternalLinks"), default: true]
	}

	static var extensionsDeveloperMode: Self {
		Self[.appStorage("extensionsDeveloperMode"), default: false]
	}

	static var mcpEnabled: Self {
		Self[.appStorage("mcpEnabled"), default: false]
	}

	static var performanceLogging: Self {
		Self[.appStorage("performanceLogging"), default: false]
	}
}

extension SharedKey where Self == AppStorageKey<Double>.Default {
	static var sidebarWidth: Self {
		Self[.appStorage("sidebarWidth"), default: 228]
	}
}

enum MosaicLiteAutoArchiveHours: Int, CaseIterable, Identifiable, Sendable {
	case oneHour = 1, sixHours = 6, twelveHours = 12
	var id: Self {
		self
	}

	var title: String {
		switch self {
			case .oneHour: "1 hour"
			case .sixHours: "6 hours (default)"
			case .twelveHours: "12 hours"
		}
	}
}

extension SharedKey where Self == AppStorageKey<MosaicLiteAutoArchiveHours>.Default {
	static var mosaicLiteAutoArchiveHours: Self {
		Self[.appStorage("mosaicLiteAutoArchiveHours"), default: .sixHours]
	}
}

enum EncryptedDNSProvider: String, CaseIterable, Identifiable, Sendable {
	case system, cloudflare, quad9, custom
	var id: Self {
		self
	}

	var title: String {
		switch self {
			case .system: "System Default"
			case .cloudflare: "Cloudflare (1.1.1.1)"
			case .quad9: "Quad9 (9.9.9.9)"
			case .custom: "Custom HTTPS DoH"
		}
	}
}

extension SharedKey where Self == AppStorageKey<EncryptedDNSProvider>.Default {
	static var encryptedDNSProvider: Self {
		Self[.appStorage("encryptedDNSProvider"), default: .system]
	}
}

extension SharedKey where Self == AppStorageKey<String>.Default {
	static var lastActiveSpaceID: Self {
		Self[.appStorage("lastActiveSpaceID"), default: ""]
	}

	static var customDoHURL: Self {
		Self[.appStorage("customDoHURL"), default: ""]
	}

	static var lastLaunchedVersion: Self {
		Self[.appStorage("lastLaunchedVersion"), default: ""]
	}

	static var pendingUpdatedReleaseURL: Self {
		Self[.appStorage("pendingUpdatedReleaseURL"), default: ""]
	}
}
