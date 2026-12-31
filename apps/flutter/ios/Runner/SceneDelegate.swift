import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  private let desktopEdge = DesktopEdge()

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)

    if let controller = window?.rootViewController as? FlutterViewController {
      desktopEdge.scene = scene as? UIWindowScene
      FlutterEventChannel(name: "motif/desktop/edge", binaryMessenger: controller.binaryMessenger)
        .setStreamHandler(desktopEdge)
      MotifBrowserChannel.register(binaryMessenger: controller.binaryMessenger)
      MotifImeDocumentChannel.register(binaryMessenger: controller.binaryMessenger)
    }
  }

  // A 180° rotation changes the unobstructed edge without changing Flutter's
  // viewport size or the symmetric safe-area insets.
  @available(iOS 26.0, *)
  override func windowScene(_ windowScene: UIWindowScene, didUpdateEffectiveGeometry previous: UIWindowScene.Geometry) {
    desktopEdge.publish()
  }

  @available(iOS, introduced: 13.0, obsoleted: 26.0)
  override func windowScene(
    _ windowScene: UIWindowScene, didUpdate previousCoordinateSpace: UICoordinateSpace,
    interfaceOrientation previousOrientation: UIInterfaceOrientation,
    traitCollection previousTraits: UITraitCollection
  ) {
    desktopEdge.publish()
  }
}

private final class DesktopEdge: NSObject, FlutterStreamHandler {
  weak var scene: UIWindowScene?
  private var sink: FlutterEventSink?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    publish()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  func publish() {
    guard let scene, let sink else { return }
    let orientation: UIInterfaceOrientation
    if #available(iOS 26.0, *) {
      orientation = scene.effectiveGeometry.interfaceOrientation
    } else {
      orientation = scene.interfaceOrientation
    }
    // UIInterfaceOrientation names the side of the former Home button.
    switch orientation {
    case .landscapeLeft: sink("left")
    case .landscapeRight: sink("right")
    default: sink("portrait")
    }
  }
}
