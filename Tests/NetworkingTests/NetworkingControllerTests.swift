import XCTest
@testable import Networking

final class NetworkingControllerTests: XCTestCase {
    
    var testEndpoint = TestEndpoint(
        baseURL: URL(string: "https://someMadeUpUrl.co.il")!,
        path: "",
        method: .get,
        task: .none,
        headers: [:],
        keyEncodingStrategy: .convertToSnakeCase,
        dateEncodingStrategy: .iso8601,
        dateDecodingStrategy: .iso8601,
        sampleData: sampleData(fileName: "SampleResponse")
    )
    
    var testInterceptor = TestInterceptor(
        authenticationState: .notReachable,
        authenticate: { false },
        intercept: { _ in }
    )
    
    private func makeEphemeralSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }
    
    fileprivate static func sampleData(fileName: String) -> Data {
        if let filePath = Bundle.module.path(forResource: fileName, ofType: "json") {
            do {
                let stringFromFile = try String(contentsOfFile: filePath)
                return stringFromFile.data(using: .utf8)!
            } catch (let error) {
                fatalError(error.localizedDescription)
            }
        } else {
            fatalError("Sample Json file named \(fileName) not found")
        }
    }

    func testInterceptor() async {
        var controller = NetworkingController<TestEndpoint, TestError>(
            environment: .live,
            interceptor: testInterceptor
        )
        
        var result: Result<TestResponse, TestError>
        
        // Connection error
        result = await controller.request(testEndpoint)
        XCTAssertEqual(result, .failure(.connectionError))
        
        // Authentication error
        testInterceptor.authenticationState = .notLoggedIn
        controller = .init(environment: .live, interceptor: testInterceptor)
        
        result = await controller.request(testEndpoint)
        XCTAssertEqual(result, .failure(.authenticationError))

        // Reachable
        testInterceptor.authenticationState = .reachable
        controller = .init(environment: .live, interceptor: testInterceptor)
        
        result = await controller.request(testEndpoint)
        XCTAssertEqual(result, .failure(.connectionError))
    }
    
    func testRequest() async {
        let controller = NetworkingController<TestEndpoint, TestError>(
            environment: .test,
            interceptor: testInterceptor
        )
        
        var result: Result<TestResponse, TestError>
        
        // Success result
        result = await controller.request(testEndpoint)
        let date = ISO8601DateFormatter().date(from: "1995-05-15T09:40:48Z")
        let expectedResponse = TestResponse(id: 5, name: "Telem Tobi", birthdate: date)
        XCTAssertEqual(result, .success(expectedResponse))
        
        // Decoding error
        testEndpoint.sampleData = Self.sampleData(fileName: "SampleBadResponse")
        
        result = await controller.request(testEndpoint)
        
        guard case let .failure(error) = result else {
            XCTFail("Expected an error but got success")
            return
        }
        
        XCTAssert(error.description.contains("decodingError"))
    }
    
    func testRetryEventuallySucceeds() async {
        let dateString = "1995-05-15T09:40:48Z"
        let responseData = """
        {
            "id": 5,
            "name": "Telem Tobi",
            "birthdate": "\(dateString)"
        }
        """.data(using: .utf8)!
        
        MockURLProtocol.requestHandlers = [
            { throw URLError(.timedOut) },
            {
                let response = HTTPURLResponse(
                    url: URL(string: "https://someMadeUpUrl.co.il")!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, responseData)
            }
        ]
        MockURLProtocol.requestCount = 0
        
        var endpoint = testEndpoint
        endpoint.retryCount = 1
        
        let controller = NetworkingController<TestEndpoint, TestError>(
            urlSession: makeEphemeralSession(),
            environment: .live,
            interceptor: TestInterceptor(
                authenticationState: .reachable,
                authenticate: { true },
                intercept: { _ in }
            )
        )
        
        let result: Result<TestResponse, TestError> = await controller.request(endpoint)
        
        guard case let .success(response) = result else {
            XCTFail("Expected success after retry, got \(result)")
            return
        }
        
        XCTAssertEqual(response.id, 5)
        XCTAssertEqual(response.name, "Telem Tobi")
        XCTAssertEqual(response.birthdate, ISO8601DateFormatter().date(from: dateString))
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
    }
    
    func testRetryStopsAfterExhaustingAttempts() async {
        MockURLProtocol.requestHandlers = Array(repeating: { throw URLError(.cannotConnectToHost) }, count: 3)
        MockURLProtocol.requestCount = 0
        
        var endpoint = testEndpoint
        endpoint.retryCount = 2
        
        let controller = NetworkingController<TestEndpoint, TestError>(
            urlSession: makeEphemeralSession(),
            environment: .live,
            interceptor: TestInterceptor(
                authenticationState: .reachable,
                authenticate: { true },
                intercept: { _ in }
            )
        )
        
        let result: Result<TestResponse, TestError> = await controller.request(endpoint)
        
        guard case let .failure(error) = result else {
            XCTFail("Expected failure after exhausting retries, got \(result)")
            return
        }
        
        if case .unknownError = error.type {
            // expected
        } else {
            XCTFail("Expected unknownError, got \(error.type)")
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 3)
    }
    
    func testUnauthorizedIsRetriedOnceAfterRefreshingAuthentication() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, successResponse]
        MockURLProtocol.requestCount = 0
        let authentications = Counter()
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: authentications,
            refreshAuthentication: { true }
        ).request(testEndpoint)
        
        guard case .success = result else {
            XCTFail("Expected success after refreshing authentication, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
        XCTAssertEqual(authentications.value, 2)
    }
    
    func testUnauthorizedIsThrownWhenAuthenticationIsNotRefreshed() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, successResponse]
        MockURLProtocol.requestCount = 0
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: { false }
        ).request(testEndpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the 401 to be thrown, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
    }
    
    func testUnauthorizedRetryHappensOnlyOnce() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, unauthorizedResponse, successResponse]
        MockURLProtocol.requestCount = 0
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: { true }
        ).request(testEndpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the second 401 to be thrown, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
    }
    
    func testOtherFailuresDoNotRefreshAuthentication() async {
        MockURLProtocol.requestHandlers = [{ try self.response(status: 500) }, successResponse]
        MockURLProtocol.requestCount = 0
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: { true }
        ).request(testEndpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the 500 to be thrown, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
    }
    
    func testDefaultInterceptorDoesNotRefreshAuthentication() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, successResponse]
        MockURLProtocol.requestCount = 0
        
        struct DefaultInterceptor: Interceptor {}
        
        let controller = NetworkingController<TestEndpoint, TestError>(
            urlSession: makeEphemeralSession(),
            environment: .live,
            interceptor: DefaultInterceptor()
        )
        
        let result: Result<TestResponse, TestError> = await controller.request(testEndpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the 401 to be thrown, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
    }
    
    func testUnauthorizedRefreshesAuthenticationBeforeRetrying() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, successResponse]
        MockURLProtocol.requestCount = 0
        let refreshes = Counter()
        
        var endpoint = testEndpoint
        endpoint.retryCount = 2
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: {
                refreshes.increment()
                return true
            }
        ).request(endpoint)
        
        guard case .success = result else {
            XCTFail("Expected success after refreshing authentication, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
        XCTAssertEqual(refreshes.value, 1)
    }
    
    func testFailedRefreshIsNotAskedAgainOnRetry() async {
        MockURLProtocol.requestHandlers = Array(repeating: unauthorizedResponse, count: 3)
        MockURLProtocol.requestCount = 0
        let refreshes = Counter()
        
        var endpoint = testEndpoint
        endpoint.retryCount = 2
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: {
                refreshes.increment()
                return false
            }
        ).request(endpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the 401 to be thrown after exhausting retries, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 3)
        XCTAssertEqual(refreshes.value, 1)
    }
    
    func testSuccessfulRefreshIsNotAskedAgainAfterServerError() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, { try self.response(status: 500) }, unauthorizedResponse, successResponse]
        MockURLProtocol.requestCount = 0
        let refreshes = Counter()
        
        var endpoint = testEndpoint
        endpoint.retryCount = 2
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: {
                refreshes.increment()
                return true
            }
        ).request(endpoint)
        
        guard case .success = result else {
            XCTFail("Expected success on the last retry, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 4)
        XCTAssertEqual(refreshes.value, 1)
    }
    
    func testFailedRefreshIsNotAskedAgainAfterServerError() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, { try self.response(status: 500) }, unauthorizedResponse]
        MockURLProtocol.requestCount = 0
        let refreshes = Counter()
        
        var endpoint = testEndpoint
        endpoint.retryCount = 2
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: {
                refreshes.increment()
                return false
            }
        ).request(endpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the 401 to be thrown after exhausting retries, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 3)
        XCTAssertEqual(refreshes.value, 1)
    }
    
    func testUnauthorizedResendKeepsRetryCount() async {
        MockURLProtocol.requestHandlers = Array(repeating: unauthorizedResponse, count: 4)
        MockURLProtocol.requestCount = 0
        let refreshes = Counter()
        
        var endpoint = testEndpoint
        endpoint.retryCount = 2
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: {
                refreshes.increment()
                return true
            }
        ).request(endpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the 401 to be thrown after exhausting retries, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 4)
        XCTAssertEqual(refreshes.value, 1)
    }
    
    func testRequestMadeWhileRefreshingIsNotRefreshedAgain() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, unauthorizedResponse, successResponse]
        MockURLProtocol.requestCount = 0
        
        final class TokenEndpointInterceptor: Interceptor, @unchecked Sendable {
            let tokenEndpoint: TestEndpoint
            let authentications = Counter()
            let refreshes = Counter()
            var controller: NetworkingController<TestEndpoint, TestError>?
            
            init(tokenEndpoint: TestEndpoint) {
                self.tokenEndpoint = tokenEndpoint
            }
            
            func authenticate() async throws -> Bool {
                authentications.increment()
                return true
            }
            
            func refreshAuthentication(after error: DecodableError) async -> Bool {
                refreshes.increment()
                guard let controller else { return false }
                
                let result: Result<TestResponse, TestError> = await controller.request(tokenEndpoint)
                return (try? result.get()) != nil
            }
        }
        
        let interceptor = TokenEndpointInterceptor(tokenEndpoint: testEndpoint)
        let controller = NetworkingController<TestEndpoint, TestError>(
            urlSession: makeEphemeralSession(),
            environment: .live,
            interceptor: interceptor
        )
        interceptor.controller = controller
        
        let result: Result<TestResponse, TestError> = await controller.request(testEndpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the 401 to be thrown, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
        XCTAssertEqual(interceptor.refreshes.value, 1)
        XCTAssertEqual(interceptor.authentications.value, 2)
    }
    
    func testConcurrentUnauthorizedRequestsShareOneRefresh() async {
        let refreshes = Counter()
        let refreshedTokens = Counter()
        let tokenAwareResponse: () throws -> (HTTPURLResponse, Data) = {
            refreshedTokens.value > .zero ? try self.successResponse() : try self.unauthorizedResponse()
        }
        MockURLProtocol.requestHandlers = Array(repeating: tokenAwareResponse, count: 4)
        MockURLProtocol.requestCount = 0
        
        final class SlowRefreshInterceptor: Interceptor {
            let refreshes: Counter
            let refreshedTokens: Counter
            
            init(refreshes: Counter, refreshedTokens: Counter) {
                self.refreshes = refreshes
                self.refreshedTokens = refreshedTokens
            }
            
            func refreshAuthentication(after error: DecodableError) async -> Bool {
                refreshes.increment()
                try? await Task.sleep(nanoseconds: 200_000_000)
                refreshedTokens.increment()
                return true
            }
        }
        
        let urlSession = makeEphemeralSession()
        let authenticationCoordinator = AuthenticationCoordinator()
        let users = NetworkingController<TestEndpoint, TestError>(
            urlSession: urlSession,
            environment: .live,
            interceptor: SlowRefreshInterceptor(refreshes: refreshes, refreshedTokens: refreshedTokens),
            authenticationCoordinator: authenticationCoordinator
        )
        let posts = NetworkingController<TestEndpoint, TestError>(
            urlSession: urlSession,
            environment: .live,
            interceptor: SlowRefreshInterceptor(refreshes: refreshes, refreshedTokens: refreshedTokens),
            authenticationCoordinator: authenticationCoordinator
        )
        let endpoint = testEndpoint
        
        async let usersResult: Result<TestResponse, TestError> = users.request(endpoint)
        async let postsResult: Result<TestResponse, TestError> = posts.request(endpoint)
        let results = await [usersResult, postsResult]
        
        for result in results {
            guard case .success = result else {
                XCTFail("Expected success after the shared refresh, got \(result)")
                return
            }
        }
        
        XCTAssertEqual(refreshes.value, 1)
    }
    
    func testUnauthorizedFromEndpointNotAllowingRefreshIsThrown() async {
        MockURLProtocol.requestHandlers = [unauthorizedResponse, successResponse]
        MockURLProtocol.requestCount = 0
        let refreshes = Counter()
        
        var endpoint = testEndpoint
        endpoint.allowsAuthenticationRefresh = false
        
        let result: Result<TestResponse, TestError> = await authenticatedController(
            authentications: Counter(),
            refreshAuthentication: {
                refreshes.increment()
                return true
            }
        ).request(endpoint)
        
        guard case .failure = result else {
            XCTFail("Expected the 401 to be thrown, got \(result)")
            return
        }
        
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
        XCTAssertEqual(refreshes.value, 0)
    }
    
    private var unauthorizedResponse: () throws -> (HTTPURLResponse, Data) {
        { try self.response(status: 401) }
    }
    
    private var successResponse: () throws -> (HTTPURLResponse, Data) {
        { try self.response(status: 200, data: Self.sampleData(fileName: "SampleResponse")) }
    }
    
    private func response(status: Int, data: Data = Data()) throws -> (HTTPURLResponse, Data) {
        let url = try XCTUnwrap(URL(string: "https://someMadeUpUrl.co.il"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (response, data)
    }
    
    private func authenticatedController(
        authentications: Counter,
        refreshAuthentication: @escaping @Sendable () -> Bool
    ) -> NetworkingController<TestEndpoint, TestError> {
        NetworkingController(
            urlSession: makeEphemeralSession(),
            environment: .live,
            interceptor: TestInterceptor(
                authenticationState: .reachable,
                authenticate: {
                    authentications.increment()
                    return true
                },
                intercept: { _ in },
                refreshAuthentication: refreshAuthentication
            )
        )
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    
    var value: Int { lock.withLock { count } }
    
    func increment() { lock.withLock { count += 1 } }
}
