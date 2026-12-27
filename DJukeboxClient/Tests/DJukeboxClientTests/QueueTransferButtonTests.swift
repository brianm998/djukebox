import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

@MainActor
struct QueueTransferButtonTests {
    private func button(_ queue: PlayingQueueType, isEmpty: Bool = false,
                        running: QueueMoveDirection? = nil, state: QueueTransfer.State = .idle,
                        finding: Bool = false, carPlay: Bool = false) -> QueueMoveButton?
    {
        .shown(queue: queue, isEmpty: isEmpty, running: running, state: state,
               isFindingServer: finding, isCarPlayConnected: carPlay, device: "iPhone")
    }

    @Test(arguments: [false, true])
    func atRest(carPlay: Bool) {
        for state: QueueTransfer.State in [.idle, .failed("no")] {
            for running: QueueMoveDirection? in [nil, .toPhone, .toServer] {
                #expect(button(.remote, isEmpty: true, running: running, state: state,
                               carPlay: carPlay) == nil)
                #expect(button(.local, isEmpty: true, running: running, state: state,
                               carPlay: carPlay) == nil)
                #expect(button(.remote, running: running, state: state, carPlay: carPlay)
                        == QueueMoveButton(direction: .toPhone, title: "Move to iPhone"))
                let toServer = button(.local, running: running, state: state, carPlay: carPlay)
                #expect(toServer?.title == "Move to Server")
                #expect(toServer?.isEnabled == !carPlay)
                #expect(toServer?.reason == (carPlay ? "Not while CarPlay is connected" : nil))
            }
        }
    }

    // a running move keeps its button, whatever is shown or empty meanwhile
    @Test(arguments: [QueueMoveDirection.toPhone, .toServer], [false, true])
    func whileMoving(direction: QueueMoveDirection, carPlay: Bool) {
        let title = direction == .toPhone ? "Move to iPhone" : "Move to Server"
        for queue: PlayingQueueType in [.local, .remote] {
            for isEmpty in [false, true] {
                for (state, finding, progress, canCancel): (QueueTransfer.State, Bool, String, Bool) in [
                    (.preparing, true, "Finding the server…", true),
                    (.preparing, false, "Preparing…", true),
                    (.needsConfirmation(server: nil, phone: nil), false, "Preparing…", true),
                    (.moving, false, "Moving…", false),
                ] {
                    #expect(button(queue, isEmpty: isEmpty, running: direction, state: state,
                                   finding: finding, carPlay: carPlay)
                            == QueueMoveButton(direction: direction, title: title, isEnabled: false,
                                               progress: progress, canCancel: canCancel))
                }
            }
        }
    }

    @Test func iPadIsNamed() {
        #expect(QueueMoveButton.shown(queue: .remote, isEmpty: false, running: nil, state: .idle,
                                      isFindingServer: false, isCarPlayConnected: false,
                                      device: "iPad")?.title == "Move to iPad")
    }

    @Test func confirmationText() {
        let toPhone = QueueReplaceConfirmation(.toPhone, server: makeTrack("Far"),
                                               phone: makeTrack("Near"), device: "iPhone")
        #expect(toPhone.title == "Replace the queue on this iPhone?")
        #expect(toPhone.message == "The server's queue starts with “Far” by Artist. "
                + "This iPhone's queue starts with “Near” by Artist. "
                + "The queue on this iPhone will be discarded.")

        let toServer = QueueReplaceConfirmation(.toServer, server: makeTrack("Far"),
                                                phone: makeTrack("Near"), device: "iPad")
        #expect(toServer.title == "Replace the queue on the server?")
        #expect(toServer.message == "This iPad's queue starts with “Near” by Artist. "
                + "The server's queue starts with “Far” by Artist. "
                + "The queue on the server will be discarded.")

        let emptied = QueueReplaceConfirmation(.toServer, server: nil, phone: nil, device: "iPhone")
        #expect(emptied.message.contains("The server's queue is now empty."))
        #expect(emptied.message.contains("a song that isn't known here"))
    }

    private func offlineBrowser() -> ServerBrowser {
        let browser = ServerBrowser(autoFallbackToLocal: true, environment: makeEnvironment())
        browser.goOffline()
        return browser
    }

    @Test func failureReachesTheBanner() async throws {
        let browser = offlineBrowser()
        let fetcher = try #require(browser.currentClient?.trackFetcher)
        let control = QueueTransferControl(browser: browser)
        control.start(.toServer, with: fetcher.queueTransfer)
        await control.following?.value
        #expect(fetcher.userError?.message == "The phone's queue is empty.")
        #expect(control.running == nil)
    }

    @Test func carPlayCancelsOnlyAMoveToTheServer() throws {
        let browser = offlineBrowser()
        let fetcher = try #require(browser.currentClient?.trackFetcher)
        let control = QueueTransferControl(browser: browser)

        // not yet run: the move's task needs the main actor
        control.start(.toServer, with: fetcher.queueTransfer)
        #expect(control.running === fetcher.queueTransfer)
        control.carPlayConnected()
        #expect(control.running == nil)

        control.start(.toPhone, with: fetcher.queueTransfer)
        control.carPlayConnected()
        #expect(control.running != nil)
        control.cancel()
        #expect(control.running == nil)
    }
}
