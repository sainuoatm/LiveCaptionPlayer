import SwiftUI
import UIKit

/// 全局方向锁：默认竖屏，进入全屏播放时切横屏锁定，退出恢复竖屏。
/// 仅靠 requestGeometryUpdate 在 SwiftUI fullScreenCover 上经常被系统忽略，
/// 必须配合 AppDelegate 的 supportedInterfaceOrientations 返回当前锁，
/// 并通知根/被呈现的 ViewController 刷新支持方向后再请求几何更新。
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?)
        -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

enum OrientationController {
    static func set(_ mask: UIInterfaceOrientationMask) {
        AppDelegate.orientationLock = mask
        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene }).first
            else { return }

            // 通知整条 VC 链刷新支持方向（根 VC + fullScreenCover 呈现的 VC）
            for window in scene.windows {
                var vc = window.rootViewController
                while let current = vc {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = current.presentedViewController
                }
            }

            let orientations: UIInterfaceOrientationMask =
                mask == .portrait ? .portrait : .landscape
            scene.requestGeometryUpdate(
                .iOS(interfaceOrientations: orientations)) { _ in
                // 首次请求可能因呈现动画未完成被拒，稍后重试一次
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    guard AppDelegate.orientationLock == mask else { return }
                    scene.requestGeometryUpdate(
                        .iOS(interfaceOrientations: orientations),
                        errorHandler: nil)
                }
            }
        }
    }
}

@main
struct LiveCaptionPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
