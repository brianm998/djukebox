import SwiftUI

// Says how many of a moved queue's songs are here, how far the downloads have
// got, and which failed, with a retry. Takes no space otherwise.
public struct DownloadStatusView: View {
    private let trackFetcher: TrackFetcher
    @ObservedObject private var downloads: TrackDownloads

    // a long list of failures would push everything else off the screen
    private let listedFailures = 3

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
        self.downloads = trackFetcher.downloads
    }

    public var body: some View {
        if let songs = trackFetcher.queueTransfer.songsOnPhone {
            Text("\(songs.here) of \(songs.total) songs on this phone")
              .foregroundStyle(DJTheme.textSecondary)
              .padding(.horizontal)
        }
        if downloads.progress.isActive {
            VStack {
                Text("Downloading \(downloads.progress.finished) of \(downloads.progress.total)")
                  .foregroundStyle(DJTheme.textSecondary)
                ProgressView(value: Double(downloads.progress.finished),
                             total: Double(downloads.progress.total))
            }
              .padding(.horizontal)
        }
        if !downloads.failures.isEmpty {
            VStack(alignment: .leading) {
                HStack {
                    Text("\(downloads.failures.count) downloads failed")
                      .foregroundStyle(DJTheme.textSecondary)
                    Button("Retry") { trackFetcher.retryFailedDownloads() }
                    Button("Dismiss") { downloads.dismissFailures() }
                }
                ForEach(downloads.failures.prefix(listedFailures)) { failure in
                    Text("\(failure.track.Title): \(failure.reason)")
                      .font(.caption)
                      .foregroundStyle(DJTheme.textSecondary)
                      .lineLimit(1)
                }
                if downloads.failures.count > listedFailures {
                    Text("and \(downloads.failures.count - listedFailures) more")
                      .font(.caption)
                      .foregroundStyle(DJTheme.textSecondary)
                }
            }
              .padding(.horizontal)
        }
    }
}
