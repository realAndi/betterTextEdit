import Foundation
import PDFKit
import Testing

/// Protected documents made by qpdf, so that what's tested is reading other
/// people's encryption and not just our own. Each says "Secret words", is
/// titled "Locked title", opens with "open" and is owned by "boss" — except the
/// last, which anyone can open and only "boss" may change.
private enum Protected: String, CaseIterable {
    case rc40 = """
    JVBERi0xLjMKJb/3ov4KMSAwIG9iago8PCAvUGFnZXMgMyAwIFIgL1R5cGUgL0NhdGFsb2cgPj4K
    ZW5kb2JqCjIgMCBvYmoKPDwgL1RpdGxlIDxjNzkzODJmZWY2NmIyMjgwYzQ1ZmYwNjA+ID4+CmVu
    ZG9iagozIDAgb2JqCjw8IC9Db3VudCAxIC9LaWRzIFsgNCAwIFIgXSAvVHlwZSAvUGFnZXMgPj4K
    ZW5kb2JqCjQgMCBvYmoKPDwgL0NvbnRlbnRzIDUgMCBSIC9NZWRpYUJveCBbIDAgMCA2MTIgNzky
    IF0gL1BhcmVudCAzIDAgUiAvUmVzb3VyY2VzIDw8IC9Gb250IDw8IC9GMSA2IDAgUiA+PiA+PiAv
    VHlwZSAvUGFnZSA+PgplbmRvYmoKNSAwIG9iago8PCAvTGVuZ3RoIDUxIC9GaWx0ZXIgL0ZsYXRl
    RGVjb2RlID4+CnN0cmVhbQqRVqorXjUmoENAh+k0FLZEr1VMkgi2CdrjMVlxcENp/2PgcgMlQCVc
    syuKAIv4a0xnbZsKZW5kc3RyZWFtCmVuZG9iago2IDAgb2JqCjw8IC9CYXNlRm9udCAvSGVsdmV0
    aWNhIC9FbmNvZGluZyAvV2luQW5zaUVuY29kaW5nIC9TdWJ0eXBlIC9UeXBlMSAvVHlwZSAvRm9u
    dCA+PgplbmRvYmoKNyAwIG9iago8PCAvRmlsdGVyIC9TdGFuZGFyZCAvTGVuZ3RoIDQwIC9PIDxk
    NTVkMmVhYmI5N2QzMDk4MTVkNTMwYjk2MDE4MWY2MjUzMWZiMDM5ZmNiNmE2YmYzZmZkZmE4MGVh
    NDdjMzQ2PiAvUCAtMTIgL1IgMiAvVSA8YzkwNmNjM2U2NGY0MzVhYzlhYzZiYzYxZWExMWQ0YmEz
    ZGZkMDc2N2JlMmYxODk0YjFmOGEyMjMyZDQ3MjJiOT4gL1YgMSA+PgplbmRvYmoKeHJlZgowIDgK
    MDAwMDAwMDAwMCA2NTUzNSBmIAowMDAwMDAwMDE1IDAwMDAwIG4gCjAwMDAwMDAwNjQgMDAwMDAg
    biAKMDAwMDAwMDExOSAwMDAwMCBuIAowMDAwMDAwMTc4IDAwMDAwIG4gCjAwMDAwMDAzMDYgMDAw
    MDAgbiAKMDAwMDAwMDQyOCAwMDAwMCBuIAowMDAwMDAwNTI1IDAwMDAwIG4gCnRyYWlsZXIgPDwg
    L0luZm8gMiAwIFIgL1Jvb3QgMSAwIFIgL1NpemUgOCAvSUQgWzxjN2EyYjBhYjM2ZDM4ZmQwNzQ1
    YjhmN2Q1ZTU3Y2QyNj48YzdhMmIwYWIzNmQzOGZkMDc0NWI4ZjdkNWU1N2NkMjY+XSAvRW5jcnlw
    dCA3IDAgUiA+PgpzdGFydHhyZWYKNzMyCiUlRU9GCg==
    """
    case rc128 = """
    JVBERi0xLjQKJb/3ov4KMSAwIG9iago8PCAvUGFnZXMgMyAwIFIgL1R5cGUgL0NhdGFsb2cgPj4K
    ZW5kb2JqCjIgMCBvYmoKPDwgL1RpdGxlIDxhYTM3Yjg0OTYwOTgwNWIwMTA4NGE3ZWM+ID4+CmVu
    ZG9iagozIDAgb2JqCjw8IC9Db3VudCAxIC9LaWRzIFsgNCAwIFIgXSAvVHlwZSAvUGFnZXMgPj4K
    ZW5kb2JqCjQgMCBvYmoKPDwgL0NvbnRlbnRzIDUgMCBSIC9NZWRpYUJveCBbIDAgMCA2MTIgNzky
    IF0gL1BhcmVudCAzIDAgUiAvUmVzb3VyY2VzIDw8IC9Gb250IDw8IC9GMSA2IDAgUiA+PiA+PiAv
    VHlwZSAvUGFnZSA+PgplbmRvYmoKNSAwIG9iago8PCAvTGVuZ3RoIDUxIC9GaWx0ZXIgL0ZsYXRl
    RGVjb2RlID4+CnN0cmVhbQoC5JBkd2Dknd86j69yti6NgTiyfzclB/jigeM9PTS1O9CvhWakRvRJ
    LcFCwD+zegJORM4KZW5kc3RyZWFtCmVuZG9iago2IDAgb2JqCjw8IC9CYXNlRm9udCAvSGVsdmV0
    aWNhIC9FbmNvZGluZyAvV2luQW5zaUVuY29kaW5nIC9TdWJ0eXBlIC9UeXBlMSAvVHlwZSAvRm9u
    dCA+PgplbmRvYmoKNyAwIG9iago8PCAvRmlsdGVyIC9TdGFuZGFyZCAvTGVuZ3RoIDEyOCAvTyA8
    ZjNmOWZhYmU0YWFhODAwNTQ3ZmFhOTUxMGM2NjU5MWYyMmQxZjhhMmZkNDk5NGRiMWM3NDk5MThm
    ZDg1MzMzZj4gL1AgLTEwNTIgL1IgMyAvVSA8NDkzNTdiOWY1YWRmOGVkNmQ1YmVlNGFkOTY4ZDg1
    MzEwMDIxNDQ2OTkwYjllNDExNDA3MWE0ZDkxMDQ5ODRjMT4gL1YgMiA+PgplbmRvYmoKeHJlZgow
    IDgKMDAwMDAwMDAwMCA2NTUzNSBmIAowMDAwMDAwMDE1IDAwMDAwIG4gCjAwMDAwMDAwNjQgMDAw
    MDAgbiAKMDAwMDAwMDExOSAwMDAwMCBuIAowMDAwMDAwMTc4IDAwMDAwIG4gCjAwMDAwMDAzMDYg
    MDAwMDAgbiAKMDAwMDAwMDQyOCAwMDAwMCBuIAowMDAwMDAwNTI1IDAwMDAwIG4gCnRyYWlsZXIg
    PDwgL0luZm8gMiAwIFIgL1Jvb3QgMSAwIFIgL1NpemUgOCAvSUQgWzxjN2EyYjBhYjM2ZDM4ZmQw
    NzQ1YjhmN2Q1ZTU3Y2QyNj48YzdhMmIwYWIzNmQzOGZkMDc0NWI4ZjdkNWU1N2NkMjY+XSAvRW5j
    cnlwdCA3IDAgUiA+PgpzdGFydHhyZWYKNzM1CiUlRU9GCg==
    """
    case aes128 = """
    JVBERi0xLjYKJb/3ov4KMSAwIG9iago8PCAvUGFnZXMgMyAwIFIgL1R5cGUgL0NhdGFsb2cgPj4K
    ZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL09ialN0bSAvTGVuZ3RoIDIyNCAvRmlsdGVyIC9GbGF0
    ZURlY29kZSAvTiA0IC9GaXJzdCAyMSA+PgpzdHJlYW0Kc28hyMTt3pmY4UpqYl3NJig4rABKGMWQ
    69oOwvTK/gJpY7/AYTKjY98PKHfgc3bbWLZzu7JX7H2Lwa20883l1stKUzBPw78JdeetSEikcPo3
    qf4ecC2vWOreyl74aogOQX6QXUjBhQLM1KPf25N0XJh03NHKUtVvOeFqVjj3J+vxMYAiH5Uko/xt
    fgnkSrvcFEail+E11l3CAxbwzt8NQQy1kjcacGbc5aPX4efQyWBstctXfhoiO3ksP3qbW2DJ9DSU
    POL2F/Djm972QGOEHwob275NrWiLw5zEihmmQEsKZW5kc3RyZWFtCmVuZG9iago3IDAgb2JqCjw8
    IC9MZW5ndGggODAgL0ZpbHRlciAvRmxhdGVEZWNvZGUgPj4Kc3RyZWFtCqdTK/eNDPFy5paWcPhk
    KCJHB+bLPp0tkwt0ZkQflGfahHWij9pIcbtOikqKPrDCk8Ajey0ThbaJafxmrL2dg79aWhhzFvZc
    5MKN0CJnNPv8CmVuZHN0cmVhbQplbmRvYmoKOCAwIG9iago8PCAvQ0YgPDwgL1N0ZENGIDw8IC9B
    dXRoRXZlbnQgL0RvY09wZW4gL0NGTSAvQUVTVjIgL0xlbmd0aCAxNiA+PiA+PiAvRmlsdGVyIC9T
    dGFuZGFyZCAvTGVuZ3RoIDEyOCAvTyA8ZjNmOWZhYmU0YWFhODAwNTQ3ZmFhOTUxMGM2NjU5MWYy
    MmQxZjhhMmZkNDk5NGRiMWM3NDk5MThmZDg1MzMzZj4gL09FIDw+IC9QIC0xMDUyIC9SIDQgL1N0
    bUYgL1N0ZENGIC9TdHJGIC9TdGRDRiAvVSA8NDkzNTdiOWY1YWRmOGVkNmQ1YmVlNGFkOTY4ZDg1
    MzEwMDIxNDQ2OTkwYjllNDExNDA3MWE0ZDkxMDQ5ODRjMT4gL1VFIDw+IC9WIDQgPj4KZW5kb2Jq
    CjkgMCBvYmoKPDwgL1R5cGUgL1hSZWYgL0xlbmd0aCA0MiAvRmlsdGVyIC9GbGF0ZURlY29kZSAv
    RGVjb2RlUGFybXMgPDwgL0NvbHVtbnMgNCAvUHJlZGljdG9yIDEyID4+IC9XIFsgMSAyIDEgXSAv
    SW5mbyA2IDAgUiAvUm9vdCAxIDAgUiAvU2l6ZSAxMCAvSUQgWzxjN2EyYjBhYjM2ZDM4ZmQwNzQ1
    YjhmN2Q1ZTU3Y2QyNj48YzdhMmIwYWIzNmQzOGZkMDc0NWI4ZjdkNWU1N2NkMjY+XSAvRW5jcnlw
    dCA4IDAgUiA+PgpzdHJlYW0KeJxjYgACJkYGfgYmBgZDEOsQiMXAiET8Z2z+y8TAOB0owWjDAABI
    VgRxCmVuZHN0cmVhbQplbmRvYmoKc3RhcnR4cmVmCjg1NgolJUVPRgo=
    """
    case aes256 = """
    JVBERi0xLjcKJb/3ov4KMSAwIG9iago8PCAvRXh0ZW5zaW9ucyA8PCAvQURCRSA8PCAvQmFzZVZl
    cnNpb24gLzEuNyAvRXh0ZW5zaW9uTGV2ZWwgOCA+PiA+PiAvUGFnZXMgMyAwIFIgL1R5cGUgL0Nh
    dGFsb2cgPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL09ialN0bSAvTGVuZ3RoIDIyNCAvRmls
    dGVyIC9GbGF0ZURlY29kZSAvTiA0IC9GaXJzdCAyMSA+PgpzdHJlYW0Keepg8xqSHQzVS00QvtRA
    oq592FdBCEYVzn7HDu4r2cgPbXfuwBg1rlH+Ux636GTkEZwSzgJveVVc7ntiglFxatLNQ36BdUyB
    9TqqjqXABGYdn62cEkTdY1h/HnhQ2Mc/4ILf+fVqAKWKX8VDJeA5StKxnNJyPhK0hHLBiSP+apfF
    oVIPvumnYUHm/hAF9JTiWoiqIOW7fH7oUNUXvpQcUyP5paIa6ZFUCi1mfx/Br94vRdqYj/01jqw5
    Sno4vWULc8Y4VLiZdxiOba56ajvtEc5CZ5IGp+1JgE/by6uTrroKZW5kc3RyZWFtCmVuZG9iago3
    IDAgb2JqCjw8IC9MZW5ndGggODAgL0ZpbHRlciAvRmxhdGVEZWNvZGUgPj4Kc3RyZWFtCurLpSs2
    lodvVAjb6yZX/nCBspOjBUBV89EFvWCx+cYkvtXREjJvAIskZkVxKUKfU3l4i+C1nufjnuNBATzK
    S+BVrbzKzZtx4aZlJIZGynE2CmVuZHN0cmVhbQplbmRvYmoKOCAwIG9iago8PCAvQ0YgPDwgL1N0
    ZENGIDw8IC9BdXRoRXZlbnQgL0RvY09wZW4gL0NGTSAvQUVTVjMgL0xlbmd0aCAzMiA+PiA+PiAv
    RmlsdGVyIC9TdGFuZGFyZCAvTGVuZ3RoIDI1NiAvTyA8MjE0Y2M3NWQ3YWNkOWQ1YjdjMzg1ZDE1
    YjQ5NzRkYWEwNTkxODAxYTc3NzViNmVkZTJiZmQxMjRlNzk5MDM3NGU0YmQyMmZmNjg4N2Y3NjYw
    MjZhZThkY2NiZWYyMjkxPiAvT0UgPDJmNTU1YjViMmFlMTU3NDExMzI5YzRiNjNkZWRjYzM1NmMz
    YmRjNTQzZmI2MTk1OTI3Mjk4OGFlZGIzYWM1MzY+IC9QIC0xMDUyIC9QZXJtcyA8ZTliODE1OTg2
    NGE5NTZmY2YyN2YxYWNiNzc2MjFkMjc+IC9SIDYgL1N0bUYgL1N0ZENGIC9TdHJGIC9TdGRDRiAv
    VSA8YzcxNjkzMmM3ZjU3ZjQxMzc5NzI1YWNhNTUzNTk5MjVmOWM3ODc4MmMxMjhmYmViNzM1MTll
    N2ZlYzQxMzU0M2FmYTAzNGY5YzAyYTZiYmZlMmFjMjVkZTQ1MjY5NTMzPiAvVUUgPDhmNjEyMGVi
    Zjk0NmQ2ZTM1MjFiYWMxMDhiYjFhNWNlNjFlZmI5NmQ2NjI3NTRjZGE0NDE1ZDFkYTg5OGUyNjA+
    IC9WIDUgPj4KZW5kb2JqCjkgMCBvYmoKPDwgL1R5cGUgL1hSZWYgL0xlbmd0aCA0MiAvRmlsdGVy
    IC9GbGF0ZURlY29kZSAvRGVjb2RlUGFybXMgPDwgL0NvbHVtbnMgNCAvUHJlZGljdG9yIDEyID4+
    IC9XIFsgMSAyIDEgXSAvSW5mbyA2IDAgUiAvUm9vdCAxIDAgUiAvU2l6ZSAxMCAvSUQgWzxjN2Ey
    YjBhYjM2ZDM4ZmQwNzQ1YjhmN2Q1ZTU3Y2QyNj48YzdhMmIwYWIzNmQzOGZkMDc0NWI4ZjdkNWU1
    N2NkMjY+XSAvRW5jcnlwdCA4IDAgUiA+PgpzdHJlYW0KeJxjYgACJkYGfgYmBoZiEKsBxGJgRCL+
    Mx79y8TAOB0owaTGAABMjwSeCmVuZHN0cmVhbQplbmRvYmoKc3RhcnR4cmVmCjExNTYKJSVFT0YK
    """
    case restricted = """
    JVBERi0xLjYKJb/3ov4KMSAwIG9iago8PCAvUGFnZXMgMyAwIFIgL1R5cGUgL0NhdGFsb2cgPj4K
    ZW5kb2JqCjIgMCBvYmoKPDwgL1RpdGxlIDw4ZjMyNDc0YWFiZDQ2YTc0YmJkZDM3MDI4MzAxOWQy
    Nzk3ZjZiZmIxNWI4MWY2MWRmZWY0YzgyMzMzOTMwOTg1PiA+PgplbmRvYmoKMyAwIG9iago8PCAv
    Q291bnQgMSAvS2lkcyBbIDQgMCBSIF0gL1R5cGUgL1BhZ2VzID4+CmVuZG9iago0IDAgb2JqCjw8
    IC9Db250ZW50cyA1IDAgUiAvTWVkaWFCb3ggWyAwIDAgNjEyIDc5MiBdIC9QYXJlbnQgMyAwIFIg
    L1Jlc291cmNlcyA8PCAvRm9udCA8PCAvRjEgNiAwIFIgPj4gPj4gL1R5cGUgL1BhZ2UgPj4KZW5k
    b2JqCjUgMCBvYmoKPDwgL0xlbmd0aCA4MCAvRmlsdGVyIC9GbGF0ZURlY29kZSA+PgpzdHJlYW0K
    4Sgb7Vz1Z+Z08vako9LY3qZ2G869QlxrCvaQGqbnQQpuVulDI7VJ/UxEx38LjqrJTh9n5tQUAZ/U
    iGywrWiW3sMrrCkAzWsRZ8UZQj4vaYQKZW5kc3RyZWFtCmVuZG9iago2IDAgb2JqCjw8IC9CYXNl
    Rm9udCAvSGVsdmV0aWNhIC9FbmNvZGluZyAvV2luQW5zaUVuY29kaW5nIC9TdWJ0eXBlIC9UeXBl
    MSAvVHlwZSAvRm9udCA+PgplbmRvYmoKNyAwIG9iago8PCAvQ0YgPDwgL1N0ZENGIDw8IC9BdXRo
    RXZlbnQgL0RvY09wZW4gL0NGTSAvQUVTVjIgL0xlbmd0aCAxNiA+PiA+PiAvRmlsdGVyIC9TdGFu
    ZGFyZCAvTGVuZ3RoIDEyOCAvTyA8YjQzNmQxOGUyYzYwNDQxYTZkOGY2ZDQ2OTc5YzE2NDFmMzA1
    ZjkxYzAzMGZhYWVkZTMxMDBlNjZiNmRhZjNiYj4gL09FIDw+IC9QIC0xMzI0IC9SIDQgL1N0bUYg
    L1N0ZENGIC9TdHJGIC9TdGRDRiAvVSA8ZmQxZjUwNDk1ZjE4NDMzNDg5NzI3YTRkMWNmMDYwMzgw
    MDIxNDQ2OTkwYjllNDExNDA3MWE0ZDkxMDQ5ODRjMT4gL1VFIDw+IC9WIDQgPj4KZW5kb2JqCnhy
    ZWYKMCA4CjAwMDAwMDAwMDAgNjU1MzUgZiAKMDAwMDAwMDAxNSAwMDAwMCBuIAowMDAwMDAwMDY0
    IDAwMDAwIG4gCjAwMDAwMDAxNTkgMDAwMDAgbiAKMDAwMDAwMDIxOCAwMDAwMCBuIAowMDAwMDAw
    MzQ2IDAwMDAwIG4gCjAwMDAwMDA0OTcgMDAwMDAgbiAKMDAwMDAwMDU5NCAwMDAwMCBuIAp0cmFp
    bGVyIDw8IC9JbmZvIDIgMCBSIC9Sb290IDEgMCBSIC9TaXplIDggL0lEIFs8YzdhMmIwYWIzNmQz
    OGZkMDc0NWI4ZjdkNWU1N2NkMjY+PGM3YTJiMGFiMzZkMzhmZDA3NDViOGY3ZDVlNTdjZDI2Pl0g
    L0VuY3J5cHQgNyAwIFIgPj4Kc3RhcnR4cmVmCjkxMAolJUVPRgo=
    """

    var data: Data { Data(base64Encoded: rawValue, options: .ignoreUnknownCharacters) ?? Data() }

    /// Everything that needs a password to open.
    static let locked: [Protected] = [.rc40, .rc128, .aes128, .aes256]
}

private func words(_ file: PDFFile) -> String {
    guard let page = file.pageReference(at: 0) else { return "" }
    return PDFTextReader.read(page: page, in: file).runs.map(\.text).joined()
}

private func title(_ file: PDFFile) -> String { PDFMetadata(file: file).title }

@Suite("Passwords")
struct SecurityTests {
    @Test("Opens with either password, and knows which it was", arguments: Protected.locked)
    fileprivate func opens(_ document: Protected) throws {
        for (password, isOwner) in [("open", false), ("boss", true)] {
            let file = try PDFFile(data: document.data, password: password)
            #expect(!file.isEncrypted)
            #expect(file.security?.isOwner == isOwner)
            #expect(words(file) == "Secret words")
            #expect(title(file) == "Locked title")
        }
    }

    @Test("Stays shut without one", arguments: Protected.locked)
    fileprivate func staysShut(_ document: Protected) throws {
        for password in ["", "wrong", "Open", "bos"] {
            let file = try PDFFile(data: document.data, password: password)
            #expect(file.isEncrypted)
            #expect(words(file) != "Secret words")
            #expect(throws: PDFDocumentRewriter.RewriteError.self) { _ = try PDFDocumentRewriter.rewrite(file) }
        }
    }

    @Test("A document asking not to be changed is only changed by its owner")
    func restrictions() throws {
        let anyone = try PDFFile(data: Protected.restricted.data)
        #expect(!anyone.isEncrypted)
        #expect(anyone.security?.allowsEditing == false)
        #expect(anyone.security?.permissions.contains(.print) == true)
        #expect(try PDFFile(data: Protected.restricted.data, password: "boss").security?.allowsEditing == true)
    }

    @Test("A change to a protected file is protected the same way", arguments: Protected.locked)
    fileprivate func editing(_ document: Protected) throws {
        let file = try PDFFile(data: document.data, password: "boss")
        var metadata = PDFMetadata(file: file)
        metadata.title = "Changed in secret"
        let edited = try PDFPageOperations.rotate(
            page: 0, by: 90, in: PDFFile(data: metadata.write(into: file), password: "boss")
        )

        #expect(edited.starts(with: document.data))
        #expect(edited.range(of: Data("Changed in secret".utf8)) == nil, "the new title went out in the clear")
        for password in ["open", "boss"] {
            let read = try PDFFile(data: edited, password: password)
            #expect(title(read) == "Changed in secret")
            #expect(words(read) == "Secret words")
            // And to somebody else's reader.
            let document = try #require(PDFDocument(data: edited))
            #expect(document.isLocked)
            #expect(document.unlock(withPassword: password))
            #expect(document.string?.contains("Secret words") == true)
            #expect(document.page(at: 0)?.rotation == 90)
            #expect(document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == "Changed in secret")
        }
    }

    @Test("Taking the password off leaves a document that needs none", arguments: Protected.allCases)
    fileprivate func removing(_ document: Protected) throws {
        let plain = try PDFDocumentRewriter.rewrite(PDFFile(data: document.data, password: "boss"), protecting: .none)
        let file = try PDFFile(data: plain)
        #expect(file.trailer["Encrypt"] == nil)
        #expect(words(file) == "Secret words")
        #expect(PDFDocument(data: plain)?.string?.contains("Secret words") == true)
    }

    @Test("Tidying a protected file up leaves its passwords on", arguments: Protected.locked)
    fileprivate func rewriting(_ document: Protected) throws {
        let whole = try PDFDocumentRewriter.rewrite(PDFFile(data: document.data, password: "boss"))
        #expect(try PDFFile(data: whole).isEncrypted)
        for password in ["open", "boss"] {
            #expect(words(try PDFFile(data: whole, password: password)) == "Secret words")
            #expect(PDFDocument(data: whole)?.unlock(withPassword: password) == true)
        }
    }

    @Test("A new password works in both senses", arguments: ["pass", "", "p@ss w0rd~()\\"])
    func protecting(_ user: String) throws {
        let plain = try PDFFile(data: PDFDocumentRewriter.rewrite(PDFFile(data: Protected.aes256.data, password: "boss"), protecting: .none))
        let protected = try PDFDocumentRewriter.rewrite(
            plain, protecting: .new(user: user, owner: "owner", permissions: [.print, .copy])
        )
        #expect(protected.range(of: Data("Locked title".utf8)) == nil)

        let read = try PDFFile(data: protected, password: user)
        #expect(words(read) == "Secret words")
        #expect(read.security?.allowsEditing == false)
        #expect(read.security?.permissions.isSuperset(of: [.print, .copy]) == true)
        #expect(read.security?.permissions.contains(.modify) == false)
        #expect(try PDFFile(data: protected, password: "owner").security?.allowsEditing == true)
        #expect(try PDFFile(data: protected, password: "nonsense").isEncrypted)

        let document = try #require(PDFDocument(data: protected))
        #expect(document.isLocked == !user.isEmpty)
        if document.isLocked { #expect(document.unlock(withPassword: user)) }
        #expect(document.string?.contains("Secret words") == true)
        #expect(document.allowsPrinting && document.allowsCopying)
    }
}
