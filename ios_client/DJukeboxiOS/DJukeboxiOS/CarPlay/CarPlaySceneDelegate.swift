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

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {

    private(set) var interfaceController: CPInterfaceController?
    private(set) var client: Client?
    private var clientTask: Task<Void, Never>?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        // CarPlay can cold-launch the app with no phone scene, so don't rely
        // on ContentView having started playback.
        AppPlayback.shared.ensureStarted()
        AppPlayback.shared.carPlayConnected()
        interfaceController.setRootTemplate(CPNowPlayingTemplate.shared, animated: false, completion: nil)
        clientTask = Task { [weak self] in
            let client = await AppPlayback.shared.connectedClient(timeout: 20)
            guard let self, !Task.isCancelled else { return }
            self.client = client
        }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        AppPlayback.shared.carPlayDisconnected()
        clientTask?.cancel()
        clientTask = nil
        client = nil
        self.interfaceController = nil
    }
}
