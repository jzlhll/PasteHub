import ApplicationServices
import SwiftUI

/// 按需读取系统当前的辅助功能授权。
nonisolated struct Permissions: Equatable {
    let granted = AXIsProcessTrusted()
}

struct PermissionView: View {
    let request: () -> Void
    let later: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("允许 ABar 使用辅助功能")
                .font(.title2.bold())
            Text("ABar 需要辅助功能权限来整理菜单栏图标、操作原菜单，并在面板展开时读取网速等信息。")
                .foregroundStyle(.secondary)
            Text("在系统设置中开启权限后，再点菜单栏中的 ABar 图标。")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("稍后", action: later).keyboardShortcut(.cancelAction)
                Button("授权辅助功能", action: request).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 430)
        .fixedSize(horizontal: false, vertical: true)
    }
}
