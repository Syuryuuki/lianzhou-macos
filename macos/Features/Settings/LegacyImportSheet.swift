import AppKit
import Foundation
import SwiftUI

private typealias LegacyPreview = LegacyINIImporter.Preview
private typealias LegacyEntry = LegacyINIImporter.Preview.Entry

/// 旧版 INI 的只读导入预览。确认后才调用 ProfileStore.importLegacy，
/// 旧目录不会被写入，密钥也不会显示在界面上。
@MainActor
struct LegacyImportSheet: View {
    @ObservedObject var store: ProfileStore
    let onImported: () -> Void
    let onClose: () -> Void

    @State private var sourceURL: URL?
    @State private var deviceDataRoot: URL?
    @State private var preview: LegacyPreview?
    @State private var isLoadingPreview = false
    @State private var isImporting = false
    @State private var rememberCredentials = false
    @State private var copyDeviceData = false
    @State private var conflictIndices: [Int] = []
    @State private var renamedNames: [Int: String] = [:]
    @State private var skippedIndices: Set<Int> = []
    @State private var errorMessage: String?
    @State private var didImport = false
    @State private var importWarnings: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            header
            if didImport {
                importResultBanner
            }
            Form {
                sourceSection
                    .disabled(didImport)
                if let preview {
                    summarySection(for: preview)
                    if !preview.warnings.isEmpty {
                        warningsSection(for: preview)
                    }
                    entriesSection(for: preview)
                    if !didImport && !conflictIndices.isEmpty {
                        conflictsSection(for: preview)
                    }
                    if !didImport {
                        optionsSection(for: preview)
                    }
                } else {
                    emptySection
                }
            }
            .formStyle(.grouped)
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(width: 720, height: 700)
    }

    // MARK: - 标题与底栏

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "square.and.arrow.down")
                    .foregroundStyle(Color(nsColor: .systemBlue))
                Text("导入旧版配置")
                    .font(.title2.weight(.semibold))
                Spacer()
                Text("只读读取旧文件")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("从旧版 Qt 配置目录或单个 INI 生成新版配置。旧文件不会被改写；导入后可在主窗口继续编辑和保存。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let errorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color(nsColor: .systemRed))
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(Color(nsColor: .systemRed))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
                HStack(spacing: 10) {
                    if isLoadingPreview || isImporting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(footerStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if didImport {
                        Button("完成", action: onClose)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                    } else {
                        Button("取消", role: .cancel, action: onClose)
                            .keyboardShortcut(.cancelAction)
                            .disabled(isImporting)
                        Button("确认导入", action: confirmImport)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .disabled(preview == nil || isLoadingPreview || isImporting)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var footerStatusText: String {
        if didImport {
            return importWarnings.isEmpty ? "导入完成；请在主窗口检查配置。" : "导入完成；请查看上方导入提示。"
        }
        return isImporting ? "正在写入新版配置…" : "旧文件不会改写"
    }

    private var importResultBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("导入完成", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .foregroundStyle(Color(nsColor: .systemGreen))
            if deviceDataFailureCount > 0 {
                warningLabel(
                    "\(deviceDataFailureCount) 个配置的设备授信数据复制失败；这些配置需要重新认证。",
                    color: Color(nsColor: .systemRed)
                )
            }
            if importWarnings.isEmpty {
                Text("没有额外的导入提示。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(importWarnings.enumerated()), id: \.offset) { _, warning in
                    warningLabel(
                        warning,
                        color: warning.contains("设备授信数据复制失败")
                            ? Color(nsColor: .systemRed)
                            : Color(nsColor: .systemOrange)
                    )
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    deviceDataFailureCount > 0
                        ? Color(nsColor: .systemRed).opacity(0.55)
                        : Color(nsColor: .separatorColor)
                )
        )
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    private var deviceDataFailureCount: Int {
        importWarnings.filter { $0.contains("设备授信数据复制失败") }.count
    }

    // MARK: - 来源

    private var sourceSection: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("旧配置来源")
                        .font(.callout)
                    Text(sourceURL?.path ?? "尚未选择")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(sourceURL == nil ? "选择…" : "更换…") {
                    chooseSource()
                }
                .disabled(isImporting)
            }

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("设备数据根目录（可选）")
                        .font(.callout)
                    Text(deviceDataRoot?.path ?? "未选择；默认只在旧配置目录旁查找")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(deviceDataRoot == nil ? "选择…" : "更换…") {
                    chooseDeviceDataRoot()
                }
                .disabled(isImporting)
                if deviceDataRoot != nil {
                    Button("清除") {
                        clearDeviceDataRoot()
                    }
                    .disabled(isImporting)
                }
            }
        } header: {
            Text("来源")
        } footer: {
            Text("目录和单个 .ini 文件都可以。设备数据根目录只用于定位 client-data.json，不读取文件内容。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var emptySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Label(
                    sourceURL == nil ? "尚未选择旧配置" : "未读取到可导入配置",
                    systemImage: "questionmark.folder"
                )
                .font(.headline)
                Text(sourceURL == nil
                    ? "选择旧版应用配置目录，或其中任意 config.ini / .ini 文件。"
                    : "可以重新选择来源；更换设备数据根目录时也会重新读取。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("选择旧目录或 INI…") {
                    chooseSource()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isLoadingPreview || isImporting)
            }
            .padding(.vertical, 10)
        }
    }

    // MARK: - 预览

    private func summarySection(for preview: LegacyPreview) -> some View {
        let importedCount = alreadyImportedCount(for: preview)
        return Section {
            LabeledContent("配置项") {
                Text("\(preview.entries.count) 个")
                    .foregroundStyle(.secondary)
            }
            LabeledContent("旧活动配置") {
                Text(activeDescription(for: preview))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("静默启动偏好") {
                Text(silentStartDescription(for: preview))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("旧版开机自启") {
                Text(preview.autoStartRequested ? "仅提示，不会注册登录项" : "未要求")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if importedCount > 0 {
                LabeledContent("已导入过") {
                    Text("\(importedCount) 项会自动跳过")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("预览")
        } footer: {
            Text("旧文件只读。导入不会自动连接、不会注册登录项、不会修改系统代理或防火墙。新版已有活动配置时不会切换活动项。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func warningsSection(for preview: LegacyPreview) -> some View {
        Section {
            ForEach(Array(preview.warnings.enumerated()), id: \.offset) { _, warning in
                warningLabel(warning)
            }
        } header: {
            Text("读取提示")
        }
    }

    private func entriesSection(for preview: LegacyPreview) -> some View {
        Section {
            ForEach(Array(preview.entries.enumerated()), id: \.offset) { index, entry in
                entryRow(index: index, entry: entry, preview: preview)
            }
        } header: {
            Text("配置项")
        } footer: {
            Text("只显示配置名称、协议、服务器和提示；不显示用户名、密码、证书密码、TOTP 或代理凭据。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func entryRow(index: Int, entry: LegacyEntry, preview: LegacyPreview) -> some View {
        let isActive = preview.activeLegacyID.map { $0 == entry.legacyID } ?? false
        let isImported = isAlreadyImported(
            entry,
            source: preview.sourceURL.standardizedFileURL.path
        )
        let hasConflict = conflictIndices.contains(index)
        let server = entry.profile.server.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(entry.name)
                    .font(.callout.weight(.medium))
                if isActive {
                    badge("旧活动项", color: Color(nsColor: .systemBlue))
                }
                if isImported {
                    badge("已导入，将跳过", color: Color(nsColor: .secondaryLabelColor))
                } else if hasConflict {
                    badge(
                        skippedIndices.contains(index) ? "已跳过" : "需改名",
                        color: Color(nsColor: .systemOrange)
                    )
                }
                Spacer()
                Text(protocolTitle(entry.profile.vpnProtocol))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if !server.isEmpty {
                    Label(server, systemImage: "server.rack")
                        .lineLimit(1)
                }
                if entry.clientDataURL != nil {
                    Label("检测到设备数据", systemImage: "externaldrive")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let sideEffects = legacySideEffectsDescription(entry) {
                Text(sideEffects)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !entry.warnings.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(entry.warnings.enumerated()), id: \.offset) { _, warning in
                            warningLabel(warning)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("\(entry.warnings.count) 条提示")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 同名处理

    private func conflictsSection(for preview: LegacyPreview) -> some View {
        Section {
            Text("以下名称与新版现有配置或本次导入的其他项重名。请为冲突项改名，或勾选“跳过”。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(conflictIndices, id: \.self) { index in
                if preview.entries.indices.contains(index) {
                    conflictRow(index: index, entry: preview.entries[index], preview: preview)
                }
            }
        } header: {
            Text("同名处理")
        } footer: {
            Text("名称比较忽略大小写和重音。确认时会再次校验；仍有重名时不会写入任何配置。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func conflictRow(index: Int, entry: LegacyEntry, preview: LegacyPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(entry.name)
                    .font(.callout.weight(.medium))
                Spacer()
                Toggle("跳过", isOn: skipBinding(for: index, preview: preview))
                    .toggleStyle(.checkbox)
            }
            if !skippedIndices.contains(index) {
                TextField("导入名称", text: renameBinding(for: index, entry: entry))
                    .textFieldStyle(.roundedBorder)
                Text("原名称：\(entry.name)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 导入选项

    private func optionsSection(for preview: LegacyPreview) -> some View {
        let dataCount = copyableClientDataCount(for: preview)
        return Section {
            Toggle("记住凭据并写入系统钥匙串（默认关闭）", isOn: $rememberCredentials)
            Text("勾选后会把用户名、密码、证书密码、TOTP、手机号、Shadowsocks/直连代理和额外参数写入系统钥匙串；不勾选则导入后不保留这些敏感值。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("复制旧设备授信数据（默认关闭）", isOn: $copyDeviceData)
                .disabled(dataCount == 0)
            Text(dataCount > 0
                ? "检测到 \(dataCount) 份可复制的设备数据；只复制 client-data.json 文件，不读取内容。"
                : "未检测到可复制的 client-data.json。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("导入选项")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("两个选项默认关闭。旧配置目录只读；导入不会注册登录项、不会修改系统代理或防火墙。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if rememberCredentials {
                    warningLabel("凭据会写入系统钥匙串，但仍不会写进 profiles.json。")
                }
                if copyDeviceData {
                    Text("设备数据只复制到新版配置目录；复制失败时会提示重新认证。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 选择路径

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "选择旧版配置"
        panel.message = "选择旧版 EZ4Connect 配置目录，或其中任意 .ini 文件。"
        panel.prompt = "选择"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = true
        // AppKit 在主 actor 上回调，因此可以直接更新界面状态。
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            self.selectSource(url)
        }
    }

    private func selectSource(_ url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            errorMessage = "找不到所选路径：\(url.path)"
            return
        }
        if !isDirectory.boolValue && url.pathExtension.lowercased() != "ini" {
            errorMessage = "请选择旧配置目录，或扩展名为 .ini 的文件。"
            return
        }
        sourceURL = url
        loadPreview(from: url)
    }

    private func chooseDeviceDataRoot() {
        let panel = NSOpenPanel()
        panel.title = "选择设备数据根目录"
        panel.message = "选择包含旧版 profiles 或 client-data.json 的目录；仅用于定位设备授信数据。"
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            self.deviceDataRoot = url
            if let sourceURL = self.sourceURL {
                self.loadPreview(from: sourceURL)
            }
        }
    }

    private func clearDeviceDataRoot() {
        deviceDataRoot = nil
        if let sourceURL {
            loadPreview(from: sourceURL)
        }
    }

    // MARK: - 读取与导入

    private func loadPreview(from url: URL) {
        errorMessage = nil
        didImport = false
        importWarnings = []
        isLoadingPreview = true
        defer { isLoadingPreview = false }
        do {
            let loaded = try store.previewImport(url, deviceDataRoot: deviceDataRoot)
            preview = loaded
            rebuildConflictState(for: loaded)
            if copyableClientDataCount(for: loaded) == 0 {
                copyDeviceData = false
            }
        } catch {
            preview = nil
            conflictIndices = []
            renamedNames = [:]
            skippedIndices = []
            errorMessage = errorText(error)
        }
    }

    private func rebuildConflictState(for preview: LegacyPreview) {
        let source = preview.sourceURL.standardizedFileURL.path
        var usedNames = Set(store.profiles.map { normalizedName($0.name) })
        var conflicts: [Int] = []
        var names: [Int: String] = [:]

        for (index, entry) in preview.entries.enumerated() {
            guard !isAlreadyImported(entry, source: source) else { continue }
            let normalized = normalizedName(entry.name)
            if usedNames.contains(normalized) {
                let suggestion = uniqueName(base: entry.name, used: usedNames)
                conflicts.append(index)
                names[index] = suggestion
                usedNames.insert(normalizedName(suggestion))
            } else {
                usedNames.insert(normalized)
            }
        }

        conflictIndices = conflicts
        renamedNames = names
        skippedIndices = []
    }

    private func confirmImport() {
        guard let preview, !didImport else { return }
        errorMessage = nil
        isImporting = true
        do {
            let previousCount = store.profiles.count
            let adjusted = try preparedPreview(from: preview)
            try store.importLegacy(
                adjusted,
                rememberCredentials: rememberCredentials,
                copyDeviceData: copyDeviceData
            )
            // 预览里已经展示过的提示不重复；这里只强调导入过程中新产生的提示，
            // 尤其是设备授信数据复制失败。
            let shownWarnings = Set(adjusted.warnings + adjusted.entries.flatMap(\.warnings))
            importWarnings = store.lastImportWarnings.filter { !shownWarnings.contains($0) }
            didImport = true
            isImporting = false
            if store.profiles.count > previousCount { onImported() }
        } catch {
            isImporting = false
            errorMessage = errorText(error)
        }
    }

    private func preparedPreview(from preview: LegacyPreview) throws -> LegacyPreview {
        let source = preview.sourceURL.standardizedFileURL.path
        var usedNames = Set(store.profiles.map { normalizedName($0.name) })
        var entries: [LegacyEntry] = []

        for (index, entry) in preview.entries.enumerated() {
            if skippedIndices.contains(index) { continue }
            if isAlreadyImported(entry, source: source) {
                entries.append(entry)
                continue
            }

            let rawName = conflictIndices.contains(index)
                ? (renamedNames[index] ?? entry.name)
                : entry.name
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw LegacyImportValidationError.emptyName(entry.name)
            }
            let normalized = normalizedName(name)
            guard !usedNames.contains(normalized) else {
                throw LegacyImportValidationError.duplicateName(name)
            }
            usedNames.insert(normalized)
            entries.append(
                LegacyEntry(
                    legacyID: entry.legacyID,
                    name: name,
                    sourceURL: entry.sourceURL,
                    profile: entry.profile,
                    clientDataURL: entry.clientDataURL,
                    warnings: entry.warnings,
                    legacyConnectOnLaunch: entry.legacyConnectOnLaunch,
                    legacyAutoSystemProxy: entry.legacyAutoSystemProxy,
                    legacyCredentialsAsArguments: entry.legacyCredentialsAsArguments
                )
            )
        }

        guard !entries.isEmpty else {
            throw LegacyImportValidationError.nothingToImport
        }

        // 用户已处理同名项后，旧的重名警告不再适用于本次导入。
        let warnings = preview.warnings.filter { !$0.hasPrefix("导入项存在同名配置：") }
        return LegacyPreview(
            sourceURL: preview.sourceURL,
            entries: entries,
            activeLegacyID: preview.activeLegacyID,
            silentStart: preview.silentStart,
            autoStartRequested: preview.autoStartRequested,
            warnings: warnings,
            isOverride: preview.isOverride
        )
    }

    // MARK: - 状态辅助

    private func alreadyImportedCount(for preview: LegacyPreview) -> Int {
        let source = preview.sourceURL.standardizedFileURL.path
        var count = 0
        for entry in preview.entries where isAlreadyImported(entry, source: source) {
            count += 1
        }
        return count
    }

    private func copyableClientDataCount(for preview: LegacyPreview) -> Int {
        let source = preview.sourceURL.standardizedFileURL.path
        var count = 0
        for (index, entry) in preview.entries.enumerated() {
            guard !skippedIndices.contains(index) else { continue }
            guard !isAlreadyImported(entry, source: source) else { continue }
            if entry.clientDataURL != nil {
                count += 1
            }
        }
        return count
    }

    private func isAlreadyImported(_ entry: LegacyEntry, source: String) -> Bool {
        store.profiles.contains {
            $0.legacyID == entry.legacyID && $0.legacySource == source
        }
    }

    private func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private func uniqueName(base: String, used: Set<String>) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = trimmed.isEmpty ? "导入配置" : trimmed
        var candidate = "\(root)（导入）"
        var counter = 2
        while used.contains(normalizedName(candidate)) {
            candidate = "\(root)（导入 \(counter)）"
            counter += 1
        }
        return candidate
    }

    private func activeDescription(for preview: LegacyPreview) -> String {
        guard let activeID = preview.activeLegacyID else {
            return "未指定；导入后沿用当前活动配置（若为空则用第一项）"
        }
        if let name = preview.entries.first(where: { $0.legacyID == activeID })?.name {
            return name
        }
        return "旧活动项未找到；不会改动当前活动配置"
    }

    private func silentStartDescription(for preview: LegacyPreview) -> String {
        switch preview.silentStart {
        case true?:
            return "旧配置开启；导入新增项时写入新版偏好"
        case false?:
            return "旧配置关闭；导入新增项时写入新版偏好"
        case nil:
            return "未设置；不覆盖新版偏好"
        }
    }

    private func skipBinding(for index: Int, preview: LegacyPreview) -> Binding<Bool> {
        Binding(
            get: { skippedIndices.contains(index) },
            set: { isSkipped in
                if isSkipped {
                    skippedIndices.insert(index)
                } else {
                    skippedIndices.remove(index)
                }
                if copyableClientDataCount(for: preview) == 0 {
                    copyDeviceData = false
                }
            }
        )
    }

    private func renameBinding(for index: Int, entry: LegacyEntry) -> Binding<String> {
        Binding(
            get: { renamedNames[index] ?? entry.name },
            set: { renamedNames[index] = $0 }
        )
    }

    private func protocolTitle(_ value: VPNProtocol) -> String {
        switch value {
        case .easyConnect:
            return "EasyConnect"
        case .aTrust:
            return "aTrust"
        }
    }

    private func legacySideEffectsDescription(_ entry: LegacyEntry) -> String? {
        var items: [String] = []
        if entry.legacyConnectOnLaunch { items.append("自动连接") }
        if entry.legacyAutoSystemProxy { items.append("自动系统代理") }
        if entry.legacyCredentialsAsArguments { items.append("凭据作为启动参数") }
        guard !items.isEmpty else { return nil }
        return "旧版曾开启：\(items.joined(separator: "、"))；导入后均关闭"
    }

    private func errorText(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func warningLabel(
        _ text: String,
        color: Color = Color(nsColor: .systemOrange)
    ) -> some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .font(.footnote)
        .foregroundStyle(color)
    }

    private enum LegacyImportValidationError: LocalizedError {
        case emptyName(String)
        case duplicateName(String)
        case nothingToImport

        var errorDescription: String? {
            switch self {
            case .emptyName(let original):
                "配置“\(original)”的导入名称不能为空。"
            case .duplicateName(let name):
                "导入名称“\(name)”仍与其他配置重名，请改名或跳过。"
            case .nothingToImport:
                "没有可导入的配置项。"
            }
        }
    }
}
