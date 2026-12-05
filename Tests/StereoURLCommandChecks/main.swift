import Foundation
import OdysseyConversion

@main
enum StereoURLCommandChecks {
  static func main() {
    for (url, command) in [
      ("macdissey://start", StereoURLCommand.start(nil)),
      ("macdissey://start?input=sbs-half", .start(.halfSBS)),
      ("macdissey://start?input=sbs-full", .start(.fullSBS)),
      ("macdissey://stop", .stop),
    ] {
      precondition(StereoURLCommand(URL(string: url)!) == command, url)
    }
    for url in [
      "https://start", "macdissey:start", "macdissey://pause", "macdissey://start?input=sbs",
      "macdissey://start?input=sbs-half&input=sbs-full", "macdissey://start?unexpected=1",
      "macdissey://start?input=sbs-half&extra=1", "macdissey://stop?input=sbs-half",
      "macdissey://start/extra", "macdissey://stop#extra", "macdissey://user@start",
      "macdissey://start:123", "macdissey://other/start",
    ] {
      precondition(StereoURLCommand(URL(string: url)!) == nil, url)
    }
    print("PASS 3D URL commands: supported commands accepted and malformed URLs rejected")
  }
}
