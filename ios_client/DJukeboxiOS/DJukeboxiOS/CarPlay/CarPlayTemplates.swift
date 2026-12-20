//
//  CarPlayTemplates.swift
//  DJukeboxiOS
//
//  Thin adapter from CarPlayContentModel (platform-neutral, unit-tested) to
//  CarPlay list templates: a tab bar with Queue and Library.
//

import UIKit
import CarPlay
import Combine
import DJukeboxClient

@MainActor
final class CarPlayTemplates {
    private let interfaceController: CPInterfaceController
    private let model: CarPlayContentModel
    private let queueTemplate: CPListTemplate
    private weak var upNextTemplate: CPListTemplate?
    private let libraryTemplate: CPListTemplate
    let root: CPTabBarTemplate
    private var observer: AnyCancellable?

    init(interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        self.model = CarPlayContentModel(trackFetcher: nil,
                                         maxItems: CPListTemplate.maximumItemCount,
                                         maxSections: CPListTemplate.maximumSectionCount)
        queueTemplate = CPListTemplate(title: "Queue", sections: [])
        queueTemplate.tabTitle = "Queue"
        queueTemplate.tabImage = UIImage(systemName: "list.bullet") ?? UIImage()
        libraryTemplate = CPListTemplate(title: "Library", sections: [])
        libraryTemplate.tabTitle = "Library"
        libraryTemplate.tabImage = UIImage(systemName: "music.note.house") ?? UIImage()
        root = CPTabBarTemplate(templates: [queueTemplate, libraryTemplate])
        refresh()
    }

    func attach(trackFetcher: TrackFetcher?) {
        model.trackFetcher = trackFetcher
        observer = trackFetcher?.objectWillChange
            .receive(on: DispatchQueue.main)   // after the change has landed
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        refresh()
    }

    func detach() {
        observer = nil
        model.trackFetcher = nil
    }

    func pushQueue() {
        guard upNextTemplate == nil else { return }
        // The tab bar already owns queueTemplate. Push a separate list and
        // let the navigation stack keep it alive until the user goes back.
        let template = CPListTemplate(title: "Queue", sections: [])
        apply(model.queueScreen(), to: template)
        upNextTemplate = template
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }

    private func refresh() {
        let queue = model.queueScreen()
        apply(queue, to: queueTemplate)
        if let upNextTemplate {
            apply(queue, to: upNextTemplate)
        }
        apply(model.screen(for: .letters), to: libraryTemplate)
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
        switch row.action {
        case .none:
            item.handler = { _, completion in completion() }
        case .open(let destination):
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated { self?.push(destination) }
                completion()
            }
        default:
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    await self?.model.perform(row.action)
                    completion()
                }
            }
        }
        return item
    }

    private func push(_ destination: CarPlayDestination) {
        let screen = model.screen(for: destination)
        let template = CPListTemplate(title: screen.title, sections: sections(for: screen))
        template.emptyViewSubtitleVariants = screen.emptyMessage.map { [$0] } ?? []
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }
}
