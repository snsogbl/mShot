//
//  AnnotationEditorWindowController.swift
//  职责：创建并管理标注编辑器窗口（NSWindow + NSHostingController）。
//  支持同时打开多个编辑器窗口（每次打开独立 store）；关闭窗口后释放引用。
//  以独立常规窗口显示并激活 App（LSUIElement 应用可正常激活显示窗口）。
//

import AppKit
import CoreGraphics
import SwiftUI

final class EditorWindowHolder: NSObject, NSWindowDelegate {
    let window: NSWindow
    let store: AnnotationStore
    var onClose: (() -> Void)?

    init(window: NSWindow, store: AnnotationStore) {
        self.window = window
        self.store = store
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}

private final class WeakWindowBox {
    weak var window: NSWindow?
}

@MainActor
final class AnnotationEditorWindowController {
    static let shared = AnnotationEditorWindowController()

    private var holders: [EditorWindowHolder] = []

    private init() {}

    func open(image: CGImage, imageScale: CGFloat) {
        let settings = AppSettings.shared
        let store = AnnotationStore(baseImage: image, imageScale: imageScale, settings: settings)
        let windowBox = WeakWindowBox()
        let root = AnnotationEditorView(store: store, onPin: { [weak windowBox] in
            windowBox?.window?.close()
        })
        let hosting = NSHostingController(rootView: root)

        let window = NSWindow(contentViewController: hosting)
        window.title = "标注编辑 — \(image.width)×\(image.height) px"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 1120, height: 760))
        window.minSize = NSSize(width: 900, height: 600)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 1)
        window.collectionBehavior = [.fullScreenPrimary]
        window.center()
        windowBox.window = window

        let holder = EditorWindowHolder(window: window, store: store)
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

        // 设置开启时，编辑器打开后自动执行一次本地打码（不阻塞操作，可在右侧操作栏取消）
        if settings.autoRedactEnabled {
            store.startAutoRedact(showEmptyToast: false, showResultToast: true, delay: 0.45)
        }

        // 等 SwiftUI 视图挂载后，再次强制激活窗口并把第一响应者交给画布（支持 Delete / Cmd+Z / 方向键）
        DispatchQueue.main.async { [weak window] in
            guard let window, let contentView = window.contentView else { return }
            AppActivation.bringToFront()
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            if let canvas = Self.findCanvas(in: contentView) {
                window.makeFirstResponder(canvas)
            }
        }
        // 关闭选区/长截图浮窗后系统可能把焦点还给目标应用，再延迟强制激活一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak window] in
            guard let window, window.isVisible else { return }
            AppActivation.bringToFront()
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            if let contentView = window.contentView, let canvas = Self.findCanvas(in: contentView) {
                window.makeFirstResponder(canvas)
            }
        }
    }

    /// 全局「钉图」快捷键在编辑器窗口聚焦时调用：钉住当前编辑结果并关闭编辑器
    @discardableResult
    func pinKeyEditorIfPossible() -> Bool {
        guard let keyWindow = NSApp.keyWindow,
              let holder = holders.first(where: { $0.window === keyWindow }) else { return false }
        let image = holder.store.renderAnnotatedImage()
        PinController.shared.pin(image: image, imageScale: holder.store.imageScale, screen: keyWindow.screen)
        ToastPresenter.shared.show("已钉在屏幕上")
        keyWindow.close()
        return true
    }

    private static func findCanvas(in view: NSView) -> AnnotationCanvasView? {
        if let canvas = view as? AnnotationCanvasView { return canvas }
        for sub in view.subviews {
            if let found = findCanvas(in: sub) { return found }
        }
        return nil
    }
}
