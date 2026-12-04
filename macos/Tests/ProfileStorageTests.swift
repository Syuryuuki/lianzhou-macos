import CryptoKit
import Foundation
import XCTest
@testable import EZ4Connect

final class ProfileStorageTests: XCTestCase {
    // MARK: - 旧 Qt INI 解析

    @MainActor
    func testQtEncodedINIMapsProfileWithoutTouchingLegacyFiles() throws {
        let fixture = try makeLegacyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = try snapshotTree(fixture.root)

        let preview = try LegacyINIImporter.preview(url: fixture.root, deviceDataRoot: fixture.root)

        XCTAssertEqual(preview.entries.map(\.name), ["默认", "alpha", "beta"])
        XCTAssertEqual(preview.activeLegacyID, "beta")
        XCTAssertEqual(preview.silentStart, true)
        XCTAssertTrue(preview.autoStartRequested)
        XCTAssertTrue(preview.warnings.contains { $0.contains("开机自启") })
        XCTAssertTrue(preview.entries.flatMap(\.warnings).contains { $0.contains("自动连接") })

        let entry = try XCTUnwrap(preview.entries.first { $0.legacyID.isEmpty })
        let profile = entry.profile
        XCTAssertTrue(entry.legacyConnectOnLaunch)
        XCTAssertTrue(entry.legacyAutoSystemProxy)
        XCTAssertTrue(entry.legacyCredentialsAsArguments)
        XCTAssertEqual(profile.vpnProtocol, .easyConnect)
        XCTAssertEqual(profile.easyConnectAuth, .certificate)
        XCTAssertEqual(profile.certFile, "/tmp/fixture.p12")
        XCTAssertEqual(profile.certPassword, "fixture-cert-secret")
        XCTAssertEqual(profile.username, "fixture-user-secret")
        XCTAssertEqual(profile.password, "fixture-password-secret")
        XCTAssertEqual(profile.totpSecret, "totp-secret")
        XCTAssertEqual(profile.phoneCountryCode, "1")
        XCTAssertEqual(profile.phoneNumber, "2025550100")
        XCTAssertEqual(profile.server, "vpn.example.invalid")
        XCTAssertEqual(profile.serverPort, 8443)
        XCTAssertEqual(profile.loginDomain, "测试域")
        XCTAssertEqual(profile.authType, "cas")
        XCTAssertEqual(profile.ssoLoginURL, "https://vpn.example.invalid/login?ticket=fixture-sso-ticket")
        XCTAssertEqual(profile.httpPort, 1081)
        XCTAssertEqual(profile.socksPort, 1080)
        XCTAssertEqual(profile.dns.primary, "10.0.0.1")
        XCTAssertFalse(profile.dns.automatic)
        XCTAssertEqual(profile.dns.secondary, "10.0.0.2")
        XCTAssertEqual(profile.dns.ttl, 60)
        XCTAssertTrue(profile.dns.disableRemote)
        XCTAssertEqual(profile.dns.custom, "example.org=1.1.1.1")
        XCTAssertEqual(profile.dns.localServer, "127.0.0.1:5353")
        XCTAssertEqual(profile.dns.listen, "127.0.0.1:5354")
        XCTAssertTrue(profile.proxy.outsideAccess)
        XCTAssertTrue(profile.proxy.all)
        XCTAssertEqual(profile.proxy.customDomains, "")
        XCTAssertEqual(profile.proxy.shadowsocksURL, "ss://fixture-secret")
        XCTAssertEqual(profile.proxy.dialDirectProxy, "http://fixture-secret")
        XCTAssertTrue(profile.tunnel.enabled)
        XCTAssertTrue(profile.tunnel.addRoute)
        XCTAssertTrue(profile.tunnel.dnsHijack)
        XCTAssertTrue(profile.tunnel.fakeIP)
        XCTAssertTrue(profile.tunnel.tcpMode)
        XCTAssertEqual(profile.tunnel.tcpForwarding, "2000:host:22")
        XCTAssertEqual(profile.tunnel.udpForwarding, "2001:host:53")
        XCTAssertEqual(profile.behavior.updateBestNodesInterval, 45)
        XCTAssertTrue(profile.behavior.disableMultiLine)
        XCTAssertTrue(profile.behavior.disableKeepAlive)
        XCTAssertTrue(profile.behavior.disableZJUConfig)
        XCTAssertEqual(profile.behavior.keepAliveURL, "https://keepalive.example.invalid")
        XCTAssertEqual(profile.behavior.bindInterface, "en0")
        XCTAssertTrue(profile.behavior.autoDetectInterface)
        XCTAssertTrue(profile.behavior.skipDomainResource)
        XCTAssertTrue(profile.behavior.disableServerConfig)
        XCTAssertTrue(profile.debug.detailedOutput)
        XCTAssertTrue(profile.debug.capturePCAP)
        XCTAssertTrue(profile.debug.exportTLSKeys)
        XCTAssertEqual(profile.extraArguments, "@fixture-extra")
        XCTAssertEqual(profile.proxyBypass, "bypass,127.0.0.1; .local\\path")
        XCTAssertEqual(profile.reconnectDelay, 7)
        XCTAssertTrue(profile.autoReconnect)
        XCTAssertTrue(profile.networkReconnect)
        XCTAssertTrue(profile.checkUpdatesOnLaunch)

        // 导入只做安全映射：不自动连接、不改系统代理、不把凭据放进 argv。
        XCTAssertFalse(profile.connectOnLaunch)
        XCTAssertFalse(profile.autoSystemProxy)
        XCTAssertFalse(profile.credentialsAsArguments)

        XCTAssertEqual(try snapshotTree(fixture.root), before)
    }

    @MainActor
    func testUnknownOldVersionIsReportedAndNotResetOrRewritten() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("profile.ini")
        let contents = """
        [Common]
        ConfigVersion=5
        ReconnectTime=3
        [ZJUConnect]
        Protocol=easyconnect
        ServerAddress="legacy.example.invalid"
        ServerPort=10443
        """
        try Data(contents.utf8).write(to: file)
        let before = try Data(contentsOf: file)

        let preview = try LegacyINIImporter.preview(url: file)
        let entry = try XCTUnwrap(preview.entries.first)
        XCTAssertTrue(entry.warnings.contains { $0.contains("版本 5") })
        XCTAssertEqual(entry.profile.server, "legacy.example.invalid")
        XCTAssertEqual(entry.profile.serverPort, 10443)
        XCTAssertEqual(entry.profile.reconnectDelay, 3)

        // 旧版会建议恢复默认；导入器只提示，不重置、不写回。
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    @MainActor
    func testKnownVersionsUseLegacyLoaderDefaults() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        for version in [4, 6, 8] {
            let file = directory.appendingPathComponent("sparse-\(version).ini")
            let contents = """
            [Common]
            ConfigVersion=\(version)
            [ZJUConnect]
            ServerAddress="sparse.example.invalid"
            """
            try Data(contents.utf8).write(to: file)
            let preview = try LegacyINIImporter.preview(url: file)
            let profile = try XCTUnwrap(preview.entries.first).profile

            XCTAssertEqual(profile.vpnProtocol, .easyConnect, "版本 \(version) 缺 Protocol 应进入核心默认 EasyConnect。")
            XCTAssertEqual(profile.server, "sparse.example.invalid")
            XCTAssertEqual(profile.serverPort, 0, "旧 loader 缺 ServerPort 得到 0。")
            XCTAssertEqual(profile.httpPort, 0, "旧 loader 缺 HTTPPort 得到 0。")
            XCTAssertEqual(profile.socksPort, 0, "旧 loader 缺 SOCKS5Port 得到 0。")
            XCTAssertEqual(profile.dns.ttl, 0, "旧 loader 缺 DNSTTL 得到 0。")
            XCTAssertEqual(profile.phoneCountryCode, "")
            XCTAssertTrue(profile.behavior.disableKeepAlive, "缺 KeepAlive 时旧 loader 传给核心 disable。")
            if version == 4 {
                XCTAssertTrue(profile.behavior.disableMultiLine, "v4 的 EasyConnect 缺 MultiLine 时旧 loader 传 disable。")
                XCTAssertTrue(profile.behavior.disableZJUConfig, "v4 的 EasyConnect 缺 ZJUDefault 时旧 loader 传 disable。")
            } else {
                // 缺 Protocol 时旧 loader 得到空协议，旧 builder 不进入显式 EasyConnect 分支。
                XCTAssertFalse(profile.behavior.disableMultiLine)
                XCTAssertFalse(profile.behavior.disableZJUConfig)
            }
        }

        let explicitFile = directory.appendingPathComponent("sparse-explicit-easyconnect.ini")
        try Data("""
        [Common]
        ConfigVersion=8
        [ZJUConnect]
        Protocol=easyconnect
        ServerAddress="explicit.example.invalid"
        """.utf8).write(to: explicitFile)
        let explicit = try XCTUnwrap(try LegacyINIImporter.preview(url: explicitFile).entries.first).profile
        XCTAssertEqual(explicit.vpnProtocol, .easyConnect)
        XCTAssertTrue(explicit.behavior.disableMultiLine, "明确 EasyConnect 缺 MultiLine 时旧 loader 传 disable。")
        XCTAssertTrue(explicit.behavior.disableZJUConfig, "明确 EasyConnect 缺 ZJUDefault 时旧 loader 传 disable。")
        XCTAssertTrue(explicit.behavior.disableKeepAlive)

        let aTrustFile = directory.appendingPathComponent("sparse-atrust.ini")
        try Data("""
        [Common]
        ConfigVersion=8
        [ZJUConnect]
        Protocol=atrust
        ServerAddress="atrust.example.invalid"
        AuthType=cas
        """.utf8).write(to: aTrustFile)
        let aTrust = try XCTUnwrap(try LegacyINIImporter.preview(url: aTrustFile).entries.first).profile
        XCTAssertEqual(aTrust.vpnProtocol, .aTrust)
        XCTAssertTrue(aTrust.behavior.disableKeepAlive)
        XCTAssertFalse(aTrust.behavior.disableMultiLine)
        XCTAssertFalse(aTrust.behavior.disableZJUConfig)
        XCTAssertEqual(aTrust.serverPort, 0)
        XCTAssertEqual(aTrust.httpPort, 0)
        XCTAssertEqual(aTrust.socksPort, 0)
        XCTAssertEqual(aTrust.dns.ttl, 0)
    }

    @MainActor
    func testMissingVersionDoesNotResetOrGuessServer() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("missing-version.ini")
        let contents = """
        [ZJUConnect]
        Protocol=easyconnect
        """
        try Data(contents.utf8).write(to: file)
        let before = try Data(contentsOf: file)

        let preview = try LegacyINIImporter.preview(url: file)
        let profile = try XCTUnwrap(preview.entries.first).profile
        XCTAssertEqual(profile.server, "", "缺版本不能拿旧版 reset 的默认服务器。")
        XCTAssertTrue(preview.warnings.contains { $0.contains("缺少 Common/ConfigVersion") })
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    @MainActor
    func testByteArrayPasswordIsDecodedOnlyOnce() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("bytearray.ini")
        let password = "bytearray-password-value"
        let certPassword = "bytearray-cert-password-value"
        let passwordBase64 = Data(password.utf8).base64EncodedString()
        let certBase64 = Data(certPassword.utf8).base64EncodedString()
        let contents = """
        [Common]
        ConfigVersion=8
        [ZJUConnect]
        Protocol=easyconnect
        ServerAddress="bytearray.example.invalid"
        [Credential]
        Password=@ByteArray(\(passwordBase64))
        CertFile=/tmp/fixture.p12
        CertPassword=@ByteArray(\(certBase64))
        """
        try Data(contents.utf8).write(to: file)

        let preview = try LegacyINIImporter.preview(url: file)
        let profile = try XCTUnwrap(preview.entries.first).profile
        XCTAssertEqual(profile.password, password, "@ByteArray 内容不能先被当成 Base64 解一次。")
        XCTAssertEqual(profile.certPassword, certPassword)
        XCTAssertEqual(profile.easyConnectAuth, .certificate)
    }

    @MainActor
    func testConfigPathArgumentAndSingleFileOverride() throws {
        XCTAssertEqual(
            LegacyINIImporter.configPath(from: ["EZ4Connect", "--config-path", "/tmp/legacy.ini"])?.path,
            "/tmp/legacy.ini"
        )
        XCTAssertEqual(
            LegacyINIImporter.configPath(from: ["EZ4Connect", "--config-path=/tmp/other.ini"])?.path,
            "/tmp/other.ini"
        )
        XCTAssertNil(LegacyINIImporter.configPath(from: ["EZ4Connect", "--config-path"]))
        XCTAssertNil(LegacyINIImporter.configPath(from: ["EZ4Connect"]))

        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("override.ini")
        try Data("""
        [Common]
        ConfigVersion=8
        [ZJUConnect]
        Protocol=atrust
        ServerAddress="override.example.invalid"
        """.utf8).write(to: file)

        let preview = try LegacyINIImporter.preview(url: file, isOverride: true)
        XCTAssertTrue(preview.isOverride)
        XCTAssertEqual(preview.entries.first?.name, "override")
        XCTAssertEqual(preview.entries.first?.profile.server, "override.example.invalid")
        XCTAssertTrue(preview.warnings.contains { $0.contains("--config-path") })

        let fromArguments = try LegacyINIImporter.previewOverride(
            arguments: ["EZ4Connect", "--config-path", file.path]
        )
        XCTAssertEqual(fromArguments?.entries.first?.profile.server, "override.example.invalid")
        XCTAssertNil(try LegacyINIImporter.previewOverride(arguments: ["EZ4Connect"]))
        XCTAssertThrowsError(try LegacyINIImporter.previewOverride(arguments: ["EZ4Connect", "--config-path"])) {
            XCTAssertEqual($0 as? LegacyINIImporter.ImportError, .invalidConfigPath)
        }
        XCTAssertThrowsError(try LegacyINIImporter.previewOverride(arguments: ["EZ4Connect", "--config-path="])) {
            XCTAssertEqual($0 as? LegacyINIImporter.ImportError, .invalidConfigPath)
        }
        XCTAssertThrowsError(try LegacyINIImporter.previewOverride(arguments: ["EZ4Connect", "--config-path", "   "])) {
            XCTAssertEqual($0 as? LegacyINIImporter.ImportError, .invalidConfigPath)
        }
    }

    // MARK: - 新配置存储

    @MainActor
    func testSaveSelectRemoveAndKeychainRestore() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let keychain = FakeKeychain()
        let store = ProfileStore(directory: directory, keychain: keychain)

        var first = ConnectionProfile()
        first.server = "first.example.invalid"
        first.username = "first-user"
        first.password = "first-secret"
        let firstID = try store.save(first, name: "第一份", rememberCredentials: true)

        var second = ConnectionProfile()
        second.server = "second.example.invalid"
        second.username = "second-user"
        second.password = "second-secret"
        second.ssoLoginURL = "https://sso.example.invalid/login?ticket=not-remembered"
        let secondID = try store.save(
            second,
            name: "第二份",
            rememberCredentials: false,
            makeActive: true
        )
        XCTAssertEqual(store.profiles.count, 2)
        XCTAssertEqual(store.activeID, secondID, "makeActive 应在同一次原子写入中选中新配置。")

        try store.select(firstID)
        XCTAssertEqual(store.activeID, firstID)
        let activeBeforeFailure = store.activeID
        XCTAssertThrowsError(try store.select(UUID()))
        XCTAssertEqual(store.activeID, activeBeforeFailure, "选择失败不能改变活动配置。")

        XCTAssertEqual(try store.load(firstID).username, "first-user")
        XCTAssertEqual(try store.load(firstID).password, "first-secret")
        XCTAssertEqual(try store.load(secondID).username, "", "未记住的凭据不能留在内存索引里。")
        XCTAssertEqual(try store.load(secondID).password, "")
        XCTAssertEqual(try store.load(secondID).ssoLoginURL, "")

        let loaded = try store.load(firstID)
        XCTAssertFalse(loaded.clientDataFile.isEmpty, "已保存配置也应注入稳定的 client-data 路径。")
        let profileDirectory = URL(fileURLWithPath: loaded.clientDataFile)
            .deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: profileDirectory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        let attributes = try FileManager.default.attributesOfItem(atPath: profileDirectory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        // 保存后的草稿直接补运行路径，不读取钥匙串也能保留本次未记住的凭据。
        var draft = first
        draft.username = "draft-only-user"
        let runtime = try store.withRuntimePaths(draft, for: firstID)
        XCTAssertEqual(runtime.username, "draft-only-user")
        XCTAssertFalse(runtime.clientDataFile.isEmpty)
        XCTAssertThrowsError(try store.withRuntimePaths(draft, for: UUID()))

        try store.remove(secondID)
        XCTAssertEqual(store.activeID, firstID, "删除活动配置后应回退到剩余配置。")
        try store.remove(firstID)
        XCTAssertTrue(store.profiles.isEmpty)
        XCTAssertNil(store.activeID)
        XCTAssertTrue(keychain.storage.isEmpty)
    }

    @MainActor
    func testSaveRollbackWhenKeychainRejectsWrite() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let keychain = FakeKeychain()
        let store = ProfileStore(directory: directory, keychain: keychain)

        var first = ConnectionProfile()
        first.server = "first.example.invalid"
        let firstID = try store.save(first, name: "第一份", rememberCredentials: true)
        let indexURL = directory.appendingPathComponent("profiles.json")
        let indexBefore = try Data(contentsOf: indexURL)
        let secretsBefore = keychain.storage

        var second = ConnectionProfile()
        second.server = "second.example.invalid"
        second.username = "second-user"
        second.password = "second-secret"
        keychain.failOnSetNumber = keychain.setCalls + 2
        XCTAssertThrowsError(
            try store.save(second, name: "第二份", rememberCredentials: true)
        )

        XCTAssertEqual(store.profiles.map(\.id), [firstID])
        XCTAssertEqual(store.activeID, firstID)
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBefore)
        XCTAssertEqual(keychain.storage, secretsBefore, "失败保存必须恢复钥匙串旧值。")
    }

    @MainActor
    func testSaveNewProfileCopiesDeviceDataSourceWithRollback() throws {
        let storeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let sourceDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }
        let source = sourceDirectory.appendingPathComponent("draft-client-data.json")
        let sourceData = Data("{\"device\":\"draft\"}".utf8)
        try sourceData.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: source.path)
        let sourceMode = try posixMode(source)

        let keychain = FakeKeychain()
        let store = ProfileStore(directory: storeDirectory, keychain: keychain)
        var profile = ConnectionProfile()
        profile.server = "saved.example.invalid"
        let id = try store.save(
            profile,
            name: "带设备数据",
            rememberCredentials: false,
            deviceDataSource: source
        )
        let loaded = try store.load(id)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: loaded.clientDataFile)), sourceData)
        XCTAssertEqual(try posixMode(URL(fileURLWithPath: loaded.clientDataFile)), 0o600)
        XCTAssertEqual(try Data(contentsOf: source), sourceData)
        XCTAssertEqual(try posixMode(source), sourceMode, "保存不能改 AppState 的源设备文件。")

        // 已有配置更新时忽略 deviceDataSource，不覆盖已复制的数据。
        let secondSource = sourceDirectory.appendingPathComponent("second-client-data.json")
        try Data("{\"device\":\"second\"}".utf8).write(to: secondSource)
        let updatedID = try store.save(
            profile,
            name: "带设备数据",
            id: id,
            rememberCredentials: false,
            deviceDataSource: secondSource
        )
        XCTAssertEqual(updatedID, id)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: try store.load(id).clientDataFile)), sourceData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondSource.path))

        let indexURL = storeDirectory.appendingPathComponent("profiles.json")
        let indexBefore = try Data(contentsOf: indexURL)
        let secretsBefore = keychain.storage
        var failing = profile
        failing.server = "rollback.example.invalid"
        failing.username = "rollback-user"
        keychain.failOnSetNumber = keychain.setCalls + 1
        XCTAssertThrowsError(
            try store.save(
                failing,
                name: "回滚设备数据",
                rememberCredentials: true,
                deviceDataSource: source
            )
        )
        XCTAssertEqual(store.profiles.map(\.id), [id])
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBefore)
        XCTAssertEqual(keychain.storage, secretsBefore)
        let profileDirectories = try FileManager.default.contentsOfDirectory(
            atPath: storeDirectory.appendingPathComponent("Profiles").path
        )
        XCTAssertEqual(profileDirectories, [id.uuidString], "失败保存应撤销新配置目录和设备数据副本。")
        XCTAssertEqual(try Data(contentsOf: source), sourceData)
        XCTAssertEqual(try posixMode(source), sourceMode)
    }

    @MainActor
    func testImportIsIdempotentAndDoesNotPersistSecretsInJSON() throws {
        let fixture = try makeLegacyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let storeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let keychain = FakeKeychain()
        let store = ProfileStore(directory: storeDirectory, keychain: keychain)
        let before = try snapshotTree(fixture.root)
        let preview = try LegacyINIImporter.preview(url: fixture.root, deviceDataRoot: fixture.root)

        try store.importLegacy(preview, rememberCredentials: true, copyDeviceData: true)
        XCTAssertEqual(store.profiles.map(\.name), ["默认", "alpha", "beta"])
        XCTAssertTrue(store.silentStart)
        XCTAssertNotNil(store.activeID)
        XCTAssertTrue(store.lastImportWarnings.contains { $0.contains("开机自启") })

        let defaultID = try XCTUnwrap(store.profiles.first { $0.name == "默认" }?.id)
        let loaded = try store.load(defaultID)
        XCTAssertEqual(loaded.username, "fixture-user-secret")
        XCTAssertEqual(loaded.password, "fixture-password-secret")
        XCTAssertEqual(loaded.certPassword, "fixture-cert-secret")
        XCTAssertEqual(loaded.totpSecret, "totp-secret")
        XCTAssertEqual(loaded.phoneNumber, "2025550100")
        XCTAssertEqual(loaded.proxy.shadowsocksURL, "ss://fixture-secret")
        XCTAssertEqual(loaded.proxy.dialDirectProxy, "http://fixture-secret")
        XCTAssertEqual(loaded.extraArguments, "@fixture-extra")
        XCTAssertEqual(loaded.ssoLoginURL, "https://vpn.example.invalid/login?ticket=fixture-sso-ticket")
        XCTAssertFalse(loaded.connectOnLaunch)
        XCTAssertFalse(loaded.autoSystemProxy)
        XCTAssertFalse(loaded.credentialsAsArguments)
        XCTAssertFalse(loaded.clientDataFile.isEmpty)
        XCTAssertNotNil(loaded.diagnosticsDirectory)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: loaded.clientDataFile)),
            Data("{\"device\":\"default\"}".utf8)
        )

        let indexText = try String(
            contentsOf: storeDirectory.appendingPathComponent("profiles.json"),
            encoding: .utf8
        )
        for secret in [
            "fixture-user-secret", "fixture-password-secret", "fixture-cert-secret",
            "totp-secret", "2025550100", "ss://fixture-secret",
            "http://fixture-secret", "@fixture-extra",
            "fixture-sso-ticket",
        ] {
            XCTAssertFalse(indexText.contains(secret), "profiles.json 不应包含敏感值：\(secret)")
        }
        XCTAssertTrue(indexText.contains("\"schemaVersion\""))
        XCTAssertTrue(indexText.contains("\"installID\""))

        // 同一份旧目录重复导入不重复创建。
        try store.importLegacy(preview, rememberCredentials: true, copyDeviceData: true)
        XCTAssertEqual(store.profiles.count, 3)
        XCTAssertEqual(try snapshotTree(fixture.root), before)
    }

    @MainActor
    func testImportRollbackLeavesExistingProfilesAndLegacyFilesUntouched() throws {
        let fixture = try makeLegacyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let storeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let keychain = FakeKeychain()
        let store = ProfileStore(directory: storeDirectory, keychain: keychain)

        var existing = ConnectionProfile()
        existing.server = "existing.example.invalid"
        let existingID = try store.save(existing, name: "现有配置", rememberCredentials: true)
        let indexURL = storeDirectory.appendingPathComponent("profiles.json")
        let indexBefore = try Data(contentsOf: indexURL)
        let secretsBefore = keychain.storage
        let legacyBefore = try snapshotTree(fixture.root)
        let profilesDirectory = storeDirectory.appendingPathComponent("Profiles")

        let preview = try LegacyINIImporter.preview(url: fixture.root, deviceDataRoot: fixture.root)
        // 第一份要写 8 个凭据字段，第三写失败时前两个已落钥匙串，必须回滚。
        keychain.failOnSetNumber = keychain.setCalls + 3
        XCTAssertThrowsError(
            try store.importLegacy(preview, rememberCredentials: true, copyDeviceData: true)
        )

        XCTAssertEqual(store.profiles.map(\.id), [existingID])
        XCTAssertEqual(store.activeID, existingID)
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBefore)
        XCTAssertEqual(keychain.storage, secretsBefore)
        XCTAssertEqual(try snapshotTree(fixture.root), legacyBefore)
        let copied = (try? FileManager.default.contentsOfDirectory(atPath: profilesDirectory.path)) ?? []
        XCTAssertTrue(copied.isEmpty, "导入失败后应删除本批复制的设备数据目录。")
    }

    @MainActor
    func testDeviceDataSymlinkSourceIsIgnoredAndTargetUnchanged() throws {
        let fixture = try makeLegacyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let targetDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: targetDirectory) }
        let target = targetDirectory.appendingPathComponent("real-client-data.json")
        try Data("{\"device\":\"symlink-target\"}".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        let targetMode = try posixMode(target)

        let source = fixture.root.appendingPathComponent("profiles/client-data.json")
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)

        let preview = try LegacyINIImporter.preview(url: fixture.root, deviceDataRoot: fixture.root)
        XCTAssertNil(
            preview.entries.first { $0.legacyID.isEmpty }?.clientDataURL,
            "符号链接不能作为设备数据来源。"
        )
        XCTAssertNotNil(preview.entries.first { $0.legacyID == "beta" }?.clientDataURL)

        let storeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let store = ProfileStore(directory: storeDirectory, keychain: FakeKeychain())
        try store.importLegacy(preview, rememberCredentials: false, copyDeviceData: true)

        XCTAssertEqual(store.profiles.count, 3)
        XCTAssertEqual(try Data(contentsOf: target), Data("{\"device\":\"symlink-target\"}".utf8))
        XCTAssertEqual(try posixMode(target), targetMode, "导入不能改旧目标文件的权限。")
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: source.path),
            target.path,
            "旧符号链接本身也不能被替换。"
        )

        let defaultID = try XCTUnwrap(store.profiles.first { $0.name == "默认" }?.id)
        let defaultProfile = try store.load(defaultID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfile.clientDataFile))

        let betaID = try XCTUnwrap(store.profiles.first { $0.name == "beta" }?.id)
        let betaProfile = try store.load(betaID)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: betaProfile.clientDataFile)),
            Data("{\"device\":\"beta\"}".utf8)
        )
        XCTAssertEqual(try posixMode(URL(fileURLWithPath: betaProfile.clientDataFile)), 0o600)
    }

    @MainActor
    func testEmptyProfileDoesNotGuessNamedDefaultDeviceData() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let profilesDirectory = root.appendingPathComponent("profiles", isDirectory: true)
        let defaultNamedDirectory = profilesDirectory.appendingPathComponent("default", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultNamedDirectory, withIntermediateDirectories: true)

        try Data("""
        [Common]
        ConfigVersion=8
        [ZJUConnect]
        Protocol=easyconnect
        ServerAddress="root.example.invalid"
        """.utf8).write(to: root.appendingPathComponent("config.ini"))
        try Data("""
        [Common]
        ConfigVersion=8
        [ZJUConnect]
        Protocol=easyconnect
        ServerAddress="named-default.example.invalid"
        """.utf8).write(to: profilesDirectory.appendingPathComponent("default.ini"))
        let namedDefaultData = defaultNamedDirectory.appendingPathComponent("client-data.json")
        try Data("{\"device\":\"named-default\"}".utf8).write(to: namedDefaultData)

        let preview = try LegacyINIImporter.preview(url: root, deviceDataRoot: root)
        let emptyEntry = try XCTUnwrap(preview.entries.first { $0.legacyID.isEmpty })
        let namedEntry = try XCTUnwrap(preview.entries.first { $0.legacyID == "default" })
        XCTAssertNil(emptyEntry.clientDataURL, "空 profileId 不能回退到名为 default 的配置数据。")
        XCTAssertEqual(namedEntry.clientDataURL?.path, namedDefaultData.path)

        let storeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let store = ProfileStore(directory: storeDirectory, keychain: FakeKeychain())
        try store.importLegacy(preview, rememberCredentials: false, copyDeviceData: true)

        let emptyID = try XCTUnwrap(store.profiles.first { $0.name == "默认" }?.id)
        let namedID = try XCTUnwrap(store.profiles.first { $0.name == "default" }?.id)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: try store.load(emptyID).clientDataFile),
            "空配置不应复制 default 名下的设备数据。"
        )
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: try store.load(namedID).clientDataFile)),
            Data("{\"device\":\"named-default\"}".utf8)
        )
    }

    @MainActor
    func testImportRechecksDeviceDataSourceBeforeCopy() throws {
        let fixture = try makeLegacyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let targetDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: targetDirectory) }
        let target = targetDirectory.appendingPathComponent("swapped-client-data.json")
        try Data("{\"device\":\"swapped-target\"}".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        let targetMode = try posixMode(target)

        // 预览时还是普通文件，导入前被换成符号链接。
        let preview = try LegacyINIImporter.preview(url: fixture.root, deviceDataRoot: fixture.root)
        XCTAssertNotNil(preview.entries.first { $0.legacyID.isEmpty }?.clientDataURL)
        let source = fixture.root.appendingPathComponent("profiles/client-data.json")
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)

        let storeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let store = ProfileStore(directory: storeDirectory, keychain: FakeKeychain())
        try store.importLegacy(preview, rememberCredentials: false, copyDeviceData: true)

        // 设备数据失败不阻断整批配置。
        XCTAssertEqual(store.profiles.count, 3)
        XCTAssertTrue(store.lastImportWarnings.contains { $0.contains("设备授信数据") })
        XCTAssertEqual(try Data(contentsOf: target), Data("{\"device\":\"swapped-target\"}".utf8))
        XCTAssertEqual(try posixMode(target), targetMode, "竞态替换后也不能碰旧目标权限。")
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: source.path),
            target.path
        )

        let defaultID = try XCTUnwrap(store.profiles.first { $0.name == "默认" }?.id)
        let defaultProfile = try store.load(defaultID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfile.clientDataFile))
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: defaultProfile.clientDataFile))

        let betaID = try XCTUnwrap(store.profiles.first { $0.name == "beta" }?.id)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: try store.load(betaID).clientDataFile)),
            Data("{\"device\":\"beta\"}".utf8)
        )
    }

    @MainActor
    func testRuntimePathsRejectSymlinkAndNonRegularProfileDirectory() throws {
        let storeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let targetDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: targetDirectory) }
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: targetDirectory.path)
        let targetMode = try posixMode(targetDirectory)

        let store = ProfileStore(directory: storeDirectory, keychain: FakeKeychain())
        var profile = ConnectionProfile()
        profile.server = "runtime.example.invalid"
        let id = try store.save(profile, name: "运行路径")
        let profileDirectory = storeDirectory
            .appendingPathComponent("Profiles")
            .appendingPathComponent(id.uuidString)

        try FileManager.default.createSymbolicLink(at: profileDirectory, withDestinationURL: targetDirectory)
        XCTAssertThrowsError(try store.withRuntimePaths(profile, for: id))
        XCTAssertEqual(try posixMode(targetDirectory), targetMode, "不能通过链接改旧目录权限。")
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetDirectory.appendingPathComponent("client-data.json").path))

        try FileManager.default.removeItem(at: profileDirectory)
        let missingTarget = targetDirectory.appendingPathComponent("missing")
        try FileManager.default.createSymbolicLink(at: profileDirectory, withDestinationURL: missingTarget)
        XCTAssertThrowsError(try store.withRuntimePaths(profile, for: id), "破损符号链接也必须拒绝。")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingTarget.path))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: profileDirectory.path),
            missingTarget.path
        )

        try FileManager.default.removeItem(at: profileDirectory)
        try Data("not a directory".utf8).write(to: profileDirectory)
        XCTAssertThrowsError(try store.withRuntimePaths(profile, for: id))
        XCTAssertEqual(try Data(contentsOf: profileDirectory), Data("not a directory".utf8))

        // 目录本身正常时，client-data.json 也不能是链接；否则核心会写回旧目标。
        try FileManager.default.removeItem(at: profileDirectory)
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: false)
        let dataTarget = targetDirectory.appendingPathComponent("old-client-data.json")
        try Data("old-device-data".utf8).write(to: dataTarget)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: dataTarget.path)
        let dataTargetMode = try posixMode(dataTarget)
        let clientData = profileDirectory.appendingPathComponent("client-data.json")
        try FileManager.default.createSymbolicLink(at: clientData, withDestinationURL: dataTarget)
        XCTAssertThrowsError(try store.withRuntimePaths(profile, for: id))
        XCTAssertEqual(try Data(contentsOf: dataTarget), Data("old-device-data".utf8))
        XCTAssertEqual(try posixMode(dataTarget), dataTargetMode)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: clientData.path),
            dataTarget.path
        )

        try FileManager.default.removeItem(at: clientData)
        let missingDataTarget = targetDirectory.appendingPathComponent("missing-client-data.json")
        try FileManager.default.createSymbolicLink(at: clientData, withDestinationURL: missingDataTarget)
        XCTAssertThrowsError(try store.withRuntimePaths(profile, for: id), "破损的 client-data 链接也必须拒绝。")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingDataTarget.path))
    }

    @MainActor
    func testCorruptIndexIsNotSilentlyReset() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("profiles.json")
        let corrupt = Data("{\"schemaVersion\": 1, \"profiles\": [".utf8)
        try corrupt.write(to: indexURL)

        let store = ProfileStore(directory: directory, keychain: FakeKeychain())
        XCTAssertTrue(store.profiles.isEmpty)
        XCTAssertNotNil(store.lastError)
        XCTAssertFalse(store.automaticUpdateChecksEnabled)
        XCTAssertNoThrow(try store.initializeAutomaticUpdateChecks(defaultForNewInstall: true))
        XCTAssertFalse(store.automaticUpdateChecksEnabled, "索引损坏时不能开启自动检查更新。")
        XCTAssertThrowsError(try store.save(ConnectionProfile(), name: "新配置"))
        XCTAssertEqual(try Data(contentsOf: indexURL), corrupt, "损坏索引必须原样保留。")
    }

    @MainActor
    func testAutomaticUpdateChecksDoesNotEnableWhenStorageUnavailable() throws {
        let parent = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let blocked = parent.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: blocked)

        let store = ProfileStore(directory: blocked, keychain: FakeKeychain())
        XCTAssertNotNil(store.lastError)
        XCTAssertNoThrow(try store.initializeAutomaticUpdateChecks(defaultForNewInstall: true))
        XCTAssertFalse(store.automaticUpdateChecksEnabled)
        XCTAssertEqual(try Data(contentsOf: blocked), Data("file".utf8), "存储不可用时不能改写原路径。")
    }

    // MARK: - 应用级自动检查更新

    @MainActor
    func testAutomaticUpdateChecksNewInstallUsesDefaultOnceAndPersists() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexURL = directory.appendingPathComponent("profiles.json")

        let store = ProfileStore(directory: directory, keychain: FakeKeychain())
        XCTAssertFalse(store.automaticUpdateChecksEnabled, "初始化前必须保持关闭。")

        try store.initializeAutomaticUpdateChecks(defaultForNewInstall: true)
        XCTAssertTrue(store.automaticUpdateChecksEnabled)
        XCTAssertTrue(
            try String(contentsOf: indexURL, encoding: .utf8)
                .contains("\"automaticUpdateChecksEnabled\" : true")
        )

        // 已有明确值时只发布，不再重新取默认值或活动配置。
        var profile = ConnectionProfile()
        profile.server = "legacy-off.example.invalid"
        let id = try store.save(profile, name: "旧开关关闭", makeActive: true)
        try store.setConnectionOption(\.checkUpdatesOnLaunch, value: false, id: id)
        let reopened = ProfileStore(directory: directory, keychain: FakeKeychain())
        try reopened.initializeAutomaticUpdateChecks(defaultForNewInstall: false)
        XCTAssertTrue(reopened.automaticUpdateChecksEnabled, "新索引应保留已存值，而不是重新继承活动配置。")

        // 用户关闭后持久，重新启动不能被新安装默认值重新打开。
        try reopened.setAutomaticUpdateChecksEnabled(false)
        XCTAssertFalse(reopened.automaticUpdateChecksEnabled)
        let reopenedAgain = ProfileStore(directory: directory, keychain: FakeKeychain())
        try reopenedAgain.initializeAutomaticUpdateChecks(defaultForNewInstall: true)
        XCTAssertFalse(reopenedAgain.automaticUpdateChecksEnabled, "用户关闭后不能被默认值重新开启。")

        // 全新安装默认关闭时也保持关闭。
        let offDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: offDirectory) }
        let offStore = ProfileStore(directory: offDirectory, keychain: FakeKeychain())
        try offStore.initializeAutomaticUpdateChecks(defaultForNewInstall: false)
        XCTAssertFalse(offStore.automaticUpdateChecksEnabled)
    }

    @MainActor
    func testAutomaticUpdateChecksMigratesActiveProfileWithoutLaterOverride() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = ProfileStore(directory: directory, keychain: FakeKeychain())

        var enabled = ConnectionProfile()
        enabled.server = "enabled.example.invalid"
        let enabledID = try writer.save(enabled, name: "开启", makeActive: true)
        var disabled = ConnectionProfile()
        disabled.server = "disabled.example.invalid"
        let disabledID = try writer.save(disabled, name: "关闭")
        try writer.setConnectionOption(\.checkUpdatesOnLaunch, value: true, id: enabledID)
        try writer.setConnectionOption(\.checkUpdatesOnLaunch, value: false, id: disabledID)
        XCTAssertEqual(writer.activeID, enabledID)
        XCTAssertFalse(
            try String(
                contentsOf: directory.appendingPathComponent("profiles.json"),
                encoding: .utf8
            ).contains("automaticUpdateChecksEnabled"),
            "迁移前应保持旧索引格式。"
        )

        // 旧索引没有应用级字段：迁移只继承活动配置的旧开关。
        let migrated = ProfileStore(directory: directory, keychain: FakeKeychain())
        try migrated.initializeAutomaticUpdateChecks(defaultForNewInstall: false)
        XCTAssertTrue(migrated.automaticUpdateChecksEnabled)

        // 切换活动配置、重复初始化都不覆盖已迁移的值。
        try migrated.select(disabledID)
        XCTAssertTrue(migrated.automaticUpdateChecksEnabled)
        try migrated.initializeAutomaticUpdateChecks(defaultForNewInstall: false)
        XCTAssertTrue(migrated.automaticUpdateChecksEnabled)

        // 旧字段继续保留在索引里，导入读取逻辑不受影响。
        let indexText = try String(
            contentsOf: directory.appendingPathComponent("profiles.json"),
            encoding: .utf8
        )
        XCTAssertTrue(indexText.contains("\"checkUpdatesOnLaunch\""))
    }

    @MainActor
    func testAutomaticUpdateChecksOldIndexWithoutEnabledActiveStaysOff() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = ProfileStore(directory: directory, keychain: FakeKeychain())
        var profile = ConnectionProfile()
        profile.server = "old.example.invalid"
        let id = try writer.save(profile, name: "旧配置", makeActive: true)
        try writer.setConnectionOption(\.checkUpdatesOnLaunch, value: false, id: id)

        let migrated = ProfileStore(directory: directory, keychain: FakeKeychain())
        try migrated.initializeAutomaticUpdateChecks(defaultForNewInstall: true)
        XCTAssertFalse(
            migrated.automaticUpdateChecksEnabled,
            "已有旧索引时应继承活动配置，而不是使用新安装默认值。"
        )

        // 旧索引存在但没有活动配置：按关闭处理，也不回退到新安装默认值。
        try writer.remove(id)
        let noActive = ProfileStore(directory: directory, keychain: FakeKeychain())
        try noActive.initializeAutomaticUpdateChecks(defaultForNewInstall: true)
        XCTAssertFalse(noActive.automaticUpdateChecksEnabled)
    }

    @MainActor
    func testAutomaticUpdateChecksIsNotOverriddenByLegacyImport() throws {
        let fixture = try makeLegacyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory, keychain: FakeKeychain())
        try store.initializeAutomaticUpdateChecks(defaultForNewInstall: false)

        // 单文件旧配置的 CheckUpdateAfterStart=true，导入后成为活动配置，
        // 应用级开关仍保持用户已确定的值，同时旧字段照常导入。
        let preview = try LegacyINIImporter.preview(
            url: fixture.root.appendingPathComponent("config.ini")
        )
        try store.importLegacy(preview, rememberCredentials: false, copyDeviceData: false)
        let activeID = try XCTUnwrap(store.activeID)
        XCTAssertTrue(try store.load(activeID).checkUpdatesOnLaunch, "导入仍需读取旧字段。")
        XCTAssertFalse(store.automaticUpdateChecksEnabled)
    }

    // MARK: - Fixture 与辅助

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ez4-profile-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private struct LegacyFixture {
        let root: URL
    }

    private func makeLegacyFixture() throws -> LegacyFixture {
        let root = try makeTemporaryDirectory()
        let files = FileManager.default
        try files.createDirectory(
            at: root.appendingPathComponent("profiles", isDirectory: true),
            withIntermediateDirectories: false
        )
        try files.createDirectory(
            at: root.appendingPathComponent("profiles/alpha", isDirectory: true),
            withIntermediateDirectories: false
        )
        try files.createDirectory(
            at: root.appendingPathComponent("profiles/beta", isDirectory: true),
            withIntermediateDirectories: false
        )

        let password = Data("fixture-password-secret".utf8).base64EncodedString()
        let certPassword = Data("fixture-cert-secret".utf8).base64EncodedString()
        let config = """
        [%General]
        UiState=@@kept-for-encoding
        [Common]
        ConfigVersion=8
        ConnectAfterStart=true
        AutoSetProxy=true
        ReconnectTime=7
        AutoReconnect=true
        NetworkReconnect=true
        CheckUpdateAfterStart=true
        SystemProxyBypass="bypass,127.0.0.1; .local\\\\path"
        [Credential]
        Username=fixture-user-secret
        Password=\(password)
        TOTPSecret=totp-secret
        CertFile=/tmp/fixture.p12
        CertPassword=\(certPassword)
        [%5AJUConn%65ct]
        Protocol=easyconnect
        EasyConnectAuthType=certificate
        AuthType=cas
        LoginDomain=测试域
        LoginURL="https://vpn.example.invalid/login?ticket=fixture-sso-ticket"
        ServerAddr%65ss="vpn.example.invalid"
        ServerPort=8443
        PhoneCountryCode=1
        PhoneNumber=2025550100
        DNS="10.0.0.1"
        DNSAuto=false
        SecondaryDNS="10.0.0.2"
        DNSTTL=60
        DisableZJUDNS=true
        CustomDNS="example.org=1.1.1.1"
        LocalDNSServer="127.0.0.1:5353"
        DNSServerBind="127.0.0.1:5354"
        OutsideAccess=true
        SOCKS5Port=1080
        HTTPPort=1081
        ShadowsocksURL="ss://fixture-secret"
        DialDirectProxy="http://fixture-secret"
        ProxyAll=true
        CustomProxyDomain=
        TUNMode=true
        AddRoute=true
        DNSHijack=true
        FakeIP=true
        TCPTunnelMode=true
        TCPPortForwarding="2000:host:22"
        UDPPortForwarding="2001:host:53"
        UpdateBestNodesInterval=45
        CredentialsAsArguments=true
        MultiLine=false
        KeepAlive=false
        KeepAliveURL="https://keepalive.example.invalid"
        BindInterface=en0
        AutoDetectInterface=true
        SkipDomainResource=true
        DisableServerConfig=true
        ZJUDefault=false
        Debug=true
        DebugPCAP=true
        DebugTLSLog=true
        ExtraArguments="@@fixture-extra"
        """
        try Data(config.utf8).write(to: root.appendingPathComponent("config.ini"))

        let alpha = """
        [Common]
        ConfigVersion=8
        [ZJUConnect]
        Protocol=atrust
        ServerAddress="alpha.example.invalid"
        ServerPort=443
        AuthType=cas
        LoginDomain=alpha
        """
        try Data(alpha.utf8).write(
            to: root.appendingPathComponent("profiles/alpha.ini")
        )

        let beta = """
        [Common]
        ConfigVersion=8
        [ZJUConnect]
        Protocol=easyconnect
        ServerAddress="beta.example.invalid"
        ServerPort=8443
        """
        try Data(beta.utf8).write(
            to: root.appendingPathComponent("profiles/beta.ini")
        )

        let state = """
        [Profile]
        Active=beta
        [Global]
        AutoStart=true
        SilentStart=true
        """
        try Data(state.utf8).write(to: root.appendingPathComponent("state.ini"))

        try Data("{\"device\":\"default\"}".utf8).write(
            to: root.appendingPathComponent("profiles/client-data.json")
        )
        try Data("{\"device\":\"beta\"}".utf8).write(
            to: root.appendingPathComponent("profiles/beta/client-data.json")
        )
        return LegacyFixture(root: root)
    }

    private func posixMode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func snapshotTree(_ root: URL) throws -> [String: String] {        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return [:]
        }
        var result: [String: String] = [:]
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let data = try Data(contentsOf: url)
            result[relative] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return result
    }
}

/// 内存钥匙串替身：可注入一次写入失败，用于验证回滚。
final class FakeKeychain: KeychainStoring {
    private(set) var storage: [String: String] = [:]
    private(set) var setCalls = 0
    var failOnSetNumber: Int?

    enum InjectedError: Error { case writeRejected }

    func value(profileID: UUID, kind: KeychainStore.Kind) throws -> String? {
        storage[key(profileID, kind)]
    }

    func set(_ value: String, profileID: UUID, kind: KeychainStore.Kind) throws {
        setCalls += 1
        if setCalls == failOnSetNumber {
            failOnSetNumber = nil
            throw InjectedError.writeRejected
        }
        storage[key(profileID, kind)] = value
    }

    func remove(profileID: UUID, kind: KeychainStore.Kind) throws {
        storage.removeValue(forKey: key(profileID, kind))
    }

    func removeAll(profileID: UUID) throws {
        for kind in KeychainStore.Kind.allCases {
            try remove(profileID: profileID, kind: kind)
        }
    }

    private func key(_ profileID: UUID, _ kind: KeychainStore.Kind) -> String {
        "\(profileID.uuidString).\(kind.rawValue)"
    }
}
