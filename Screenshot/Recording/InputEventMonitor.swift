//
//  InputEventMonitor.swift
//  职责：通过 CGEventTap（listenOnly）全局监听键盘与鼠标事件，供录制时间轴使用。
//  - 仅观察、不拦截、不修改系统事件
//  - 键盘只记录 keyCode + 修饰键，不记录输入的文字
//  - 需要辅助功能权限；未授权时 start() 返回 false，录制只保留画面
//  - 回调在 tap 线程触发，线程安全由调用方（EventCollector）保证
//

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// 原始输入事件（host 时间，尚未扣除暂停区间）
enum RawInputEvent {
    case key(hostTime: Double, keyCode: UInt32, modifiers: UInt32, isRepeat: Bool)
    case pointer(hostTime: Double, phase: PointerPhase, button: PointerButton, location: CGPoint, clickCount: Int)
}

/// 线程安全的事件收集器
final class EventCollector {
    private let lock = NSLock()
    private var buffer: [RawInputEvent] = []

    func append(_ event: RawInputEvent) {
        lock.lock()
        buffer.append(event)
        lock.unlock()
    }

    func drain() -> [RawInputEvent] {
        lock.lock()
        let result = buffer
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()
        return result
    }
}

final class InputEventMonitor {
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var thread: Thread?
    private let collector: EventCollector

    private static let modifierKeyCodes: Set<UInt32> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    init(collector: EventCollector) {
        self.collector = collector
    }

    deinit {
        stop()
    }

    /// 开始全局监听；返回是否成功创建 event tap（需要辅助功能权限）
    @discardableResult
    func start() -> Bool {
        stop()
        guard AXIsProcessTrusted() else { return false }

        let eventTypes: [CGEventType] = [
            .keyDown,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .mouseMoved
        ]
        var mask: CGEventMask = 0
        for t in eventTypes {
            mask |= CGEventMask(1) << CGEventMask(t.rawValue)
        }

        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                           place: .headInsertEventTap,
                                           options: .listenOnly,
                                           eventsOfInterest: mask,
                                           callback: { _, type, event, refcon in
                                               guard let refcon else { return Unmanaged.passUnretained(event) }
                                               let monitor = Unmanaged<InputEventMonitor>.fromOpaque(refcon).takeUnretainedValue()
                                               monitor.handle(type: type, event: event)
                                               return Unmanaged.passUnretained(event)
                                           },
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            return false
        }

        self.tap = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        self.runLoopSource = source

        let thread = Thread { [weak self] in
            guard let self, let source = self.runLoopSource else { return }
            let runLoop = CFRunLoopGetCurrent()
            self.tapRunLoop = runLoop
            CFRunLoopAddSource(runLoop, source, .commonModes)
            if let tap = self.tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            CFRunLoopRun()
        }
        thread.name = "mShot.InputEventTap"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
        return true
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopSourceInvalidate(source)
        }
        if let tapRunLoop {
            CFRunLoopStop(tapRunLoop)
        }
        tap = nil
        runLoopSource = nil
        tapRunLoop = nil
        thread = nil
    }

    // MARK: - 事件处理（tap 线程）

    fileprivate func handle(type: CGEventType, event: CGEvent) {
        let now = CACurrentMediaTime()
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return

        case .keyDown:
            let repeatFlag = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if repeatFlag { return }
            let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            if Self.modifierKeyCodes.contains(keyCode) { return }
            let flags = event.flags
            var mods: UInt32 = 0
            if flags.contains(.maskControl) { mods |= UInt32(controlKey) }
            if flags.contains(.maskAlternate) { mods |= UInt32(optionKey) }
            if flags.contains(.maskShift) { mods |= UInt32(shiftKey) }
            if flags.contains(.maskCommand) { mods |= UInt32(cmdKey) }
            collector.append(.key(hostTime: now, keyCode: keyCode, modifiers: mods, isRepeat: false))

        case .mouseMoved:
            collector.append(.pointer(hostTime: now, phase: .move, button: .left,
                                      location: event.location, clickCount: 1))

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let button = Self.button(for: type)
            let count = Int(event.getIntegerValueField(.mouseEventClickState))
            collector.append(.pointer(hostTime: now, phase: .down, button: button,
                                      location: event.location, clickCount: max(1, count)))

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            let button = Self.button(for: type)
            collector.append(.pointer(hostTime: now, phase: .up, button: button,
                                      location: event.location, clickCount: 1))

        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let button = Self.button(for: type)
            collector.append(.pointer(hostTime: now, phase: .drag, button: button,
                                      location: event.location, clickCount: 1))

        default:
            break
        }
    }

    private static func button(for type: CGEventType) -> PointerButton {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged: return .left
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged: return .right
        default: return .other
        }
    }
}
