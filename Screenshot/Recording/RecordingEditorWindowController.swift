//
//  RecordingEditorWindowController.swift
//  职责：创建并管理录屏编辑窗口（NSWindow + NSHostingController）。
//  支持同时打开多个录制编辑窗口；关闭窗口时（若已导出）清理临时录制文件。
//

import AppKit
import SwiftUI

private final class RecordingEditorWindowHolder: NSObject, NSWindowDelegate {
    let window: NSWindow
    let model: RecordingEditorModel
    var onClose: (() -> Void)?

    init(window: NSWindow, model: RecordingEditorModel) {
        self.window = window
        self.model = model
    }

    func windowWillClose(_ notification: Notification) {
        model.cleanupTempIfNeeded()
        onClose?()
    }
}

@MainActor
final class RecordingEditorWindowController {
    static let shared = RecordingEditorWindowController()

    private var holders: [RecordingEditorWindowHolder] = []

    private init() {}

    func open(intermediateURL: URL, timeline: RecordingTimeline) {
        cleanupOldTempRecordings()

        let model = RecordingEditorModel(intermediateURL: intermediateURL, timeline: timeline)
        let hosting = NSHostingController(rootView: RecordingEditorView(model: model))
        let window = NSWindow(contentViewController: hosting)
        window.title = "录屏编辑 — \(timeline.regionCG.width * timeline.pointScale > 0 ? "\(Int((timeline.regionCG.width * timeline.pointScale).rounded()))×\(Int((timeline.regionCG.height * timeline.pointScale).rounded())) px" : "录制")"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 1200, height: 760))
        window.minSize = NSSize(width: 980, height: 640)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1)
        window.collectionBehavior = [.fullScreenPrimary]
        window.center()

        let holder = RecordingEditorWindowHolder(window: window, model: model)
        holder.onClose = { [weak self, weak holder] in
            guard let self, let holder else { return }
            self.holders.removeAll { $0 === holder }
        }
        window.delegate = holder
        holders.append(holder)
        DockPresenceManager.shared.registerEditorWindow(window)

        window.deminiaturize(nil)
        AppActivation.bringToFront()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            AppActivation.bringToFront()
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        }
    }

    /// 清理 7 天前的临时录制目录（未导出的旧会话）
    private func cleanupOldTempRecordings() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("mShot/Recordings", isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir,
                                                                         includingPropertiesForKeys: [.contentModificationDateKey],
                                                                         options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        for url in contents {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            if let date = values?.contentModificationDate, date < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
