import SwiftUI
import AppKit

private final class SteamKitScanState: ObservableObject {
    @Published var pixels: [[Bool]] = []
    @Published var name = ""
    var cancel: () -> Void = {}
}

private struct SteamKitScanView: View {
    @ObservedObject var state: SteamKitScanState
    var body: some View {
        VStack(spacing: 14) {
            Text("连接 Steam · 原生下载").font(.title2.bold())
            Text("用 Steam 手机应用的 Steam 令牌扫码并确认登录。")
                .font(.callout).foregroundStyle(.secondary)
            Canvas { context, size in
                let cells = state.pixels
                let scale = floor(size.width / CGFloat(max(1, cells.count)))
                let offset = floor((size.width - scale * CGFloat(cells.count)) / 2)
                var path = Path()
                for (y, row) in cells.enumerated() {
                    for (x, black) in row.enumerated() where black {
                        path.addRect(CGRect(x: offset + CGFloat(x) * scale, y: offset + CGFloat(y) * scale,
                                            width: scale, height: scale))
                    }
                }
                context.fill(path, with: .color(.black))
            }
            .frame(width: 264, height: 264).background(Color.white).cornerRadius(9)
            .accessibilityLabel("Steam 登录二维码")
            TextField("Steam 登录名（非昵称，可选）", text: $state.name)
                .textFieldStyle(.roundedBorder).frame(width: 270)
            Text("扫码后 DepotDownloader 会在本机保存登录授权。\n若无法自动识别登录名，可在设置中补填。")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("取消登录", action: state.cancel).keyboardShortcut(.cancelAction)
        }.padding(24).frame(width: 400)
    }
}

final class SteamKitLoginPanel {
    private let state = SteamKitScanState()
    private var window: NSPanel?
    func show(_ pixels: [[Bool]], cancel: @escaping () -> Void) {
        precondition(Thread.isMainThread)
        state.pixels = pixels
        state.cancel = cancel
        if window == nil {
            let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
            panel.title = "Live Wallpaper"
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.contentViewController = NSHostingController(rootView: SteamKitScanView(state: state))
            panel.setContentSize(panel.contentViewController!.view.fittingSize)
            panel.center()
            window = panel
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            Log.write("SteamKit: 登录窗口可见=\(panel.isVisible)，尺寸=\(Int(panel.frame.width))x\(Int(panel.frame.height))")
        }
    }
    @discardableResult func close() -> String {
        window?.orderOut(nil)
        window = nil
        state.pixels = []
        state.cancel = {}
        let name = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        state.name = ""
        return name
    }
}
