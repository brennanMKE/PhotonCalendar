import ProviderHTTP
import Testing

@testable import CalDAV

@Suite(.timeLimit(.minutes(1))) struct XMLTests {
    private func read(_ text: String) throws(XMLElement.Problem) -> XMLElement { try XMLElement(Array(text.utf8)) }
    private func problem(_ text: String) -> XMLElement.Problem? { do { _ = try read(text); return nil } catch { return error } }

    @Test func elements() throws {
        let root = try read("""
            \u{FEFF}<?xml version="1.0"?><!-- <x> --> <a xmlns="DAV:" xmlns:c='urn:ietf:params:xml:ns:caldav' b="1&gt;2">
            <c:d  name = "é">x &amp; <![CDATA[<y>&amp;]]>&#13;&#x1F600;</c:d ><e/><f xmlns=""/></a >
            """)
        #expect(root.is("a") && root.children.map(\.name) == ["d", "e", "f"] && root.trimmed == "")
        let first = try #require(root.first("d", .calDAV))
        #expect(first.text == "x & <y>&amp;\r😀" && first.nameAttribute == "é" && root.first("d") == nil)
        #expect(root.children[2].namespace == "" && root.all("e").count == 1)
        #expect(try read("<a>" + XMLElement.escaped("<&>\"") + "</a>").text == "<&>\"")
    }

    @Test func brokenDocuments() {
        for text in [
            "", "a", "<a>", "<a></b>", "</a>", "<a/><b/>", "<a/>x", "<a", "<a b>", "<a b=1/>", "<a b=\"1/>", "<a b=\"<\"/>", "<x:a/>", "<a:b:c xmlns:a=\"1\"/>", "< a/>", "<a>&nbsp;</a>", "<a>&#0;</a>",
            "<a>&#xD800;</a>", "<a>&#+1;</a>", "<a>&;</a>", "<a>&amp</a>", "<a><![CDATA[x</a>", "<!-- x", "<a b=\"1\"c=\"2\"/>",
            // Nothing is ever loaded or repeated because of a document type.
            "<!DOCTYPE a [<!ENTITY x \"y\">]><a>&x;</a>", "<!DOCTYPE a SYSTEM \"https://example.com/x\"><a/>",
        ] { #expect(problem(text) == .malformed, "\(text)") }
        #expect(problem(String(repeating: "<a>", count: 100)) == .tooLarge)
        #expect(problem("<a>" + String(repeating: "<b/>", count: 300_001) + "</a>") == .tooLarge)
        #expect(throws: XMLElement.Problem.malformed) { try XMLElement([0x3C, 0x61, 0x3E, 0xFF, 0x3C, 0x2F, 0x61, 0x3E]) }
    }

    @Test func paths() throws {
        let path = try #require(DAVPath("/a%40b/c%2ed/"))
        #expect(path.parts == ["a@b", "c.d"] && path.isFolder && path.target == "/a%40b/c.d/" && DAVPath("/a@b/c.d/") == path && DAVPath("/")?.target == "/")
        #expect(path.file("x y.ics")?.target == "/a%40b/c.d/x%20y.ics" && DAVPath("/a%40b/c.d/x%20y.ics").flatMap(path.name) == "x y.ics")
        #expect(path.file("..") == nil && path.file("a/b") == nil && path.file("") == nil)
        for wrong in ["", "a", "//a", "/a//b", "/../a", "/a/%2e%2e/b", "/a/.", "/a%2Fb", "/a%0Ab", "/a%", "/a%zz", "/a?b", "/a#b", "/%FF"] { #expect(DAVPath(wrong) == nil, "\(wrong)") }
    }

    /// The login goes only to the server that the owner named.
    @Test func hosts() throws {
        let server = try #require(CalDAVServer("https://DAV.example.com/dav/"))
        #expect(server.host.name == "dav.example.com" && server.host.port == 443 && server.path.target == "/dav/")
        #expect(server.place("/x")?.host == server.host && server.place("https://dav.example.com:443/x")?.path.target == "/x")
        for other in ["https://example.com/x", "https://evil.dav.example.com/", "http://dav.example.com/x", "//evil.example.com/x", "https://dav.example.com:8443/x", "https://dav.example.com@evil.example.com/", "x"] {
            #expect(server.place(other) == nil, "\(other)")
        }
        let apple = try #require(CalDAVServer("https://caldav.icloud.com"))
        #expect(apple.place("https://p42-caldav.icloud.com:443/1/calendars/")?.host.name == "p42-caldav.icloud.com" && apple.path.target == "/")
        for other in ["https://p-caldav.icloud.com/", "https://px-caldav.icloud.com/", "https://p42-caldav.icloud.com.example.com/", "https://p42-caldav.icloud.com:444/", "https://www.icloud.com/"] {
            #expect(apple.place(other) == nil, "\(other)")
        }
        #expect(CalDAVServer("https://p42-caldav.icloud.com/")?.place("https://caldav.icloud.com/") == nil)
        #expect(CalDAVServer("https://dav.example.com:8443")?.host.port == 8443)
        for wrong in ["http://dav.example.com/", "https://", "https://localhost/", "https://a:b@dav.example.com/", "https://dav.example.com:0/", "https://dav.example.com:x/", "https://dav.example.com/?a", "https://dav..com/", "dav.example.com"] {
            #expect(CalDAVServer(wrong) == nil, "\(wrong)")
        }
    }
}
