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
    /// 当前界面实际方向（按钮按实际方向切换，避免状态与实际脱节时点一次没反应）
    static var isLandscapeNow: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.interfaceOrientation.isLandscape ?? false
    }

    static func set(_ mask: UIInterfaceOrientationMask) {
        AppDelegate.orientationLock = mask
        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene }).first
            else { return }

            func refreshVCs() {
                for window in scene.windows {
                    var stack = [window.rootViewController].compactMap { $0 }
                    while let current = stack.popLast() {
                        current.setNeedsUpdateOfSupportedInterfaceOrientations()
                        stack.append(contentsOf: current.children)
                        if let presented = current.presentedViewController {
                            stack.append(presented)
                        }
                    }
                }
            }
            refreshVCs()

            // 几何请求用单一方向：传 .landscape（左右两个）系统可能不动作
            let target: UIInterfaceOrientationMask =
                mask == .portrait ? .portrait : .landscapeRight
            // 请求后核对实际方向：呈现动画期间的请求常被系统吞掉且
            // 不报错，只等 error 回调重试会漏。没转到位就持续重试
            // 约 2 秒，最后用设备方向值兜底
            func request(_ attempt: Int) {
                guard AppDelegate.orientationLock == mask else { return }
                let now = scene.interfaceOrientation
                let done = mask == .portrait ? now.isPortrait : now.isLandscape
                if done && attempt > 0 { return }
                refreshVCs()
                scene.requestGeometryUpdate(
                    .iOS(interfaceOrientations: target)) { _ in }
                if attempt < 8 {
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.25) { request(attempt + 1) }
                } else if !done {
                    let value = mask == .portrait
                        ? UIInterfaceOrientation.portrait.rawValue
                        : UIInterfaceOrientation.landscapeRight.rawValue
                    UIDevice.current.setValue(value, forKey: "orientation")
                    UIViewController.attemptRotationToDeviceOrientation()
                }
            }
            request(0)
        }
    }
}

@main
struct LiveCaptionPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 原型 GlassTabBar：毛玻璃底 + 发丝顶边
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
