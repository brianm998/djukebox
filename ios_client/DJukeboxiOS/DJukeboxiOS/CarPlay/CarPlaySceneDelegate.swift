//
//  CarPlaySceneDelegate.swift
//  DJukeboxiOS
//
//  CarPlay scene: puts the app on the CarPlay home screen and shows a
//  Queue / Library tab bar (see CarPlayTemplates).
//

import UIKit
import CarPlay
import Combine
import DJukeboxClient

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPNowPlayingTemplateObserver {

    private(set) var interfaceController: CPInterfaceController?
    private(set) var client: Client?
    private var clientTask: Task<Void, Never>?
    private var templates: CarPlayTemplates?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        // CarPlay can cold-launch the app with no phone scene, so don't rely
        // on ContentView having started playback.
        AppPlayback.shared.ensureStarted()
        let templates = CarPlayTemplates(interfaceController: interfaceController)
        self.templates = templates
        interfaceController.setRootTemplate(templates.root, animated: false, completion: nil)
        CPNowPlayingTemplate.shared.add(self)
        CPNowPlayingTemplate.shared.isUpNextButtonEnabled = true
        AppPlayback.shared.carPlayConnected()
        clientTask = Task { [weak self] in
            let client = await AppPlayback.shared.connectedClient(timeout: 20)
            guard let self, !Task.isCancelled else { return }
            self.client = client
            self.templates?.attach(trackFetcher: client?.trackFetcher)
        }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        CPNowPlayingTemplate.shared.remove(self)
        AppPlayback.shared.carPlayDisconnected()
        clientTask?.cancel()
        clientTask = nil
        client = nil
        templates?.detach()
        templates = nil
        self.interfaceController = nil
    }

    func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        templates?.pushQueue()
    }
}
