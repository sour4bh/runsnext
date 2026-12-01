import XCTest
@testable import RunsnextClient

final class BuildRequestTests: XCTestCase {
    func testApprovalSendsTheJobApprovalIdentifierAndRetainsItsRequestIdentity() async throws {
        let request = WorkflowActionRequest(buildID: "build-1", action: .approve("approval-job-2"))
        let client = makeClient { outgoing in
            XCTAssertEqual(outgoing.value(forHTTPHeaderField: "Idempotency-Key"), request.id)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.body(of: outgoing)) as? [String: String])
            XCTAssertEqual(body, ["action": "approve", "approvalRequestId": "approval-job-2"])
            return (202, Data(#"{"id":"saved-request","status":"succeeded"}"#.utf8))
        }
        _ = try await client.restore()
        let response: ActionResponse = try await client.mutate("/v1/builds/\(request.buildID)/actions", body: request.body, idempotencyKey: request.id)
        XCTAssertNoThrow(try response.requireSuccess())
    }

    private func makeClient(handler: @escaping (URLRequest) throws -> (Int, Data)) -> APIClient {
        MockURLProtocol.lock.lock()
        MockURLProtocol.handler = handler
        MockURLProtocol.lock.unlock()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://api.example.com"), session: URLSession(configuration: configuration),
                               vault: InMemorySessionVault(.init(accessToken: "access", refreshToken: "refresh")))
    }

    private static func body(of request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw try XCTUnwrap(stream.streamError) }
            if count == 0 { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        return body
    }

    func testUnconfirmedOrRejectedProviderResultsRemainErrorsForTheCaller() {
        XCTAssertThrowsError(try ActionResponse(id: "request", status: "uncertain").requireSuccess()) {
            XCTAssertEqual(($0 as? APIError)?.code, "action_uncertain")
        }
        XCTAssertThrowsError(try ActionResponse(id: "request", status: "failed").requireSuccess()) {
            XCTAssertEqual(($0 as? APIError)?.code, "action_failed")
        }
        XCTAssertNoThrow(try ActionResponse(id: "request", status: "succeeded").requireSuccess())
    }

    func testARejectionShowsTheProviderReasonWhenTheServerSendsOne() throws {
        let decoded = try JSONDecoder().decode(ActionResponse.self, from: Data(#"{"id":"request","status":"failed","message":"CircleCI rejected this request: Branch not found"}"#.utf8))
        XCTAssertThrowsError(try decoded.requireSuccess()) {
            XCTAssertEqual(($0 as? APIError)?.code, "action_failed")
            XCTAssertEqual(($0 as? APIError)?.message, "CircleCI rejected this request: Branch not found")
        }
        let older = try JSONDecoder().decode(ActionResponse.self, from: Data(#"{"id":"request","status":"failed"}"#.utf8))
        XCTAssertNil(older.message)
        XCTAssertThrowsError(try older.requireSuccess()) {
            XCTAssertEqual(($0 as? APIError)?.message, "The provider rejected this request. Check the project permissions, branch, and environment before trying a new request.")
        }
    }

    func testPipelineRequestOmitsUnspecifiedEnvironmentAndTrimsBranchInput() {
        let request = PipelineRequest(projectID: "project", branch: " feature/native\n", environment: " \n")
        XCTAssertEqual(request.body as? [String: String], ["branch": "feature/native"])
        let scoped = PipelineRequest(projectID: "project", branch: "main", environment: " staging ")
        XCTAssertEqual(scoped.body as? [String: String], ["branch": "main", "environment": "staging"])
    }
}
