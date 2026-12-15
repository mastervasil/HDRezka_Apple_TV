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
        let qualities = StreamDecoder.qualities(from: input)
        precondition(qualities.count == 1)
        precondition(qualities[0].url.absoluteString == direct)
        precondition(qualities[0].fallbackURL?.absoluteString == backup)

        for original in [direct, "https://a.example/main.m3u8?name=video.mp4&x=1",
                         "https://a.example/v.mp4/index.m3u8", "https://a.example/v.mp4.bak"] {
            precondition(StreamDecoder.qualities(from: "[720p]" + original).first?.url.absoluteString == original)
        }
        let plain = StreamDecoder.qualities(from: "[360p]https://a.example/v.mp4:hls:manifest.m3u8")
        precondition(plain.first?.url.absoluteString == "https://a.example/v.mp4")
        print("StreamDecoder tests passed")
    }
}
