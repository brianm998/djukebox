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
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPSessionConfigurationDelegate,
                                  CPNowPlayingTemplateObserver {

    private(set) var interfaceController: CPInterfaceController?
    private(set) var client: Client?
    private var templates: CarPlayTemplates?
    private var configuration: CPSessionConfiguration?
    private var driving: CarPlayDriving?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        // CarPlay can cold-launch the app with no phone scene, so don't rely
        // on ContentView having started playback.
        AppPlayback.shared.ensureStarted()
        let templates = CarPlayTemplates(interfaceController: interfaceController)
        self.templates = templates
        driving = CarPlayDriving(openNowPlaying: { [weak interfaceController] in
            guard let interfaceController else { return false }
            let wasShown = interfaceController.topTemplate === CPNowPlayingTemplate.shared
            interfaceController.showNowPlaying(animated: false)
            return !wasShown
        }, returnToTabs: { [weak interfaceController] in
            interfaceController?.popToRootTemplate(animated: false, completion: nil)
        })
        interfaceController.setRootTemplate(templates.root, animated: false) { [weak self, weak interfaceController] success, _ in
            guard success, let self, let interfaceController,
                  self.interfaceController === interfaceController else { return }
            CPNowPlayingTemplate.shared.add(self)
            let configuration = CPSessionConfiguration(delegate: self)
            self.configuration = configuration
            self.applyLimits(configuration.limitedUserInterfaces)
        }
        AppPlayback.shared.carPlayConnected { [weak self] client in
            guard let self else { return }
            self.client = client
            self.templates?.attach(trackFetcher: client.trackFetcher)
            self.driving?.attach(trackFetcher: client.trackFetcher)
        }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        CPNowPlayingTemplate.shared.remove(self)
        configuration = nil
        AppPlayback.shared.carPlayDisconnected()
        client = nil
        templates?.detach()
        templates = nil
        driving?.detach()
        driving = nil
        self.interfaceController = nil
    }

    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor [weak self] in
            guard let self, self.driving?.mode == .parked else { return }
            self.templates?.pushQueue()
        }
    }

    func sessionConfiguration(_ sessionConfiguration: CPSessionConfiguration,
                              limitedUserInterfacesChanged limits: CPLimitableUserInterface) {
        guard sessionConfiguration === configuration else { return }
        applyLimits(limits)
    }

    private func applyLimits(_ limits: CPLimitableUserInterface) {
        // Some vehicles always limit lists. Staying in the simple mode is fine.
        let listsLimited = limits.contains(.lists)
        CPNowPlayingTemplate.shared.isUpNextButtonEnabled = !listsLimited
        templates?.limitsChanged()
        driving?.setListsLimited(listsLimited)
    }
}
