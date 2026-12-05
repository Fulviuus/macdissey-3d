import Foundation
import OdysseyConversion

enum StereoURLCommand: Equatable {
  case start(StereoInputFormat?)
  case stop

  init?(_ url: URL) {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "macdissey",
      parts.user == nil, parts.password == nil, parts.port == nil,
      parts.path.isEmpty, parts.fragment == nil
    else { return nil }
    switch (parts.host?.lowercased(), parts.percentEncodedQuery) {
    case ("start", nil): self = .start(nil)
    case ("start", "input=sbs-half"): self = .start(.halfSBS)
    case ("start", "input=sbs-full"): self = .start(.fullSBS)
    case ("stop", nil): self = .stop
    default: return nil
    }
  }
}
