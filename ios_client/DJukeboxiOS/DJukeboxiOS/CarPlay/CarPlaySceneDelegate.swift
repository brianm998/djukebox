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
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPSessionConfigurationDelegate {

    private(set) var interfaceController: CPInterfaceController?
    private(set) var client: Client?
    private var clientTask: Task<Void, Never>?
    private var templates: CarPlayTemplates?
    private var configuration: CPSessionConfiguration?
    private var mode: CarPlayMode = .parked

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        // CarPlay can cold-launch the app with no phone scene, so don't rely
        // on ContentView having started playback.
        AppPlayback.shared.ensureStarted()
        let templates = CarPlayTemplates(interfaceController: interfaceController)
        self.templates = templates
        interfaceController.setRootTemplate(templates.root, animated: false) { [weak self, weak interfaceController] success, _ in
            guard success, let self, let interfaceController,
                  self.interfaceController === interfaceController else { return }
            let configuration = CPSessionConfiguration(delegate: self)
            self.configuration = configuration
            self.mode = .parked // The tab bar is now visible.
            self.applyLimits(configuration.limitedUserInterfaces)
        }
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
        configuration = nil
        AppPlayback.shared.carPlayDisconnected()
        clientTask?.cancel()
        clientTask = nil
        client = nil
        templates?.detach()
        templates = nil
        self.interfaceController = nil
    }

    func sessionConfiguration(_ sessionConfiguration: CPSessionConfiguration,
                              limitedUserInterfacesChanged limits: CPLimitableUserInterface) {
        guard sessionConfiguration === configuration else { return }
        applyLimits(limits)
    }

    private func applyLimits(_ limits: CPLimitableUserInterface) {
        // Some vehicles always limit lists. Staying in the simple mode is fine.
        guard let interfaceController,
              let next = mode.transition(listsLimited: limits.contains(.lists)) else { return }
        mode = next
        switch next {
        case .driving:
            let nowPlaying = CPNowPlayingTemplate.shared
            guard interfaceController.topTemplate !== nowPlaying else { return }
            interfaceController.pushTemplate(nowPlaying, animated: false, completion: nil)
        case .parked:
            interfaceController.popToRootTemplate(animated: false, completion: nil)
        }
    }
}
