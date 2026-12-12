import Native
import Swifty

public func pluginAnswer() -> Int { Int(native_answer()) + swiftyAnswer() }
