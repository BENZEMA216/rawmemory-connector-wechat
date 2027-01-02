import AppKit
import CryptoKit
import SwiftUI

/// The Workbench action returns only launch status. The separate owner
/// window starts empty and receives search results on private pipes.
@MainActor
final class GroupRecallWindow: NSObject, NSWindowDelegate {
    private let model: RecallModel
    private let window: NSWindow
    private var monitor: Timer?

    static func open(root: URL) -> Bool {
        let layout = LocalSupplement.Layout.installed
        guard CaptureBoundary.sessionAvailable(),
              LocalSupplement.recallCommand(root: root, layout: layout) != nil else { return false }
        let process = Process()
        process.executableURL = layout.helper
        process.arguments = ["--group-recall-window", "--data-dir", root.path]
        process.currentDirectoryURL = root
        process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); return true } catch { return false }
    }

    static func run(root: URL) {
        guard LocalSupplement.recallCommand(root: root) != nil, CaptureBoundary.sessionAvailable() else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let owner = GroupRecallWindow(root: root)
        owner.window.center()
        owner.window.makeKeyAndOrderFront(nil)
        app.activate()
        withExtendedLifetime(owner) { app.run() }
    }

    init(root: URL) {
        model = RecallModel(root: root)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 670),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.sharingType = .none
        window.title = "群聊回看"
        window.delegate = self
        window.contentView = NSHostingView(rootView: RecallView(model: model))
        window.contentMinSize = NSSize(width: 800, height: 550)
        monitor = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard CaptureBoundary.sessionAvailable() else { self.window.close(); return }
                self.model.checkAccess()
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) { model.eraseResults() }
    func windowWillClose(_ notification: Notification) {
        monitor?.invalidate()
        model.eraseResults()
        NSApp.terminate(nil)
    }
}

/// Keep a snapshot while the user reads it. The revision of a normal
/// append can change often. Only an owner control or generation change
/// invalidates an already displayed result. In-flight queries require an
/// exact match including the file revision.
struct ReviewAccess {
    enum Change { case stable, appended, cleared, revoked }

    private let permissions: ChatControlStamp
    private let generation: SHA256.Digest?
    private var revision: ChatControlStamp

    init?(_ root: URL, expected: ChatControlStamp) {
        guard let controls = GroupConsent.stamp(root) else { return nil }
        let ledger = SenderLinks(stateDir: root.appendingPathComponent("plugin_state/rawmemory-connector-wechat"))
        generation = ledger.reviewGeneration()
        guard controls == GroupConsent.stamp(root), expected == GroupConsent.stamp(root, review: true) else { return nil }
        permissions = controls
        revision = expected
    }

    mutating func check(_ root: URL) -> Change {
        guard permissions == GroupConsent.stamp(root),
              let now = GroupConsent.stamp(root, review: true) else { return .revoked }
        guard revision != now else { return .stable }
        guard let generation, let updated = ReviewAccess(root, expected: now),
              updated.generation == generation, updated.permissions == permissions else { return .cleared }
        revision = now
        return .appended
    }
}

@MainActor
final class RecallModel: ObservableObject {
    @Published var request = RecallSearch()
    @Published var page: RecallPage?
    @Published var selected = 0
    @Published var busy = false
    @Published var notice = ""
    @Published var approved = false
    private let root: URL
    private var stamp: ChatControlStamp?
    private var access: ReviewAccess?
    private var active: Task<RecallPage?, Never>?
    private var generation = 0

    init(root: URL) {
        self.root = root
        checkAccess()
    }

    func checkAccess() {
        let enabled = GroupLearning.approved(root)
        if enabled != approved { approved = enabled }
        guard enabled else {
            if stamp != nil || page != nil || request != RecallSearch() {
                eraseResults()
                notice = "可见范围已变化，请重新查询"
            }
            return
        }
        if let stamp, stamp != GroupConsent.stamp(root) {
            eraseResults()
            notice = "可见范围已变化，请重新查询"
        } else if let change = access?.check(root) {
            switch change {
            case .stable: break
            case .appended: notice = "线索已更新，重新检索可查看"
            case .cleared:
                let previous = request
                eraseResults()
                request = previous
                notice = "本机学习标记已变化，请重新检索"
            case .revoked:
                eraseResults()
                notice = "可见范围已变化，请重新查询"
            }
        }
    }

    func eraseResults() {
        active?.cancel()
        active = nil
        stamp = nil
        access = nil
        generation += 1
        request = RecallSearch()
        busy = false
        selected = 0
        page = nil
        notice = ""
    }

    func forget() {
        eraseResults()
        let url = root.appendingPathComponent("plugin_state/rawmemory-connector-wechat")
        let erased = SenderLinks(stateDir: url).forget(while: CaptureBoundary.sessionAvailable)
        notice = erased ? "已清除本机头像匹配标记，原始聊天记录保持不变" : "暂时无法清除，请检查文件权限后重试"
    }

    func submit(offset: Int = 0) {
        guard approved, let base = GroupConsent.stamp(root), GroupLearning.approved(root),
              let control = GroupConsent.stamp(root, review: true), CaptureBoundary.sessionAvailable() else {
            eraseResults()
            notice = "请检查本机权限和收录开关"
            return
        }
        active?.cancel()
        access = nil
        stamp = base
        generation += 1
        let ticket = generation
        request.offset = max(0, offset)
        page = nil
        selected = 0
        if let problem = request.validationError {
            active = nil
            busy = false
            notice = problem
            return
        }
        busy = true
        notice = ""
        let task = Task.detached(priority: .userInitiated) { [request, root] in
            GroupRecallPipe.read(request, root: root) {
                !Task.isCancelled && CaptureBoundary.sessionAvailable() &&
                    control == GroupConsent.stamp(root, review: true) && GroupLearning.approved(root)
            }
        }
        active = task
        Task { [weak self] in
            let result = await task.value
            guard let self, ticket == generation else { return }
            active = nil
            busy = false
            guard NSApp.isActive, CaptureBoundary.sessionAvailable(), base == GroupConsent.stamp(root),
                  GroupLearning.approved(root) else {
                eraseResults()
                notice = "可见范围已变化，请重新查询"
                return
            }
            guard let result, let current = ReviewAccess(root, expected: control) else {
                notice = "本机记录正在变化或暂时不可用，请重试"
                return
            }
            access = current
            page = result
        }
    }
}
