import Foundation
import Testing
@testable import ServerSetupCore

struct MusicFolderTests {
    private func status(of path: String) async -> FolderStatus {
        var last = FolderStatus.checking
        for await status in MusicFolder.scan(path) { last = status }
        return last
    }

    @Test func countsSongsInEveryFolderButNotHiddenOnes() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        for name in ["a.mp3", "Band/Album/b.FLAC", "Band/c.m4a", "Band/c.json", "cover.jpg",
                     ".hidden.mp3", ".trash/d.mp3"] {
            try box.file(name)
        }
        #expect(await status(of: box.music.path) == .counted(3))

        let link = box.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: box.music)
        #expect(await status(of: link.path) == .counted(3))
    }

    @Test func foldersThatCannotBeUsed() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(await status(of: box.music.path) == .unusable(.empty))
        try box.file(".DS_Store")
        #expect(await status(of: box.music.path) == .unusable(.empty))
        #expect(await status(of: box.root.path + "/nowhere") == .unusable(.missing))
        let file = try box.file("a.mp3")
        #expect(await status(of: file.path) == .unusable(.notAFolder))

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: box.music.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                   ofItemAtPath: box.music.path)
        }
        #expect(await status(of: box.music.path) == .unusable(.unreadable))

        for problem in FolderProblem.allCases {
            #expect(!FolderStatus.unusable(problem).isUsable)
            #expect(!problem.message.isEmpty)
        }
    }

    @Test func filesWithoutSongsOnlyWarn() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.file("notes.txt")
        let result = await status(of: box.music.path)
        #expect(result == .counted(0))
        #expect(result.isUsable)
        #expect(result.message.hasPrefix("Warning"))
    }
}
