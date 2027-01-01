import Darwin
import Foundation

final class TransportWriteTests {
    func runAll() throws {
        testEINTRThenShortWritesComplete()
        testEncodingFailureDoesNotCloseOutput()
        testFirstFrameZeroWriteClosesOutputAndBlocksSubsequent()
        testFirstFramePermanentErrorClosesOutputAndLateHandlerFiresOnce()
        testMidStreamPartialWriteClosesOutputWithoutSplicing()
        testClosedPipeWriteHandlesEPIPEWithoutCrash()
        testReverseRequestDisconnectedBeforeSend()
        testReverseRequestFailureDuringSendSkipsWaitAndOnWritten()
        testReverseRequestDisconnectedAfterSendWakesWaiterAndIgnoresLateReply()
        testReverseRequestOnWrittenRunsOutsideLocksAndAllowsCancel()
        testProtocolDynamicDispatchReturnsWriteResults()
    }

    private func decodeFrame(_ data: Data) -> [String: Any]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private func testEINTRThenShortWritesComplete() {
        let lock = NSLock()
        var captured = Data()
        var callIndex = 0
        var writtenCount = 0
        var closedCount = 0
        var followUpResult: FrameWriteResult?

        weak var transportRef: JsonRpcTransport?
        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, base, count in
                lock.lock()
                let step = callIndex
                callIndex += 1
                lock.unlock()

                if step == 0 || step == 2 {
                    errno = EINTR
                    return -1
                }
                let chunk: Int
                if step == 1 {
                    chunk = min(3, count)
                } else if step == 3 {
                    chunk = min(5, count)
                } else {
                    chunk = count
                }
                let bytes = UnsafeRawBufferPointer(start: base, count: chunk)
                lock.lock()
                captured.append(contentsOf: bytes)
                lock.unlock()
                return chunk
            },
            onOutputClosed: {
                lock.lock()
                closedCount += 1
                lock.unlock()
            }
        )
        transportRef = transport

        let result = transport.send(["method": "session/update", "params": ["text": "hello-world"]], onWritten: {
            lock.lock()
            writtenCount += 1
            lock.unlock()
            // Re-entrancy check: onWritten must execute outside writeLock/stateLock/waitLock.
            XCTAssertFalse(transportRef?.outputClosed ?? true)
            transportRef?.cancelPendingReverseRequests()
            followUpResult = transportRef?.notify(method: "session/update", params: ["seq": 2])
        })

        XCTAssertEqual(result, .complete)
        XCTAssertEqual(followUpResult, .complete)
        XCTAssertEqual(writtenCount, 1)
        XCTAssertEqual(closedCount, 0)
        XCTAssertFalse(transport.outputClosed)

        let lines = captured.split(separator: 0x0A, omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.last?.isEmpty, true, "every frame must end with trailing newline")

        let first = decodeFrame(Data(lines[0]))
        let second = decodeFrame(Data(lines[1]))
        XCTAssertEqual(first?["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(first?["method"] as? String, "session/update")
        XCTAssertEqual((first?["params"] as? [String: Any])?["text"] as? String, "hello-world")
        XCTAssertEqual((second?["params"] as? [String: Any])?["seq"] as? Int, 2)
    }

    private func testEncodingFailureDoesNotCloseOutput() {
        var writerCalls = 0
        var writtenCount = 0
        var closedCount = 0
        var captured = Data()

        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, base, count in
                writerCalls += 1
                captured.append(contentsOf: UnsafeRawBufferPointer(start: base, count: count))
                return count
            },
            onOutputClosed: {
                closedCount += 1
            }
        )

        let badResult = transport.send(["bad": NSObject()], onWritten: {
            writtenCount += 1
        })
        XCTAssertEqual(badResult, .encodingFailed)
        XCTAssertEqual(writtenCount, 0)
        XCTAssertEqual(writerCalls, 0)
        XCTAssertEqual(closedCount, 0)
        XCTAssertFalse(transport.outputClosed)

        let goodResult = transport.notify(method: "ping", params: ["ok": true])
        XCTAssertEqual(goodResult, .complete)
        XCTAssertEqual(writerCalls, 1)
        XCTAssertEqual(captured.last, 0x0A)
        let frame = decodeFrame(Data(captured.dropLast()))
        XCTAssertEqual(frame?["method"] as? String, "ping")
    }

    private func testFirstFrameZeroWriteClosesOutputAndBlocksSubsequent() {
        var writerCalls = 0
        var writtenCount = 0
        var closedCount = 0
        var observedClosedInHandler = false
        var nestedResultInHandler: FrameWriteResult?

        weak var transportRef: JsonRpcTransport?
        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, _, _ in
                writerCalls += 1
                return 0
            },
            onOutputClosed: {
                closedCount += 1
                observedClosedInHandler = transportRef?.outputClosed ?? false
                transportRef?.cancelPendingReverseRequests()
                nestedResultInHandler = transportRef?.notify(method: "nested", params: [:])
            }
        )
        transportRef = transport

        let first = transport.send(["id": 1, "result": ["ok": true]], onWritten: {
            writtenCount += 1
        })
        XCTAssertEqual(first, .notWritten)
        XCTAssertTrue(transport.outputClosed)
        XCTAssertEqual(writtenCount, 0)
        XCTAssertEqual(closedCount, 1)
        XCTAssertTrue(observedClosedInHandler)
        XCTAssertEqual(nestedResultInHandler, .notWritten)
        XCTAssertEqual(writerCalls, 1)

        XCTAssertEqual(transport.respond(id: 2, result: [:]), .notWritten)
        XCTAssertEqual(transport.respondError(id: 3, code: -32603, message: "err"), .notWritten)
        XCTAssertEqual(transport.notify(method: "after", params: [:]), .notWritten)
        XCTAssertEqual(writerCalls, 1, "subsequent frames must not invoke writer after output closes")
        XCTAssertEqual(closedCount, 1)
    }

    private func testFirstFramePermanentErrorClosesOutputAndLateHandlerFiresOnce() {
        var writerCalls = 0
        var lateHandlerCalls = 0
        var observedClosed = false

        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, _, _ in
                writerCalls += 1
                errno = EPIPE
                return -1
            }
        )

        let res = transport.respondError(id: 7, code: -32603, message: "boom", data: ["code": "X"])
        XCTAssertEqual(res, .notWritten)
        XCTAssertTrue(transport.outputClosed)
        XCTAssertEqual(writerCalls, 1)

        transport.setOutputClosedHandler {
            lateHandlerCalls += 1
            observedClosed = transport.outputClosed
            transport.cancelPendingReverseRequests()
        }
        XCTAssertEqual(lateHandlerCalls, 1)
        XCTAssertTrue(observedClosed)

        transport.setOutputClosedHandler {
            lateHandlerCalls += 1
        }
        XCTAssertEqual(lateHandlerCalls, 1, "onOutputClosed must fire at most once")
    }

    private func testMidStreamPartialWriteClosesOutputWithoutSplicing() {
        var captured = Data()
        var writerCalls = 0
        var closedCount = 0
        var frame2Calls = 0

        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, base, count in
                writerCalls += 1
                if writerCalls == 1 {
                    captured.append(contentsOf: UnsafeRawBufferPointer(start: base, count: count))
                    return count
                }
                frame2Calls += 1
                if frame2Calls == 1 {
                    let partial = min(5, count)
                    captured.append(contentsOf: UnsafeRawBufferPointer(start: base, count: partial))
                    return partial
                }
                errno = EPIPE
                return -1
            },
            onOutputClosed: {
                closedCount += 1
            }
        )

        let r1 = transport.notify(method: "first", params: ["n": 1])
        XCTAssertEqual(r1, .complete)
        let afterFrame1Count = captured.count
        XCTAssertEqual(captured.last, 0x0A)

        let r2 = transport.notify(method: "second", params: ["payload": "must-fail-midway"])
        XCTAssertEqual(r2, .partial)
        XCTAssertTrue(transport.outputClosed)
        XCTAssertEqual(closedCount, 1)
        XCTAssertEqual(captured.count, afterFrame1Count + 5)

        let callsAfterPartial = writerCalls
        let r3 = transport.respond(id: 9, result: ["shouldNotWrite": true])
        let r4 = transport.respondError(id: 10, code: -32603, message: "nope")
        XCTAssertEqual(r3, .notWritten)
        XCTAssertEqual(r4, .notWritten)
        XCTAssertEqual(writerCalls, callsAfterPartial, "closed output must never splice follow-up frames")
        XCTAssertEqual(captured.count, afterFrame1Count + 5)
        XCTAssertEqual(closedCount, 1)

        let frame1Data = Data(captured.prefix(afterFrame1Count - 1))
        let frame1 = decodeFrame(frame1Data)
        XCTAssertEqual(frame1?["method"] as? String, "first")
        let partialTail = String(decoding: captured.suffix(5), as: UTF8.self)
        XCTAssertFalse(partialTail.contains("\n"))
        XCTAssertFalse(partialTail.contains("shouldNotWrite"))
    }

    private func testClosedPipeWriteHandlesEPIPEWithoutCrash() {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&inPipe), 0)
        XCTAssertEqual(Darwin.pipe(&outPipe), 0)
        // Close read end immediately so real Darwin.write triggers EPIPE.
        Darwin.close(outPipe[0])
        defer {
            Darwin.close(inPipe[0])
            Darwin.close(inPipe[1])
            Darwin.close(outPipe[1])
        }

        var closedCount = 0
        let transport = JsonRpcTransport(
            inputFD: inPipe[0],
            outputFD: outPipe[1],
            onOutputClosed: {
                closedCount += 1
            }
        )

        let r1 = transport.notify(method: "epipe/test", params: ["msg": "hello"])
        XCTAssertEqual(r1, .notWritten)
        XCTAssertTrue(transport.outputClosed)
        XCTAssertEqual(closedCount, 1)

        let r2 = transport.respond(id: 1, result: ["ok": true])
        XCTAssertEqual(r2, .notWritten)
        XCTAssertEqual(closedCount, 1)
    }

    private func testReverseRequestDisconnectedBeforeSend() {
        var writerCalls = 0
        var writtenCount = 0

        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, _, _ in
                writerCalls += 1
                errno = EPIPE
                return -1
            }
        )

        XCTAssertEqual(transport.notify(method: "boom", params: [:]), .notWritten)
        XCTAssertTrue(transport.outputClosed)
        let callsBefore = writerCalls

        let start = Date()
        let resp = transport.sendReverseRequest(
            method: "session/request_permission",
            params: ["sessionId": "s1"],
            timeout: 5.0,
            control: nil,
            onWritten: {
                writtenCount += 1
            }
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(resp)
        XCTAssertEqual(writtenCount, 0)
        XCTAssertEqual(writerCalls, callsBefore)
        XCTAssertTrue(elapsed < 0.5, "disconnected reverse request took \(elapsed)s")
    }

    private func testReverseRequestFailureDuringSendSkipsWaitAndOnWritten() {
        var writtenCount = 0
        var closedCount = 0
        var chunkStep = 0

        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, _, count in
                chunkStep += 1
                if chunkStep == 1 {
                    return min(4, count)
                }
                errno = EPIPE
                return -1
            },
            onOutputClosed: {
                closedCount += 1
            }
        )

        let start = Date()
        let resp = transport.sendReverseRequest(
            method: "session/request_permission",
            params: ["sessionId": "s1"],
            timeout: 5.0,
            control: TurnControl(),
            onWritten: {
                writtenCount += 1
            }
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertNil(resp)
        XCTAssertEqual(writtenCount, 0)
        XCTAssertEqual(closedCount, 1)
        XCTAssertTrue(transport.outputClosed)
        XCTAssertTrue(elapsed < 0.5, "failed reverse request must not wait for timeout, took \(elapsed)s")
    }

    private func testReverseRequestDisconnectedAfterSendWakesWaiterAndIgnoresLateReply() {
        let lock = NSLock()
        var writerCalls = 0
        var capturedRequestID: String?
        var writtenCount = 0
        var closedCount = 0
        var observedClosedInCallback = false
        var nestedNotifyResult: FrameWriteResult?
        let writtenSem = DispatchSemaphore(value: 0)
        let doneSem = DispatchSemaphore(value: 0)
        var reverseResult: [String: Any]?
        var reverseReturned = false

        weak var transportRef: JsonRpcTransport?
        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, base, count in
                lock.lock()
                writerCalls += 1
                let idx = writerCalls
                lock.unlock()

                if idx == 1 {
                    let data = Data(UnsafeRawBufferPointer(start: base, count: count))
                    if let nl = data.firstIndex(of: 0x0A),
                       let obj = try? JSONSerialization.jsonObject(with: data.prefix(upTo: nl)) as? [String: Any] {
                        lock.lock()
                        capturedRequestID = obj["id"] as? String
                        lock.unlock()
                    }
                    return count
                }
                errno = EPIPE
                return -1
            },
            onOutputClosed: {
                lock.lock()
                closedCount += 1
                lock.unlock()
                observedClosedInCallback = transportRef?.outputClosed ?? false
                transportRef?.cancelPendingReverseRequests()
                nestedNotifyResult = transportRef?.notify(method: "nested", params: [:])
            }
        )
        transportRef = transport

        let control = TurnControl()
        let start = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            let reply = transport.sendReverseRequest(
                method: "session/request_permission",
                params: ["sessionId": "s1"],
                timeout: 5.0,
                control: control,
                onWritten: {
                    lock.lock()
                    writtenCount += 1
                    lock.unlock()
                    writtenSem.signal()
                }
            )
            lock.lock()
            reverseResult = reply
            reverseReturned = true
            lock.unlock()
            doneSem.signal()
        }

        XCTAssertEqual(writtenSem.wait(timeout: .now() + 2.0), .success)
        lock.lock()
        let earlyReturned = reverseReturned
        lock.unlock()
        XCTAssertFalse(earlyReturned, "reverse request should still be waiting before disconnect")

        let disconnectRes = transport.notify(method: "session/update", params: ["seq": 2])
        XCTAssertEqual(disconnectRes, .notWritten)

        XCTAssertEqual(doneSem.wait(timeout: .now() + 1.0), .success, "disconnect must wake pending reverse request")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(elapsed < 1.5, "disconnect wake took \(elapsed)s")

        lock.lock()
        let finalReply = reverseResult
        let finalWrittenCount = writtenCount
        let finalClosedCount = closedCount
        let reqID = capturedRequestID
        lock.unlock()

        XCTAssertNil(finalReply)
        XCTAssertEqual(finalWrittenCount, 1)
        XCTAssertEqual(finalClosedCount, 1)
        XCTAssertTrue(observedClosedInCallback)
        XCTAssertEqual(nestedNotifyResult, .notWritten)

        if let reqID {
            XCTAssertTrue(transport.deliverIfResponse(["id": reqID, "result": ["late": true]]))
        }
        lock.lock()
        XCTAssertNil(reverseResult)
        lock.unlock()
    }

    private func testReverseRequestOnWrittenRunsOutsideLocksAndAllowsCancel() {
        var writtenCount = 0
        let control = TurnControl()
        let transport = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, _, count in count }
        )

        let start = Date()
        let reply = transport.sendReverseRequest(
            method: "session/request_permission",
            params: ["sessionId": "s1"],
            timeout: 5.0,
            control: control,
            onWritten: {
                writtenCount += 1
                control.cancel()
            }
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(reply)
        XCTAssertEqual(writtenCount, 1)
        XCTAssertTrue(elapsed < 0.5, "cancel inside onWritten took \(elapsed)s")
    }

    private func testProtocolDynamicDispatchReturnsWriteResults() {
        var shouldFail = false
        let concrete = JsonRpcTransport(
            inputFD: -1,
            outputFD: -1,
            writer: { _, _, count in
                if shouldFail {
                    errno = EPIPE
                    return -1
                }
                return count
            }
        )
        let proto: AcpTransport = concrete

        XCTAssertFalse(proto.outputClosed)
        XCTAssertEqual(proto.notify(method: "m1", params: [:]), .complete)
        XCTAssertEqual(proto.respond(id: 1, result: ["ok": true]), .complete)
        XCTAssertEqual(proto.respondError(id: 2, code: -32603, message: "e"), .complete)
        XCTAssertEqual(proto.respondError(id: 3, code: -32603, message: "e", data: ["code": "C"]), .complete)

        shouldFail = true
        XCTAssertEqual(proto.notify(method: "m2", params: [:]), .notWritten)
        XCTAssertTrue(proto.outputClosed)
        XCTAssertEqual(proto.respond(id: 4, result: [:]), .notWritten)
        XCTAssertEqual(proto.respondError(id: 5, code: -32603, message: "e"), .notWritten)
        XCTAssertEqual(proto.respondError(id: 6, code: -32603, message: "e", data: ["code": "C"]), .notWritten)
        XCTAssertNil(proto.sendReverseRequest(method: "req", params: [:], timeout: 1.0))
        XCTAssertNil(proto.sendReverseRequest(method: "req", params: [:], timeout: 1.0, control: TurnControl()))
    }
}
