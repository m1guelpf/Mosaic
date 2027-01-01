import os
import Foundation
import SQLiteData
import Dependencies

private let logger = Logger(subsystem: "build.miguel.Mosaic", category: "Database")

extension DependencyValues {
	mutating func bootstrapDatabase() throws {
		var configuration = Configuration()
		configuration.foreignKeysEnabled = true
		configuration.busyMode = .timeout(5)
		configuration.prepareDatabase { [context] db in
			guard context == .live else { return }
			#if !DEBUG
			guard UserDefaults.standard.bool(forKey: "performanceLogging") else { return }
			#endif
			let perfLogger = Logger(subsystem: PerformanceMonitor.subsystem, category: PerformanceMonitor.category)
			db.trace(options: .profile) { event in
				guard case let .profile(stmt, duration) = event, !stmt.sql.hasPrefix("--") else { return }
				if duration >= 0.01, UserDefaults.standard.bool(forKey: "performanceLogging") {
					let line = PerformanceMonitor.formatLine("db.sql_slow", ms: duration * 1000, fields: [
						("main_thread", Thread.isMainThread),
						("sql", stmt.sql),
					])
					perfLogger.notice("\(line, privacy: .public)")
				}
				#if DEBUG
				logger.debug("\(event.expandedDescription)")
				#endif
			}
		}

		let database: any DatabaseWriter
		switch context {
			case .live:
				let url = try MosaicPaths.applicationSupportDirectory().appending(path: "mosaic.sqlite", directoryHint: .notDirectory)
				let path = url.path(percentEncoded: false)
				database = try SQLiteData.defaultDatabase(path: path, configuration: configuration)
				try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
			case .preview, .test:
				database = try SQLiteData.defaultDatabase(configuration: configuration)
		}

		try Self.makeDatabaseMigrator().migrate(database)
		try seedIfEmpty(database)
		try database.write { try $0.execute(sql: "PRAGMA optimize=0x10002") }
		defaultDatabase = database
	}

	static func makeDatabaseMigrator() -> DatabaseMigrator {
		var migrator = DatabaseMigrator()
		#if DEBUG
		migrator.eraseDatabaseOnSchemaChange = true
		#endif
		migrator.registerMigration("v1") { db in
			try db.execute(
				sql: """
				CREATE TABLE "profiles" (
				  "id" TEXT PRIMARY KEY NOT NULL,
				  "name" TEXT NOT NULL,
				  "createdAt" TEXT NOT NULL,
				  "searchEngineID" TEXT NOT NULL DEFAULT 'google',
				  "liveSearchSuggestions" INTEGER NOT NULL DEFAULT 1,
				  "autoArchiveHours" INTEGER NOT NULL DEFAULT 12
				) STRICT;
				CREATE TABLE "spaces" (
				  "id" TEXT PRIMARY KEY NOT NULL,
				  "profileID" TEXT NOT NULL REFERENCES "profiles"("id") ON DELETE CASCADE,
				  "name" TEXT NOT NULL,
				  "iconName" TEXT NOT NULL DEFAULT '✨',
				  "tintHex" TEXT NOT NULL,
				  "accentHex" TEXT NOT NULL,
				  "sortOrder" INTEGER NOT NULL DEFAULT 0,
				  "activeTabID" TEXT,
				  "isPinnedExpanded" INTEGER NOT NULL DEFAULT 1
				) STRICT;
				CREATE TABLE "folders" (
				  "id" TEXT PRIMARY KEY NOT NULL,
				  "spaceID" TEXT NOT NULL REFERENCES "spaces"("id") ON DELETE CASCADE,
				  "parentFolderID" TEXT REFERENCES "folders"("id") ON DELETE CASCADE,
				  "name" TEXT NOT NULL,
				  "isExpanded" INTEGER NOT NULL DEFAULT 1,
				  "sortOrder" INTEGER NOT NULL DEFAULT 0
				) STRICT;
				CREATE TABLE "tabRecords" (
				  "id" TEXT PRIMARY KEY NOT NULL,
				  "profileID" TEXT NOT NULL REFERENCES "profiles"("id") ON DELETE CASCADE,
				  "spaceID" TEXT REFERENCES "spaces"("id") ON DELETE CASCADE,
				  "folderID" TEXT REFERENCES "folders"("id") ON DELETE SET NULL,
				  "kind" TEXT NOT NULL,
				  "title" TEXT NOT NULL,
				  "url" TEXT NOT NULL,
				  "pinnedURL" TEXT,
				  "sortOrder" INTEGER NOT NULL DEFAULT 0,
				  "createdAt" TEXT NOT NULL,
				  "lastActivatedAt" TEXT,
				  "lastNavigatedAt" TEXT,
				  "isMuted" INTEGER NOT NULL DEFAULT 0,
				  "customTitle" TEXT
				) STRICT;
				CREATE TABLE "historyVisits" (
				  "id" TEXT PRIMARY KEY NOT NULL,
				  "profileID" TEXT NOT NULL REFERENCES "profiles"("id") ON DELETE CASCADE,
				  "url" TEXT NOT NULL,
				  "title" TEXT NOT NULL,
				  "host" TEXT NOT NULL,
				  "visitedAt" TEXT NOT NULL,
				  "visitCount" INTEGER NOT NULL DEFAULT 1,
				  "typedCount" INTEGER NOT NULL DEFAULT 0,
				  UNIQUE("profileID", "url")
				) STRICT;
				CREATE INDEX "idx_historyVisits_profile_visitedAt"
				  ON "historyVisits"("profileID", "visitedAt" DESC, "visitCount" DESC) WHERE "visitCount" > 0;
				CREATE INDEX "idx_historyVisits_profile_visitCount"
				  ON "historyVisits"("profileID", "visitCount" DESC, "visitedAt" DESC) WHERE "visitCount" > 0;
				CREATE INDEX "idx_spaces_profileID" ON "spaces"("profileID");
				CREATE INDEX "idx_folders_spaceID" ON "folders"("spaceID");
				CREATE INDEX "idx_folders_parentFolderID" ON "folders"("parentFolderID");
				CREATE INDEX "idx_tabRecords_profileID" ON "tabRecords"("profileID");
				CREATE INDEX "idx_tabRecords_spaceID" ON "tabRecords"("spaceID");
				CREATE INDEX "idx_tabRecords_folderID" ON "tabRecords"("folderID");
				CREATE VIRTUAL TABLE "historyVisitsFTS" USING fts5(
				  "url", "title", "host",
				  content='historyVisits',
				  content_rowid='rowid',
				  tokenize='unicode61 remove_diacritics 2'
				);
				CREATE TRIGGER "historyVisits_ai" AFTER INSERT ON "historyVisits" BEGIN
				  INSERT INTO "historyVisitsFTS"(rowid, "url", "title", "host")
				  VALUES (new.rowid, new."url", new."title", new."host");
				END;
				CREATE TRIGGER "historyVisits_ad" AFTER DELETE ON "historyVisits" BEGIN
				  INSERT INTO "historyVisitsFTS"("historyVisitsFTS", rowid, "url", "title", "host")
				  VALUES ('delete', old.rowid, old."url", old."title", old."host");
				END;
				CREATE TRIGGER "historyVisits_au" AFTER UPDATE OF "url", "title", "host" ON "historyVisits" BEGIN
				  INSERT INTO "historyVisitsFTS"("historyVisitsFTS", rowid, "url", "title", "host")
				  VALUES ('delete', old.rowid, old."url", old."title", old."host");
				  INSERT INTO "historyVisitsFTS"(rowid, "url", "title", "host")
				  VALUES (new.rowid, new."url", new."title", new."host");
				END;
				CREATE TABLE "paletteSelections" (
				  "profileID" TEXT NOT NULL REFERENCES "profiles"("id") ON DELETE CASCADE,
				  "query" TEXT NOT NULL,
				  "targetKey" TEXT NOT NULL,
				  "selectedAt" TEXT NOT NULL,
				  PRIMARY KEY ("profileID", "query")
				) STRICT;
				CREATE TABLE "siteSettings" (
				  "profileID" TEXT NOT NULL REFERENCES "profiles"("id") ON DELETE CASCADE,
				  "host" TEXT NOT NULL,
				  "adblockEnabled" INTEGER NOT NULL DEFAULT 1,
				  "pageZoom" REAL NOT NULL DEFAULT 1.0,
				  "notificationPermission" TEXT NOT NULL DEFAULT 'default',
				  "cameraPermission" TEXT NOT NULL DEFAULT 'default',
				  "microphonePermission" TEXT NOT NULL DEFAULT 'default',
				  "locationPermission" TEXT NOT NULL DEFAULT 'default',
				  "speechRecognitionPermission" TEXT NOT NULL DEFAULT 'default',
				  "autoPictureInPicture" INTEGER NOT NULL DEFAULT 1,
				  "neverTranslate" INTEGER NOT NULL DEFAULT 0,
				  PRIMARY KEY ("profileID", "host")
				) STRICT;
				CREATE TABLE "installedExtensions" (
				  "id" TEXT PRIMARY KEY NOT NULL,
				  "profileID" TEXT NOT NULL REFERENCES "profiles"("id") ON DELETE CASCADE,
				  "chromeID" TEXT,
				  "name" TEXT NOT NULL,
				  "version" TEXT NOT NULL,
				  "folderName" TEXT NOT NULL,
				  "isEnabled" INTEGER NOT NULL DEFAULT 1,
				  "isPinned" INTEGER NOT NULL DEFAULT 0,
				  "allowInPrivate" INTEGER NOT NULL DEFAULT 0,
				  "installedAt" TEXT NOT NULL,
				  "siteAccessPolicyJSON" TEXT NOT NULL DEFAULT '{"allowedPatterns":[],"mode":"allAllowed"}',
				  "manifestMetaJSON" TEXT NOT NULL DEFAULT '{"compatPermissions":[],"hasServiceWorker":false,"requiredPermissions":[],"unsupportedPermissions":[]}'
				) STRICT;
				CREATE INDEX "idx_installedExtensions_profileID" ON "installedExtensions"("profileID");
				CREATE TABLE "adblockLists" (
				  "id" TEXT PRIMARY KEY NOT NULL,
				  "name" TEXT NOT NULL,
				  "sourceURL" TEXT NOT NULL UNIQUE,
				  "etag" TEXT,
				  "lastUpdatedAt" TEXT,
				  "ruleCount" INTEGER NOT NULL DEFAULT 0,
				  "isEnabled" INTEGER NOT NULL DEFAULT 1
				) STRICT;
				"""
			)
		}
		migrator.registerMigration("v2") { db in
			try db.execute(sql: #"ALTER TABLE "spaces" ADD COLUMN "gradientHexes" TEXT"#)
		}
		migrator.registerMigration("v3") { db in
			try db.execute(
				sql: """
				UPDATE "folders" SET "sortOrder" = r."ord"
				FROM (
				  SELECT "id", ROW_NUMBER() OVER (PARTITION BY "spaceID", "parentFolderID" ORDER BY "sortOrder", rowid) - 1 AS "ord"
				  FROM "folders"
				) AS r
				WHERE "folders"."id" = r."id";
				UPDATE "tabRecords" SET "sortOrder" = r."ord"
				FROM (
				  SELECT "id",
				    (SELECT COUNT(*) FROM "folders" f WHERE f."spaceID" = t."spaceID" AND f."parentFolderID" IS t."folderID")
				      + ROW_NUMBER() OVER (PARTITION BY "spaceID", "folderID" ORDER BY "sortOrder", rowid) - 1 AS "ord"
				  FROM "tabRecords" t
				  WHERE "kind" = 'pinned' AND "spaceID" IS NOT NULL
				) AS r
				WHERE "tabRecords"."id" = r."id";
				"""
			)
		}
		return migrator
	}

	private func seedIfEmpty(_ database: any DatabaseWriter) throws {
		let now = date.now
		let (profileID, spaceID) = (uuid(), uuid())
		try database.write { db in
			guard try Profile.fetchCount(db) == 0 else { return }
			try Profile.insert { Profile(id: profileID, name: "Personal", createdAt: now) }.execute(db)
			try Space.insert {
				Space(id: spaceID, profileID: profileID, name: "Personal", iconName: "🏠")
			}.execute(db)
		}
	}
}
