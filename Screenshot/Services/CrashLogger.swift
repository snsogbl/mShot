//
//  CrashLogger.swift
//  职责：安装 Objective-C 未捕获异常记录器，把异常名称、原因和调用栈写入应用支持目录，
//  方便排查崩溃（Swift fatal error / SIGTRAP 等由系统 DiagnosticReports 记录，无法在进程内恢复）。
//

import AppKit
import Foundation

enum CrashLogger {
    static func install() {
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n")
            let message = "\(Date())\nname: \(exception.name.rawValue)\nreason: \(exception.reason ?? "")\n\(stack)\n\n"
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let dir = base.appendingPathComponent("mShot", isDirectory: true)
            let url = dir.appendingPathComponent("crash.log")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = message.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: url.path), let handle = try? FileHandle(forWritingTo: url) {
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                    try? handle.close()
                } else {
                    try? data.write(to: url)
                }
            }
        }
    }
}
