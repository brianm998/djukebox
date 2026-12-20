//
//  CarPlaySceneDelegate.swift
//  DJukeboxiOS
//
//  CarPlay scene: puts the app on the CarPlay home screen and shows the
//  system Now Playing template. Later tasks replace the root template.
//

import UIKit
import CarPlay
import DJukeboxClient

final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {

    private(set) var interfaceController: CPInterfaceController?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        // CarPlay can cold-launch the app with no phone scene.
        Task { @MainActor in AppPlayback.shared.ensureStarted() }
        interfaceController.setRootTemplate(CPNowPlayingTemplate.shared, animated: false, completion: nil)
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        self.interfaceController = nil
    }
}
