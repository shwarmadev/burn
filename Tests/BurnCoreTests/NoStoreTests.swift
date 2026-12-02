// The credit call's session keeps nothing on disk: URLSession.shared would cache the request, Bearer token included.
import Foundation
import Testing

@testable import BurnCore

@Suite struct NoStoreTests {
    @Test func `the credit session has no cache, cookies or credential store`() {
        let c = noStoreSession.configuration
        #expect(c.urlCache == nil)
        #expect(c.httpCookieStorage == nil)
        #expect(c.urlCredentialStorage == nil)
        #expect(!c.httpShouldSetCookies)
        #expect(c.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
    }
}
