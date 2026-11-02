import AppKit
import WebKit
import Foundation
import ObjectiveC

// Shared by the standalone WebKit harness (scripts/test-canvas-webkit.sh) and the XCTest UI gates, like CanvasDeliveryChecks.

/// Observes every navigation-policy callback of the production delegates at the Objective-C level, without touching them.
///
/// Why this exists: on the Xcode 26 SDKs the closure type of `decidePolicyFor` changed, and a method spelled for the old type can
/// stop matching the requirement, so WebKit never calls it. For a confinement policy that is silent: nothing is blocked and nothing
/// fails. A CSP or a content rule list can mask it, because they block the load afterwards. So this wraps the implementation each
/// class really exposes, records (class, selector, URL, decision) when WebKit calls it, and can force `.allow` to a control run to
/// show the delegate, not the CSP, was the barrier.
@MainActor enum DelegateProbe {
    /// `javaScript` is what the delegate left `preferences.allowsContentJavaScript` at, for the one spelling that carries preferences.
    struct Hit { let cls: String; let selector: String; let url: String; let decision: String; var javaScript: Bool? = nil }
    static let action = "webView:decidePolicyForNavigationAction:decisionHandler:"
    static let actionPrefs = "webView:decidePolicyForNavigationAction:preferences:decisionHandler:"
    static let response = "webView:decidePolicyForNavigationResponse:decisionHandler:"
    static let failed = "webView:didFailProvisionalNavigation:withError:"
    static var hits: [Hit] = []
    /// Every hit of earlier phases of a run (`reset` moves `hits` here), so a summary can count the whole run.
    static var archive: [Hit] = []
    /// Errors WebKit reported for a provisional navigation, by URL: what the network layer said about a load that was allowed.
    static var failures: [(url: String, domain: String, code: Int)] = []
    /// While true, every navigation-action decision made by a probed delegate is passed on to WebKit as `.allow`, after being recorded.
    static var forceAllow = false
    private static var wrapped = Set<String>()
    /// Methods each probed class itself exposes to Objective-C, per selector: the answer to "is the requirement matched".
    static var exposed: [String: [String]] = [:]

    static func reset() { archive += hits; hits.removeAll(); failures.removeAll() }
    static func count(_ cls: String, _ selector: String, url: String? = nil, decision: String? = nil) -> Int {
        hits.filter { $0.cls.contains(cls) && $0.selector == selector && (url == nil || $0.url.contains(url!)) && (decision == nil || $0.decision == decision) }.count
    }
    private static func own(_ cls: AnyClass) -> [String] {
        var n: UInt32 = 0; guard let list = class_copyMethodList(cls, &n) else { return [] }
        defer { free(list) }
        return (0..<Int(n)).map { NSStringFromSelector(method_getName(list[$0])) }
    }
    /// Wraps the policy and failure methods `cls` defines itself. Idempotent.
    static func install(on cls: AnyClass) {
        let name = NSStringFromClass(cls)
        guard !wrapped.contains(name) else { return }
        wrapped.insert(name)
        let methods = own(cls)
        exposed[name] = methods.filter { [action, actionPrefs, response].contains($0) }
        let short = name.split(separator: ".").last.map(String.init) ?? name

        if let m = class_getInstanceMethod(cls, NSSelectorFromString(action)), methods.contains(action) {
            typealias Original = @convention(c) (AnyObject, Selector, WKWebView, WKNavigationAction, @escaping @convention(block) (WKNavigationActionPolicy) -> Void) -> Void
            let original = unsafeBitCast(method_getImplementation(m), to: Original.self)
            let block: @convention(block) (AnyObject, WKWebView, WKNavigationAction, @escaping @convention(block) (WKNavigationActionPolicy) -> Void) -> Void = { me, view, act, handler in
                let url = act.request.url?.absoluteString ?? "nil"
                original(me, NSSelectorFromString(action), view, act) { policy in
                    hits.append(Hit(cls: short, selector: action, url: url, decision: policy == .allow ? "allow" : "cancel"))
                    handler(forceAllow ? .allow : policy)
                }
            }
            method_setImplementation(m, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
        }
        if let m = class_getInstanceMethod(cls, NSSelectorFromString(actionPrefs)), methods.contains(actionPrefs) {
            typealias Original = @convention(c) (AnyObject, Selector, WKWebView, WKNavigationAction, WKWebpagePreferences, @escaping @convention(block) (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) -> Void
            let original = unsafeBitCast(method_getImplementation(m), to: Original.self)
            let block: @convention(block) (AnyObject, WKWebView, WKNavigationAction, WKWebpagePreferences, @escaping @convention(block) (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) -> Void = { me, view, act, prefs, handler in
                let url = act.request.url?.absoluteString ?? "nil"
                original(me, NSSelectorFromString(actionPrefs), view, act, prefs) { policy, preferences in
                    hits.append(Hit(cls: short, selector: actionPrefs, url: url, decision: policy == .allow ? "allow" : "cancel", javaScript: preferences.allowsContentJavaScript))
                    handler(forceAllow ? .allow : policy, preferences)
                }
            }
            method_setImplementation(m, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
        }
        if let m = class_getInstanceMethod(cls, NSSelectorFromString(response)), methods.contains(response) {
            typealias Original = @convention(c) (AnyObject, Selector, WKWebView, WKNavigationResponse, @escaping @convention(block) (WKNavigationResponsePolicy) -> Void) -> Void
            let original = unsafeBitCast(method_getImplementation(m), to: Original.self)
            let block: @convention(block) (AnyObject, WKWebView, WKNavigationResponse, @escaping @convention(block) (WKNavigationResponsePolicy) -> Void) -> Void = { me, view, res, handler in
                let url = res.response.url?.absoluteString ?? "nil"
                original(me, NSSelectorFromString(response), view, res) { policy in
                    hits.append(Hit(cls: short, selector: response, url: url, decision: policy == .allow ? "allow" : "cancel"))
                    handler(policy)
                }
            }
            method_setImplementation(m, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
        }
        if let m = class_getInstanceMethod(cls, NSSelectorFromString(failed)), methods.contains(failed) {
            typealias Original = @convention(c) (AnyObject, Selector, WKWebView, WKNavigation, NSError) -> Void
            let original = unsafeBitCast(method_getImplementation(m), to: Original.self)
            let block: @convention(block) (AnyObject, WKWebView, WKNavigation, NSError) -> Void = { me, view, nav, error in
                let url = (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String) ?? view.url?.absoluteString ?? "nil"
                failures.append((url, error.domain, error.code))
                original(me, NSSelectorFromString(failed), view, nav, error)
            }
            method_setImplementation(m, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
        }
    }
    /// Probes the class of every object assigned as a `WKWebView`'s navigation delegate from now on, so a private nested delegate the
    /// harness cannot name (the snapshotter's loader) is covered, without enumerating the Objective-C class list (which holds classes
    /// that must never be messaged or cast).
    static func watchNavigationDelegates() {
        let sel = #selector(setter: WKWebView.navigationDelegate)
        guard let method = class_getInstanceMethod(WKWebView.self, sel) else { return }
        typealias Original = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let block: @convention(block) (AnyObject, AnyObject?) -> Void = { view, delegate in
            if let delegate, let cls = object_getClass(delegate) { MainActor.assumeIsolated { install(on: cls) } }
            original(view, sel, delegate)
        }
        method_setImplementation(method, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
    }
}

