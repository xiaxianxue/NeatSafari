import SwiftUI
import NeatSafariCore
import AppKit
import Combine

enum AppSection: String, CaseIterable, Hashable, Identifiable {
    case downloads, safari, enhanced, logs

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .downloads: return "section.downloads"
        case .safari: return "section.safari"
        case .enhanced: return "section.enhanced"
        case .logs: return "section.logs"
        }
    }

    var icon: String {
        switch self {
        case .downloads: return "arrow.down.circle"
        case .safari: return "safari"
        case .enhanced: return "lock.shield"
        case .logs: return "text.alignleft"
        }
    }
}

@main
struct NeatSafariApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 900, minHeight: 620)
                .onAppear { model.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.shutdown()
                }
        }
        .defaultSize(width: 1080, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) { }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var section: AppSection? = .downloads

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var sidebar: some View {
        List(selection: $section) {
            ForEach(AppSection.allCases) { item in
                Label(L10n.t(item.titleKey), systemImage: item.icon)
                    .tag(item)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 260)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                HStack(spacing: 8) {
                    Circle()
                        .fill(model.isStarted ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(model.isStarted ? L10n.t("status.running") : L10n.t("status.starting"))
                        .font(.caption.weight(.medium))
                    Spacer()
                }
                Text(L10n.f("app.version", model.appVersion))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch section ?? .downloads {
        case .downloads:
            DownloadsView(downloads: model.downloads)
        case .safari:
            SafariSetupView()
        case .enhanced:
            EnhancedView()
        case .logs:
            LogsView()
        }
    }
}

// MARK: - Downloads

struct DownloadsView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var downloads: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("downloads.title"))
                        .font(.largeTitle.bold())
                    Text(L10n.f("downloads.count", downloads.records.count))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.t("action.openDownloadsFolder")) {
                    NSWorkspace.shared.open(downloads.downloadDirectory)
                }
                Button(L10n.t("downloads.clearCompleted")) {
                    for record in downloads.records where !record.isActive {
                        downloads.remove(record.id)
                    }
                }
                .disabled(downloads.records.allSatisfy { $0.isActive })
            }
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 18)

            Divider()

            if downloads.records.isEmpty {
                ContentUnavailableView {
                    Label(L10n.t("downloads.empty.title"), systemImage: "arrow.down.circle")
                } description: {
                    Text(L10n.t("downloads.empty.message"))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(downloads.records) { record in
                            DownloadRow(record: record)
                            Divider().padding(.leading, 28)
                        }
                    }
                }
            }

            Divider()
            Text(L10n.t("downloads.storageHint"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 28)
                .padding(.vertical, 10)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct DownloadRow: View {
    @EnvironmentObject var model: AppModel
    let record: DownloadRecord

    private var sizeText: String {
        let received = ByteCountFormatter.string(fromByteCount: record.receivedBytes, countStyle: .file)
        if let total = record.totalBytes, total > 0 {
            let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return L10n.f("download.progress", received, totalText)
        }
        return received
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: iconName)
                    .font(.title2)
                    .foregroundStyle(iconColor)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.filename)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(record.host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if record.state == .downloading || record.state == .queued {
                        if let total = record.totalBytes, total > 0 {
                            ProgressView(value: record.progress)
                                .progressViewStyle(.linear)
                            HStack {
                                Text(sizeText)
                                Spacer()
                                Text(L10n.f("download.progress.percent", Int(record.progress * 100)))
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                            Text(sizeText).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(stateLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(iconColor)
                    }
                    if let message = record.errorMessage, record.state == .failed {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 6) {
                    if record.state == .downloading || record.state == .queued {
                        Button(L10n.t("action.cancel")) { model.downloads.cancel(record.id) }
                    } else {
                        if record.state == .completed, let path = record.destinationPath {
                            Button(L10n.t("action.revealInFinder")) {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                            }
                        }
                        Button(L10n.t("action.remove")) { model.downloads.remove(record.id) }
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
    }

    private var iconName: String {
        switch record.state {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "minus.circle"
        case .queued, .downloading: return "arrow.down.circle.fill"
        }
    }

    private var iconColor: Color {
        switch record.state {
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        case .queued, .downloading: return .accentColor
        }
    }

    private var stateLabel: String {
        switch record.state {
        case .queued: return L10n.t("download.state.queued")
        case .downloading: return L10n.t("download.state.downloading")
        case .completed: return L10n.t("download.state.completed")
        case .failed: return L10n.t("download.state.failed")
        case .cancelled: return L10n.t("download.state.cancelled")
        }
    }
}

// MARK: - Safari setup

struct SafariSetupView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t("safari.title")).font(.largeTitle.bold())
                    Text(L10n.t("safari.subtitle")).foregroundStyle(.secondary)
                }

                StatusCard(ok: model.isStarted) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.f("safari.status.proxy", Int(model.proxyPort))).font(.headline)
                        Text(L10n.t("safari.status.localOnly")).font(.caption).foregroundStyle(.secondary)
                    }
                }

                StepCard(number: "1", title: L10n.t("safari.step1.title"), message: L10n.t("safari.step1.body"))
                StepCard(number: "2", title: L10n.t("safari.step2.title"), message: L10n.t("safari.step2.body"))
                StepCard(number: "3", title: L10n.t("safari.step3.title"), message: L10n.t("safari.step3.body"))
                StepCard(number: "4", title: L10n.t("safari.step4.title"), message: L10n.t("safari.step4.body"))

                HStack(spacing: 12) {
                    Button(L10n.t("action.openSafari")) { openSafari() }
                        .buttonStyle(.borderedProminent)
                    Text(L10n.t("safari.openSettingsHint"))
                        .font(.caption).foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("safari.details")).font(.headline)
                    Text(L10n.t("safari.details.body")).font(.callout).foregroundStyle(.secondary)
                    Text(L10n.t("safari.privacy")).font(.caption).foregroundStyle(.secondary)
                }
                .padding(18)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
            }
            .padding(28)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func openSafari() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

struct StepCard: View {
    let number: String
    let title: String
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(number)
                .font(.title2.bold())
                .foregroundStyle(.tint)
                .frame(width: 32, alignment: .center)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

struct StatusCard<Content: View>: View {
    let ok: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
                .font(.title2)
            content()
            Spacer()
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

// MARK: - Enhanced HTTPS

struct EnhancedView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t("enhanced.title")).font(.largeTitle.bold())
                    Text(L10n.t("enhanced.subtitle")).foregroundStyle(.secondary)
                }

                if let error = model.lastError {
                    ErrorBanner(message: error)
                }

                HStack(alignment: .center, spacing: 16) {
                    Image(systemName: model.enhancedEnabled ? "lock.shield.fill" : "lock.shield")
                        .font(.system(size: 34))
                        .foregroundStyle(model.enhancedEnabled ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.enhancedEnabled ? L10n.t("enhanced.state.on") : L10n.t("enhanced.state.off"))
                            .font(.title2.bold())
                        Text(L10n.t("enhanced.explanation")).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.enhancedEnabled ? L10n.t("enhanced.disable") : L10n.t("enhanced.enable")) {
                        model.setEnhanced(!model.enhancedEnabled)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(model.enhancedEnabled ? .orange : .accentColor)
                    .disabled(!model.isStarted || model.isBusy)
                }
                .padding(20)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))

                if model.enhancedEnabled {
                    NoticeRow(systemImage: "exclamationmark.shield", text: L10n.t("enhanced.enabled.notice"))
                }
                NoticeRow(systemImage: "info.circle", text: L10n.t("enhanced.proxyNote"))
                NoticeRow(systemImage: "wrench.and.screwdriver", text: L10n.t("enhanced.crashNote"))

                // Local CA
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(L10n.t("enhanced.ca.title")).font(.headline)
                        Spacer()
                        Text(model.caTrusted ? L10n.t("enhanced.ca.trusted") : L10n.t("enhanced.ca.notTrusted"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(model.caTrusted ? .green : .secondary)
                    }
                    Text(L10n.t("enhanced.ca.fingerprint")).font(.caption).foregroundStyle(.secondary)
                    Text(model.caFingerprint.isEmpty ? "—" : model.caFingerprint)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                    HStack {
                        Button(L10n.t("enhanced.ca.recheck")) { model.recheckCertificateTrust() }
                        Button(L10n.t("enhanced.ca.remove")) { model.removeCertificateTrust() }
                            .disabled(model.enhancedEnabled || model.isBusy)
                    }
                    if model.enhancedEnabled {
                        Text(L10n.t("enhanced.removeBlocked")).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(L10n.t("enhanced.trustAdvice")).font(.caption).foregroundStyle(.secondary)
                }
                .padding(18)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))

                // Leases
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.t("enhanced.leases.title")).font(.headline)
                    Text(L10n.f("enhanced.lease.ttl", Int(model.leases.ttl))).font(.caption).foregroundStyle(.secondary)
                    if model.activeLeases.isEmpty {
                        Text(L10n.t("enhanced.leases.empty")).font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.activeLeases, id: \.id) { lease in
                            HStack {
                                Image(systemName: "key.horizontal.fill").foregroundStyle(.orange)
                                Text(lease.host).font(.system(.callout, design: .monospaced))
                                Spacer()
                                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                                    Text(L10n.f("enhanced.lease.remaining", max(0, Int(lease.expiresAt.timeIntervalSince(context.date).rounded()))))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .padding(18)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
            }
            .padding(28)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

struct NoticeRow: View {
    let systemImage: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(.secondary).frame(width: 20)
            Text(text).font(.callout).foregroundStyle(.secondary)
            Spacer()
        }
    }
}

struct ErrorBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("enhanced.error.title")).font(.headline)
                Text(message).font(.callout).textSelection(.enabled)
            }
            Spacer()
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.12)))
    }
}

// MARK: - Logs

struct LogsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.t("logs.title")).font(.largeTitle.bold())
                Spacer()
                Button(L10n.t("action.clearLog")) { model.logs.removeAll() }
                    .disabled(model.logs.isEmpty)
            }
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 14)
            Divider()
            if model.logs.isEmpty {
                ContentUnavailableView(L10n.t("logs.empty"), systemImage: "text.alignleft")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(model.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(16)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }
}
