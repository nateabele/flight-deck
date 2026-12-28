import Foundation

// Swift's Foundation for Linux has no CoreFoundation types to ask. The shared files ask one thing of them:
// whether a number read from JSON was `true` or `false`, which `NSNumber` alone reads as 1 or 0.
public typealias CFTypeRef = AnyObject
public typealias CFTypeID = UInt
public func CFBooleanGetTypeID() -> CFTypeID { 21 }
public func CFGetTypeID(_ value: AnyObject) -> CFTypeID {
    // A `Bool`'s number is one of two shared objects; every other 0 or 1 is another object.
    guard let number = value as? NSNumber else { return 0 }
    return number === NSNumber(value: true) || number === NSNumber(value: false) ? CFBooleanGetTypeID() : 22
}
