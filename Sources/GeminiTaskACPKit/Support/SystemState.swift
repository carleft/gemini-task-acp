import CoreGraphics
import Foundation

func isScreenLocked() -> Bool {
    guard let raw = CGSessionCopyCurrentDictionary() else { return false }
    let dict = raw as NSDictionary
    if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
    if let locked = dict["CGSSessionScreenIsLocked"] as? NSNumber { return locked.boolValue }
    return false
}

func isDisplayAsleep() -> Bool {
    CGDisplayIsAsleep(CGMainDisplayID()) != 0
}
