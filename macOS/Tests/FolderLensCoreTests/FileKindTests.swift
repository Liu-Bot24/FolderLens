import Testing
@testable import FolderLensCore

@Suite struct FileKindTests {
    @Test func classifiesByExtensionIgnoringCase() {
        #expect(FileKind.of(fileName: "IMG_0001.JPG") == .image)
        #expect(FileKind.of(fileName: "DSC00001.ARW") == .raw)
        #expect(FileKind.of(fileName: "clip.MOV") == .video)
        #expect(FileKind.of(fileName: "readme.md") == .markdown)
        #expect(FileKind.of(fileName: "archive.tar.gz") == .archive)
    }

    @Test func dotFilesAndMissingExtensionsAreOther() {
        #expect(FileKind.of(fileName: ".DS_Store") == .other)
        #expect(FileKind.of(fileName: "Makefile") == .other)
        #expect(FileKind.of(fileName: "trailing.") == .other)
    }
}
