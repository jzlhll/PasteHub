import AppKit
import ApplicationServices
import SwiftUI

/// 只读取系统当前授权，不保存用户点击过哪些授权按钮。
nonisolated struct Permissions: Equatable {
    let accessibility = AXIsProcessTrusted()
    let screenRecording = CGPreflightScreenCaptureAccess()

    var granted: Bool { accessibility && screenRecording }
    var actionTitle: String { accessibility ? "授权屏幕录制" : "授权辅助功能" }
}

struct PermissionView: View {
    let permissions: Permissions
    let request: () -> Void
    let later: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("允许 ABar 整理菜单栏")
                .font(.title2.bold())
            Text("两项权限都开启后，ABar 才能收纳图标。请在系统设置中逐项允许 ABar。")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 14) {
                row("辅助功能", detail: "移动图标，操作原菜单和播放按钮，读取菜单栏网速文字。",
                    granted: permissions.accessibility, current: true)
                Divider()
                row("屏幕录制", detail: "获取菜单栏图标和播放控制条的图像，仅在本机内存中使用。",
                    granted: permissions.screenRecording, current: permissions.accessibility)
            }
            .padding(16)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            Text("如果系统提示退出并重新打开，请按提示重启 ABar。")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("稍后", action: later).keyboardShortcut(.cancelAction)
                Button(permissions.actionTitle, action: request)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 430)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ title: String, detail: String, granted: Bool, current: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? Color.green : current ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    Text(granted ? "已授权" : current ? "待授权" : "下一步").font(.caption)
                }
                Text(detail).foregroundStyle(.secondary)
            }
        }
    }
}
