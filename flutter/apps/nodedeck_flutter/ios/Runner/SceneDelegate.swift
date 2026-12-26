import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    for ctx in connectionOptions.urlContexts {
      let url = ctx.url
      if url.scheme?.lowercased() == "nodedeck" {
        (UIApplication.shared.delegate as? AppDelegate)?.deliverDeepLink(url.absoluteString)
      }
    }
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    var handled = false
    for ctx in URLContexts {
      let url = ctx.url
      if url.scheme?.lowercased() == "nodedeck" {
        (UIApplication.shared.delegate as? AppDelegate)?.deliverDeepLink(url.absoluteString)
        handled = true
      }
    }
    if !handled {
      super.scene(scene, openURLContexts: URLContexts)
    }
  }
}
