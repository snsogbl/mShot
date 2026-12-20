//
//  AppCoordinator.swift
//  职责：应用总协调器。
//  - 启动时注册全局热键并把热键映射到各功能入口；
//  - 热键触发前检查屏幕录制 / 辅助功能权限并给出引导；
//  - 接收选区结果，调度屏幕捕获，并按"截图后动作"进入编辑器 / 复制 / 保存；
//  - 滚动长截图选区交给 ScrollCaptureController。
//

import AppKit
import CoreGraphics
import Foundation

@MainActor
final class AppCoordinator {
    static let shared = AppCoordinator()

    let settings = AppSettings.shared
    private let selectionController = SelectionOverlayController()
    private let scrollController = ScrollCaptureController()
    private var started = false
    private var isCapturingSelection = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        let hotkeys = HotkeyManager.shared
        hotkeys.onHotkey = { [weak self] action in
            self?.handleHotkey(action)
        }
        hotkeys.registerAll(hotkeys: settings.hotkeys)
        PermissionManager.shared.refresh()

        RecordingController.shared.onRequestSelection = { [weak self] in
            self?.startRecordingSelection()
        }

        UpdateChecker.shared.isBusyProvider = { [weak self] in
            guard let self else { return true }
            if self.selectionController.isActive || self.isCapturingSelection { return true }
            if RecordingController.shared.state != .idle { return true }
            return false
        }
        UpdateChecker.shared.scheduleAutomaticCheckIfNeeded()
    }

    // MARK: - 热键入口

    private func handleHotkey(_ action: HotkeyAction) {
        switch action {
        case .region:
            guard requireScreenRecording() else { return }
            guard !RecordingController.shared.isRecording else { return }
            if case .preparing = RecordingController.shared.state { return }
            if case .countdown = RecordingController.shared.state { return }
            startSelection()
        case .pin:
            handlePinHotkey()
        case .record:
            guard requireScreenRecording() else { return }
            RecordingController.shared.handleRecordHotkey()
        case .liveWindow:
            guard requireScreenRecording() else { return }
            guard !RecordingController.shared.isRecording else { return }
            if case .preparing = RecordingController.shared.state { return }
            if case .countdown = RecordingController.shared.state { return }
            startLiveWindowFlow()
        }
    }

    /// 状态栏面板 / 全局快捷键入口：选择窗口内区域并钉成实时悬浮小窗
    func startLiveWindowFlow() {
        guard !selectionController.isActive, !isCapturingSelection else { return }
        guard !RecordingController.shared.isRecording else { return }
        guard requireScreenRecording() else { return }
        if let key = NSApp.keyWindow {
            key.orderOut(nil)
        }
        selectionController.start(mode: .liveWindow,
                                  inlineAnnotation: false,
                                  onComplete: { [weak self] result in
                                      self?.handleSelectionResult(result)
                                  },
                                  onCancel: {},
                                  onError: { [weak self] error in
                                      self?.presentError(title: "窗口小窗失败", error: error)
                                  })
    }

    /// 状态栏面板「区域录制」按钮入口：仅在空闲时进入录制选区
    func startRecordingFlow() {
        guard case .idle = RecordingController.shared.state else { return }
        guard requireScreenRecording() else { return }
        RecordingController.shared.handleRecordHotkey()
    }

    /// 状态栏面板「全屏录制」按钮入口：直接整屏录制鼠标所在显示器（含菜单栏与 Dock）
    func startFullScreenRecordingFlow() {
        guard case .idle = RecordingController.shared.state else { return }
        guard !selectionController.isActive, !isCapturingSelection else { return }
        guard requireScreenRecording() else { return }
        if let key = NSApp.keyWindow {
            key.orderOut(nil)
        }
        let mouse = NSEvent.mouseLocation
        guard let screen = ScreenGeometry.screen(containing: mouse)
            ?? NSScreen.main ?? NSScreen.screens.first else { return }
        RecordingController.shared.syncDefaultsFromSettings()
        RecordingController.shared.beginPreparation(region: screen.frame,
                                                    pixelScale: screen.backingScaleFactor)
    }

    private func startRecordingSelection() {
        guard !selectionController.isActive, !isCapturingSelection else { return }
        RecordingController.shared.syncDefaultsFromSettings()
        selectionController.start(mode: .record,
                                  inlineAnnotation: false,
                                  onComplete: { [weak self] result in
                                      self?.handleSelectionResult(result)
                                  },
                                  onCancel: {},
                                  onError: { [weak self] error in
                                      self?.presentError(title: "录制选区失败", error: error)
                                  })
    }

    /// 全局「钉图」快捷键：优先钉当前正在标注/编辑/长截图的画面，否则钉最近复制的截图或剪贴板图片
    private func handlePinHotkey() {
        if selectionController.isActive {
            _ = selectionController.pinCurrentInlineImageIfPossible()
            return
        }
        if AnnotationEditorWindowController.shared.pinKeyEditorIfPossible() { return }
        if scrollController.pinActiveIfPossible() { return }
        let screen = ScreenGeometry.screen(containing: NSEvent.mouseLocation) ?? NSScreen.main
        if PinController.shared.pinFromClipboard(screen: screen) {
            ToastPresenter.shared.show("已钉住复制的截图")
        } else {
            ToastPresenter.shared.show("剪贴板中没有可钉住的图片", duration: 2.0)
        }
    }

    private func startSelection() {
        guard !selectionController.isActive, !isCapturingSelection else { return }
        RecordingController.shared.syncDefaultsFromSettings()
        // 区域截图：框选松手后直接在选区内标注；工具栏内提供长截图按钮
        selectionController.start(mode: .region,
                                  inlineAnnotation: settings.postCaptureAction == .openEditor,
                                  onComplete: { [weak self] result in
                                      self?.handleSelectionResult(result)
                                  },
                                  onCancel: {},
                                  onError: { [weak self] error in
                                      self?.presentError(title: "截图失败", error: error)
                                  },
                                  onStartScroll: { [weak self] rect, scale in
                                      guard let self else { return }
                                      self.scrollController.onSessionEnded = { [weak self] in
                                          self?.selectionController.endScrollOverlay()
                                      }
                                      self.scrollController.begin(region: rect, scale: scale)
                                  })
    }

    private func requireScreenRecording() -> Bool {
        let pm = PermissionManager.shared
        pm.refresh()
        if pm.screenRecordingGrantedNow { return true }

        AppActivation.bringToFront()
        // 直接调用系统请求：
        // - 未授权时由系统弹出授权引导，并把本应用注册到「录屏与系统录音」列表；
        // - 部分系统版本在已授权后 CGPreflight 可能仍短暂返回 false，此时 CGRequest 会直接返回 true，避免误拦截。
        if CGRequestScreenCaptureAccess() {
            pm.refresh()
            if pm.screenRecordingGrantedNow { return true }
            return true
        }
        ToastPresenter.shared.show("请在 系统设置 → 隐私与安全性 → 录屏与系统录音 中打开本应用的开关，然后重启应用。", duration: 4.0)
        pm.openScreenRecordingSettings()
        return false
    }

    // MARK: - 选区完成

    private func handleSelectionResult(_ result: SelectionResult) {
        switch result.mode {
        case .scroll:
            scrollController.begin(region: result.rect, scale: result.pixelScale)

        case .record:
            RecordingController.shared.beginPreparation(region: result.rect, pixelScale: result.pixelScale)

        case .region, .element:
            if let frozen = result.frozenFrame {
                handleCapturedImage(frozen.image, imageScale: frozen.scale)
                return
            }
            isCapturingSelection = true
            let rect = result.rect
            Task { @MainActor [weak self] in
                defer { self?.isCapturingSelection = false }
                do {
                    let frame = try await CaptureEngine.shared.captureRegion(rect, excludeOwnWindows: true)
                    self?.handleCapturedImage(frame.image, imageScale: frame.scale)
                } catch {
                    self?.presentError(title: "截图失败", error: error)
                }
            }

        case .liveWindow:
            guard let windowID = result.windowID else { return }
            let screen = ScreenGeometry.dominantScreen(for: result.rect) ?? NSScreen.main
            LiveWindowPinManager.shared.pin(windowID: windowID,
                                            selectedRect: result.rect,
                                            screen: screen)

        case .window:
            if let frozen = result.frozenFrame {
                handleCapturedImage(frozen.image, imageScale: frozen.scale)
                return
            }
            isCapturingSelection = true
            let rect = result.rect
            let windowID = result.windowID
            Task { @MainActor [weak self] in
                defer { self?.isCapturingSelection = false }
                if let windowID {
                    do {
                        let frame = try await CaptureEngine.shared.captureWindow(windowID: windowID)
                        self?.handleCapturedImage(frame.image, imageScale: frame.scale)
                        return
                    } catch {
                        // 窗口可能刚好关闭或 ScreenCaptureKit 未列出：退回按窗口矩形区域捕获
                    }
                }
                do {
                    let frame = try await CaptureEngine.shared.captureRegion(rect, excludeOwnWindows: true)
                    self?.handleCapturedImage(frame.image, imageScale: frame.scale)
                } catch {
                    self?.presentError(title: "窗口截图失败", error: error)
                }
            }
        }
    }

    // MARK: - 截图后动作流

    private func handleCapturedImage(_ image: CGImage, imageScale: CGFloat) {
        switch settings.postCaptureAction {
        case .openEditor:
            AnnotationEditorWindowController.shared.open(image: image, imageScale: imageScale)

        case .copyOriginal, .save, .saveAndCopy:
            guard settings.autoRedactEnabled else {
                performDirectPostCaptureAction(image: image, imageScale: imageScale, autoRedacted: 0)
                return
            }
            let keywords = settings.autoRedactKeywordList
            let blockSize = CGFloat(max(2, settings.mosaicBlockSize))
            Task { @MainActor [weak self] in
                let matches = await AutoRedactService.detectSensitiveRegions(
                    in: image,
                    imageScale: imageScale,
                    customKeywords: keywords
                ) ?? []
                let output = AutoRedactService.renderRedacted(
                    image: image,
                    imageScale: imageScale,
                    matches: matches,
                    blockSize: blockSize
                )
                self?.performDirectPostCaptureAction(image: output,
                                                     imageScale: imageScale,
                                                     autoRedacted: matches.count)
            }
        }
    }

    private func performDirectPostCaptureAction(image: CGImage, imageScale: CGFloat, autoRedacted: Int) {
        let redactedPrefix = autoRedacted > 0 ? "已自动打码 \(autoRedacted) 处并" : ""
        switch settings.postCaptureAction {
        case .openEditor:
            break
        case .copyOriginal:
            ImageExporter.copyToPasteboard(image, scale: imageScale)
            PinController.shared.rememberCopiedImage(image, imageScale: imageScale)
            ToastPresenter.shared.show(redactedPrefix.isEmpty
                                       ? "已复制原图到剪贴板，按 \(settings.hotkey(for: .pin).display) 可钉上屏"
                                       : "\(redactedPrefix)复制到剪贴板，按 \(settings.hotkey(for: .pin).display) 可钉上屏")
        case .save:
            saveAndNotify(image: image, imageScale: imageScale, copy: false, autoRedacted: autoRedacted)
        case .saveAndCopy:
            saveAndNotify(image: image, imageScale: imageScale, copy: true, autoRedacted: autoRedacted)
        }
    }

    private func saveAndNotify(image: CGImage, imageScale: CGFloat, copy: Bool, autoRedacted: Int) {
        let redactedPrefix = autoRedacted > 0 ? "已自动打码 \(autoRedacted) 处并" : ""
        do {
            let url = try ImageExporter.save(image: image,
                                             format: settings.exportFormat,
                                             jpegQuality: settings.jpegQuality,
                                             directory: settings.resolvedSaveDirectoryURL(),
                                             namePrefix: "Screenshot",
                                             suffix: "")
            if copy {
                ImageExporter.copyToPasteboard(image, scale: imageScale)
                PinController.shared.rememberCopiedImage(image, imageScale: imageScale)
                ToastPresenter.shared.show("\(redactedPrefix)保存并复制：\(url.lastPathComponent)，按 \(settings.hotkey(for: .pin).display) 可钉上屏")
            } else {
                ToastPresenter.shared.show("\(redactedPrefix)保存：\(url.lastPathComponent)")
            }
        } catch {
            presentError(title: "保存失败", error: error)
        }
    }

    // MARK: - 错误提示

    private func presentError(title: String, error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        AppActivation.bringToFront()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
