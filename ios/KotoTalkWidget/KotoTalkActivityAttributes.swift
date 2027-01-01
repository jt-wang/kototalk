import ActivityKit
import Foundation

public struct KotoTalkActivityAttributes: ActivityAttributes {
  public struct ContentState: Codable, Hashable {
    public var modeTitle: String
    public var originalLine: String
    public var translatedLine: String
    public var statusText: String

    public init(
      modeTitle: String,
      originalLine: String,
      translatedLine: String,
      statusText: String
    ) {
      self.modeTitle = modeTitle
      self.originalLine = originalLine
      self.translatedLine = translatedLine
      self.statusText = statusText
    }
  }

  public var startedAt: Date

  public init(startedAt: Date) {
    self.startedAt = startedAt
  }
}
