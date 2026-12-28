import Foundation

/// What the shared files use of Combine: a published property that a window would redraw for. A server
/// has no window, so a change is only told to those who ask for it with `sink`.
public protocol ObservableObject: AnyObject {}

@propertyWrapper
public struct Published<Value> {
    public var wrappedValue: Value
    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
    public init(initialValue: Value) { wrappedValue = initialValue }
}
