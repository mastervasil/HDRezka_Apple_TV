import Foundation

// From the project root on macOS, run the following commands.
// mkdir -p build
// xcrun swiftc -enable-bare-slash-regex HDrezkaTV/Models/Models.swift HDrezkaTV/Parsing/StreamDecoder.swift Tests/StreamDecoderTests.swift -o build/test-stream-decoder
// build/test-stream-decoder
@main
enum StreamDecoderTests {
    static func main() {
        let path = "https://a.example/dir.mp4/a%2Fb%20c.mp4"
        let query = "?sig=A%2FB%2B%3D&part=1&part=2#start"
        let wrapped = path + ":hls:manifest.m3u8" + query
        let direct = path + query
        let backup = "https://b.example/v.mp4?sig=b+c"
        let input = "[1080p]\(wrapped) or \(direct) or \(backup)"
        let qualities = StreamDecoder.qualities(from: input, format: .mp4)
        precondition(qualities.count == 1)
        precondition(qualities[0].url.absoluteString == direct)
        precondition(qualities[0].fallbackURL?.absoluteString == backup)

        for original in [direct, "https://a.example/main.m3u8?name=video.mp4&x=1",
                         "https://a.example/v.mp4/index.m3u8", "https://a.example/v.mp4.bak"] {
            precondition(StreamDecoder.qualities(from: "[720p]" + original, format: .mp4).first?.url.absoluteString == original)
        }
        let plain = StreamDecoder.qualities(from: "[360p]https://a.example/v.mp4:hls:manifest.m3u8", format: .mp4)
        precondition(plain.first?.url.absoluteString == "https://a.example/v.mp4")

        let payload = "[1080p Ultra]https://cdn.invalid/path%20here/a.mp4:hls:manifest.m3u8?test=ab%2Fcd&b=1 or https://two.invalid/b.mp4"
        let hls = StreamDecoder.qualities(from: payload, format: .hls)[0]
        precondition(hls.sources.count == 4)
        precondition(hls.sources[0].absoluteString == "https://cdn.invalid/path%20here/a.mp4:hls:manifest.m3u8?test=ab%2Fcd&b=1")
        precondition(hls.sources[1].absoluteString == "https://two.invalid/b.mp4:hls:manifest.m3u8")
        let mp4 = StreamDecoder.qualities(from: payload, format: .mp4)[0]
        precondition(mp4.url.absoluteString == "https://cdn.invalid/path%20here/a.mp4?test=ab%2Fcd&b=1")
        precondition(Array(hls.sources.suffix(2)) == mp4.sources)
        precondition(StreamDecoder.qualities(from: "[720p]https://a.invalid/live.m3u8", format: .hls)[0].sources.count == 1)
        precondition(StreamDecoder.qualities(from: "[720p]null or http://untrusted.invalid/a.mp4 or file:///tmp/a.mp4", format: .hls).isEmpty)
        precondition(StreamFormat.defaultFormat == .hls)
        print("StreamDecoder tests passed")
    }
}
