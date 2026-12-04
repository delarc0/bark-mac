import AppKit
import BarkHQ
import BarkStore
import Foundation
import Observation
import os

/// The hq connection as Settings shows it, and the trigger for uploads and deletions sync.
@MainActor
@Observable
final class HQLink {
    /// LAB37's hq, used when the address field is left empty.
    static let defaultBase = "https://hq.lab37.io"
    /// `bark`, or `bark-dev` in a Debug build, so two Barks on one Mac never take each other's callback.
    static let scheme = Bundle.main.infoDictionary?["BarkHQURLScheme"] as? String ?? "bark"
    #if DEBUG
    static let keychainService = HQSettings.keychainService + ".dev"
    #else
    static let keychainService = HQSettings.keychainService
    #endif

    private(set) var status: HQSettings.Status = .off
    private(set) var host: String?
    /// The pairing or address problem to show, if any.
    private(set) var problem: String?
    /// The address field under Advanced.
    var baseText = ""
    /// The browser was sent to hq to approve this Mac and has not answered yet.
    private(set) var awaitingApproval = false

    @ObservationIgnored private let settings: HQSettings
    @ObservationIgnored private let pairing: HQPairing
    @ObservationIgnored private let store: MeetingStore?
    @ObservationIgnored private let uploader: HQUploader?
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var syncAgain = false
    @ObservationIgnored private var retryTimer: Timer?
    @ObservationIgnored private let log = Logger(subsystem: "se.lab37.bark.mac", category: "HQ")

    init(store: MeetingStore?) {
        let settings = HQSettings(tokens: KeychainTokenStore(service: Self.keychainService))
        self.settings = settings
        self.store = store
        pairing = HQPairing(settings: settings, scheme: Self.scheme)
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        uploader = store.map { HQUploader(store: $0, settings: settings, appVersion: version) }
        baseText = settings.baseURL?.absoluteString ?? ""
        refresh()
    }

    var isPairing: Bool { awaitingApproval && pairing.isPending && status != .connected }

    func refresh() {
        status = settings.status
        host = settings.baseURL?.host()
    }

    /// Opens hq's approval page in the browser; hq answers through <scheme>://hq-connected. The address
    /// is stored only here, on the user's tap, so nothing is contacted before it.
    func connect() {
        let typed = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if try settings.setBaseURL(typed.isEmpty ? Self.defaultBase : typed) {
                do {
                    try store?.requeueAll()
                } catch {
                    log.error("Re-queue for the new hq failed: \(String(describing: error), privacy: .public)")
                }
            }
        } catch {
            problem = "The hq address must start with https://."
            return
        }
        refresh()
        do {
            NSWorkspace.shared.open(try pairing.begin())
            awaitingApproval = true
            problem = nil
        } catch {
            log.error("Pairing could not start: \(String(describing: error), privacy: .public)")
            problem = "Connecting to hq did not finish. Click Connect to hq to try again."
        }
    }

    /// The <scheme>://hq-connected callback. False when the URL is not one.
    func handle(_ url: URL) -> Bool {
        guard pairing.isCallback(url) else { return false }
        awaitingApproval = false
        Task {
            do {
                try await pairing.complete(url)
                problem = nil
                log.info("Connected to hq")
                refresh()
                sync()
            } catch {
                log.error("Pairing callback refused: \(String(describing: error), privacy: .public)")
                problem = "Connecting to hq did not finish. Click Connect to hq to try again."
                refresh()
            }
        }
        return true
    }

    func disconnect() {
        pairing.cancel()
        settings.disconnect()
        awaitingApproval = false
        retryTimer?.invalidate()
        retryTimer = nil
        refresh()
    }

    /// Sends what the outbox holds and applies deletions made in hq. Does nothing unless connected.
    func sync() {
        guard let uploader, settings.status == .connected else { return }
        guard !syncing else {
            syncAgain = true
            return
        }
        syncing = true
        Task {
            repeat {
                syncAgain = false
                let report = await uploader.sync()
                if let failure = report.deletionsFailed {
                    log.error("hq deletions sync failed: \(failure, privacy: .public)")
                }
                if !report.acknowledged.isEmpty || !report.rejected.isEmpty {
                    log.info("hq: \(report.acknowledged.count, privacy: .public) sent, \(report.rejected.count, privacy: .public) refused")
                }
                if !report.rejected.isEmpty || !report.deleted.isEmpty { MeetingLibrary.shared.notifyChanged() }
            } while syncAgain
            syncing = false
            refresh()
            schedule(await uploader.nextRetry)
        }
    }

    private func schedule(_ date: Date?) {
        retryTimer?.invalidate()
        retryTimer = nil
        guard let date else { return }
        let timer = Timer(fire: max(date, .now.addingTimeInterval(1)), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }
}
