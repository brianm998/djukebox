//
//  CarPlayTemplates.swift
//  DJukeboxiOS
//
//  Thin adapter from CarPlayContentModel (platform-neutral, unit-tested) to
//  CarPlay list templates: a tab bar with Queue, Library and Actions.
//

import UIKit
import CarPlay
import Combine
import DJukeboxClient
import os

private let pushLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "DJukebox", category: "CarPlay")

extension CPInterfaceController {
    // Brings up Now Playing, wherever it is in the stack.
    func showNowPlaying(animated: Bool) {
        let nowPlaying = CPNowPlayingTemplate.shared
        switch CarPlayNowPlayingPlan.plan(isOnTop: topTemplate === nowPlaying,
                                          isInStack: templates.contains { $0 === nowPlaying }) {
        case .stay:
            break
        case .popTo:
            pop(to: nowPlaying, animated: animated) { success, error in
                if !success {
                    pushLog.error("pop to Now Playing failed: \(String(describing: error), privacy: .public)")
                }
            }
        case .push:
            pushWithinDepthLimit(nowPlaying, label: "Now Playing", animated: animated)
        }
    }

    // The only way this app pushes a template: it keeps the stack within
    // CarPlay's depth limit (see CarPlayPushPlan) and logs failures.
    func pushWithinDepthLimit(_ template: CPTemplate, label: String, animated: Bool) {
        let push = {
            self.pushTemplate(template, animated: animated) { success, error in
                if !success {
                    pushLog.error("push of \(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
        switch CarPlayPushPlan.plan(stackDepth: templates.count) {
        case .push:
            push()
        case .popToRootThenPush:
            popToRootTemplate(animated: false) { success, error in
                // pushing anyway would go past the limit
                guard success else {
                    pushLog.error("pop before \(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                    return
                }
                push()
            }
        }
    }
}

@MainActor
final class CarPlayTemplates {
    private let interfaceController: CPInterfaceController
    private let model: CarPlayContentModel
    private let queueTemplate: CPListTemplate
    private weak var upNextTemplate: CPListTemplate?
    private let libraryTemplate: CPListTemplate
    private let actionsTemplate: CPListTemplate
    let root: CPTabBarTemplate
    private var errorSubscription: AnyCancellable?
    private lazy var refresher = CarPlayRefresher(model: model, alert: { [weak self] message in
        self?.showError(message)
    }, apply: { [weak self] list, screen in
        self?.update(list, with: screen)
    })

    init(interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        self.model = CarPlayContentModel(trackFetcher: nil,
                                         maxItems: CPListTemplate.maximumItemCount)
        queueTemplate = CPListTemplate(title: "Queue", sections: [])
        queueTemplate.tabTitle = "Queue"
        queueTemplate.tabImage = UIImage(systemName: "list.bullet") ?? UIImage()
        libraryTemplate = CPListTemplate(title: "Library", sections: [])
        libraryTemplate.tabTitle = "Library"
        libraryTemplate.tabImage = UIImage(systemName: "music.note.house") ?? UIImage()
        actionsTemplate = CPListTemplate(title: "Actions", sections: [])
        actionsTemplate.tabTitle = "Actions"
        actionsTemplate.tabImage = UIImage(systemName: "play.circle") ?? UIImage()
        root = CPTabBarTemplate(templates: [queueTemplate, libraryTemplate, actionsTemplate])
        refresher.refresh()
    }

    func attach(trackFetcher: TrackFetcher?) {
        refresher.attach(trackFetcher: trackFetcher)
        // the phone's banner can't be seen from the car
        errorSubscription = trackFetcher?.newErrorMessages
            .sink { [weak self] message in
                MainActor.assumeIsolated { self?.showError(message) }
            }
    }

    private func showError(_ message: String) {
        guard interfaceController.presentedTemplate == nil else { return }
        let ok = CPAlertAction(title: "OK", style: .cancel) { [weak self] _ in
            Task { @MainActor in
                self?.interfaceController.dismissTemplate(animated: true, completion: nil)
            }
        }
        let alert = CPAlertTemplate(titleVariants: [message], actions: [ok])
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
    }

    func detach() {
        refresher.detach()
        errorSubscription = nil
    }

    func limitsChanged() {
        refresher.limitsChanged()
    }

    func pushQueue() {
        guard upNextTemplate == nil else { return }
        // The tab bar already owns queueTemplate. Push a separate list and
        // let the navigation stack keep it alive until the user goes back.
        let template = CPListTemplate(title: "Queue", sections: [])
        upNextTemplate = template
        refresher.forget(.upNext)
        refresher.refresh()
        interfaceController.pushWithinDepthLimit(template, label: "Up Next", animated: true)
    }

    private func update(_ list: CarPlayList, with screen: CarPlayScreen) {
        switch list {
        case .queue: apply(screen, to: queueTemplate)
        case .upNext: if let upNextTemplate { apply(screen, to: upNextTemplate) }
        case .library: apply(screen, to: libraryTemplate)
        case .actions: apply(screen, to: actionsTemplate)
        }
    }

    private func apply(_ screen: CarPlayScreen, to template: CPListTemplate) {
        template.updateSections(sections(for: screen))
        template.emptyViewSubtitleVariants = screen.emptyMessage.map { [$0] } ?? []
    }

    private func sections(for screen: CarPlayScreen) -> [CPListSection] {
        screen.sections.map { section in
            let items = section.rows.map(item(for:))
            return CPListSection(items: items, header: section.header, sectionIndexTitle: nil)
        }
    }

    private func item(for row: CarPlayRow) -> CPListItem {
        let item = CPListItem(text: row.title, detailText: row.subtitle)
        loadArtwork(for: row, into: item)
        switch row.action {
        case .play: item.setImage(UIImage(systemName: "play.fill"))
        case .pause: item.setImage(UIImage(systemName: "pause.fill"))
        default: break
        }
        switch row.action {
        case .none:
            item.handler = { _, completion in completion() }
        case .requestClearQueue:
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated { self?.confirmClearQueue() }
                completion()
            }
        case .open(let destination):
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated { self?.push(destination) }
                completion()
            }
        default:
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    await self?.perform(row.action)
                    completion()
                }
            }
        }
        return item
    }

    private func perform(_ action: CarPlayAction) async {
        if await model.outcome(of: action).showNowPlaying {
            interfaceController.showNowPlaying(animated: true)
        }
    }

    // CarPlay asks for images lazily: load off the main actor, then set the image
    private func loadArtwork(for row: CarPlayRow, into item: CPListItem) {
        guard let key = row.artworkKey,
              let fetcher = model.trackFetcher
        else { return }
        let urls = row.artworkTrackHashes.compactMap { fetcher.localFileURL(forHash: $0) }
        guard !urls.isEmpty else { return }
        Task { [weak item] in
            guard let data = await TrackArtwork.shared.artwork(forKey: key, fileURLs: urls),
                  let image = UIImage(data: data)
            else { return }
            item?.setImage(image)
        }
    }

    private func confirmClearQueue() {
        let cancel = CPAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            Task { @MainActor in
                self?.interfaceController.dismissTemplate(animated: true, completion: nil)
            }
        }
        let clear = CPAlertAction(title: "Clear Queue", style: .destructive) { [weak self] _ in
            Task { @MainActor in
                self?.interfaceController.dismissTemplate(animated: true, completion: nil)
                await self?.model.perform(.confirmedClearQueue)
            }
        }
        let alert = CPAlertTemplate(titleVariants: ["Clear Queue?"], actions: [cancel, clear])
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
    }

    private func push(_ destination: CarPlayDestination) {
        let screen = model.screen(for: destination)
        let template = CPListTemplate(title: screen.title, sections: sections(for: screen))
        template.emptyViewSubtitleVariants = screen.emptyMessage.map { [$0] } ?? []
        interfaceController.pushWithinDepthLimit(template, label: screen.title, animated: true)
    }
}
