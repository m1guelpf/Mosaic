import Testing
import CustomDump
import Foundation
@testable import Mosaic

extension CoreSuite {
	@Suite("URLs, Domains & Downloads")
	struct URLAndDomainTests {
		@Test(arguments: [
			("apple.com", "https://apple.com"),
			("localhost:3000/api", "http://localhost:3000/api"),
			("127.0.0.1:8080", "http://127.0.0.1:8080"),
			("swift 6 concurrency", "https://www.google.com/search?q=swift%206%20concurrency"),
		])
		func `URLResolver distinguishes domains, localhost, and search queries`(input: String, expected: String) {
			#expect(URLResolver.resolve(input)?.absoluteString == expected)
		}

		@Test func `URLResolver handles data URLs, phrases, and external app schemes`() throws {
			#expect(URLResolver.displayHost(for: "data:image/png;base64,abc") == "Image")
			#expect(URLResolver.displayHost(for: "data:text/plain,hello") == "Data")
			#expect(!URLResolver.looksLikeURL("what is webkit.org"))
			#expect(URLResolver.directURL(for: "foo/bar.html") == nil)
			#expect(URLResolver.directURL(for: "example.com:8080/api")?.absoluteString == "https://example.com:8080/api")
			#expect(URLResolver.directURL(for: "192.168.1.1:3000/status")?.absoluteString == "https://192.168.1.1:3000/status")

			for raw in ["postgres://user:secret@db.example.com:5432/app", "mailto:hi@example.com", "x-apple.systempreferences:com.apple.Date-Time"] {
				#expect(try #require(URL(string: raw)?.isExternalAppScheme) && URLResolver.directURL(for: raw) == nil)
			}
			for internalRaw in ["https://apple.com", "http://localhost:3000", "file:///tmp/a.html", "about:blank", "data:text/plain,hi", "javascript:void(0)", "chrome-extension://abc/index.html", "mosaic://bypass"] {
				#expect(try !#require(URL(string: internalRaw)?.isExternalAppScheme))
			}
			for nonExternal in ["postgres:", "https://example.com", "localhost:3000", "example.com:8080/api", "postgres://a b"] {
				#expect(URLResolver.externalSchemeURL(for: nonExternal) == nil)
			}
		}

		@Test(arguments: [
			("http://localhost:6274/tools?tab=1", ":6274"),
			("http://app.localhost:3000", ":3000"),
			("http://127.0.0.1:8080", ":8080"),
			("http://[::1]:3000", ":3000"),
			("http://localhost:443", ":443"),
			("http://localhost:80", nil),
			("https://localhost:443", nil),
			("https://example.com:8443", nil),
			("http://notlocalhost:3000", nil),
			("ws://localhost:6274", nil),
		] as [(String, String?)])
		func `localhostPortLabel matches only non-standard loopback HTTP(S) URLs`(raw: String, expected: String?) {
			#expect(URL(string: raw)?.localhostPortLabel == expected)
		}

		@Test func `DomainClassifier uses PSL for registrable domains and same-site boundaries`() throws {
			#expect(DomainClassifier.registrableDomain(for: "docs.github.com") == "github.com")
			#expect(DomainClassifier.registrableDomain(for: "foo.bar.co.uk") == "bar.co.uk")
			#expect(DomainClassifier.registrableDomain(for: "alice.github.io") == "alice.github.io")
			#expect(DomainClassifier.registrableDomain(for: "127.0.0.1") == "127.0.0.1")

			#expect(try !DomainClassifier.isSameSite(#require(URL(string: "https://alice.github.io/a")), #require(URL(string: "https://bob.github.io/b"))))
			#expect(try DomainClassifier.isSameSite(#require(URL(string: "https://api.github.com/a")), #require(URL(string: "https://docs.github.com/b"))))
		}

		@Test(arguments: [
			("https://github.com/notifications", "https://docs.github.com/en", false),
			("https://github.com/notifications", "https://webkit.org/blog/123", true),
			("https://news.bbc.co.uk/world", "https://www.gov.uk/check", true),
			("https://github.com/notifications", "https://accounts.google.com/o/oauth2/v2/auth?client_id=abc", false),
			("https://github.com/notifications", "https://acme.okta.com/app/sso/saml", false),
			("https://github.com/notifications", "https://id.example.org/authorize?redirect_uri=https://github.com", false),
			("https://github.com/notifications", "mailto:hi@example.com", false),
		])
		func `shouldPeekExternalNavigation respects PSL same-site and bypasses OAuth and non-HTTP schemes`(
			from: String, to: String, expected: Bool
		) throws {
			#expect(try DomainClassifier.shouldPeekExternalNavigation(from: #require(URL(string: from)), to: #require(URL(string: to))) == expected)
		}

		@Test func `DownloadManager sanitizes hostile filenames and deduplicates collisions`() throws {
			#expect(DownloadManager.sanitizeFilename("../../etc/passwd") == "etc-passwd")
			#expect(DownloadManager.sanitizeFilename("foo/bar:baz\0.txt") == "foo-bar-baz.txt")
			#expect(DownloadManager.sanitizeFilename("   ...   ") == "download")
			#expect(DownloadManager.sanitizeFilename("report.pdf") == "report.pdf")

			try withTempDirectory("mosaic-dl") { dir in
				for expected in ["report.pdf", "report (2).pdf", "report (3).pdf"] {
					let dest = DownloadManager.uniqueDestinationURL(in: dir, filename: "report.pdf")
					#expect(dest.lastPathComponent == expected)
					try Data("x".utf8).write(to: dest)
				}
			}
		}

		@Test @MainActor func `DownloadManager.loadRecentEntries returns newest regular files and skips hidden items and folders`() async throws {
			try await withTempDirectory("mosaic-recent-dl") { dir in
				try FileManager.default.createDirectory(at: dir.appending(path: "Subfolder", directoryHint: .isDirectory), withIntermediateDirectories: true)
				try Data("hidden".utf8).write(to: dir.appending(path: ".DS_Store"))

				for (index, name) in ["oldest.zip", "second.ipa", "third.png", "fourth.pdf", "newest.dmg"].enumerated() {
					let url = dir.appending(path: name)
					try Data(name.utf8).write(to: url)
					try FileManager.default.setAttributes([.modificationDate: testBaseDate.addingTimeInterval(Double(index) * 60)], ofItemAtPath: url.path)
				}

				let manager = DownloadManager(destinationDirectory: dir)
				let entries = await manager.loadRecentEntries(limit: 4)
				expectNoDifference(entries.map(\.filename), ["newest.dmg", "fourth.pdf", "third.png", "second.ipa"])

				let tray = SidebarDownloadsTrayView(downloadManager: manager)
				tray.updateContent(entries)
				expectNoDifference(tray.rowsStack.arrangedSubviews.map(\.toolTip), ["second.ipa", "third.png", "fourth.pdf", "newest.dmg"])
			}
		}
	}
}
