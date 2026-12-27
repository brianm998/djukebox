import Foundation
import AVFoundation

// Why the on-device queue stopped instead of moving on. The track that couldn't
// be played stays at the head of the queue.
public enum PlaybackProblem: Equatable, Sendable {
    case serverUnreachable
    case repeatedFailures   // several tracks in a row were unplayable

    // What the playback log calls it
    var logName: String {
        switch self {
        case .serverUnreachable: return "server-unreachable"
        case .repeatedFailures:  return "repeated-failures"
        }
    }

    public var message: String {
        switch self {
        case .serverUnreachable: return "Server unreachable"
        case .repeatedFailures:  return "Several tracks couldn't be played"
        }
    }
}

enum PlaybackFailure {
    // AVError.Code.mediaServicesWereReset, which the macOS SDK doesn't declare
    static let mediaServicesWereResetCode = -11819

    static func isMediaServicesReset(_ error: Error?) -> Bool {
        let error = error as NSError?
        return error?.domain == AVFoundationErrorDomain
            && error?.code == mediaServicesWereResetCode
    }

    // True only for an error that says this track itself is bad: it can't be
    // decoded, or the server doesn't have it. Anything else from a stream (a
    // refused connection, a timeout, an unexplained failure) may well work
    // later, so the track must not be dropped.
    static func isBadTrack(_ error: Error?) -> Bool {
        var next = error as NSError?
        while let error = next {
            switch error.domain {
            case AVFoundationErrorDomain:
                let decodeCodes: [AVError.Code] = [.decodeFailed, .failedToParse,
                                                   .fileFormatNotRecognized, .decoderNotFound]
                if decodeCodes.contains(where: { $0.rawValue == error.code }) { return true }
            case NSURLErrorDomain:
                if error.code == NSURLErrorFileDoesNotExist { return true }
            case "CoreMediaErrorDomain", NSOSStatusErrorDomain:
                if error.code == -12938 { return true }   // HTTP 404
            default:
                break
            }
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}
