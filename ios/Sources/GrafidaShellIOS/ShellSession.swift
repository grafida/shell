// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// A frame the session does not accept at this point (§5): the shell treats it like a protocol error.
enum SessionError: Error, Equatable, CustomStringConvertible {
    case firstFrameNotReady(String)
    case protocolMismatch(Int)
    case unexpectedFrame(String)
    case unsolicitedResponse(id: Int)
    case wrongResponseID(expected: Int, got: Int)
    case notReady
    case requestInFlight

    var description: String {
        switch self {
        case let .firstFrameNotReady(type): return "session: the first frame must be ready, got \(type)"
        case let .protocolMismatch(version): return "session: the worker speaks protocol \(version), this shell speaks \(FrameProtocol.version)"
        case let .unexpectedFrame(type): return "session: a shell does not accept \(type) frames here"
        case let .unsolicitedResponse(id): return "session: response \(id) answers no request"
        case let .wrongResponseID(expected, got): return "session: response \(got) while request \(expected) is in flight"
        case .notReady: return "session: the worker has not announced itself yet"
        case .requestInFlight: return "session: a request is already in flight"
        }
    }
}

/// The shell's role in the session (§5): `ready` first with protocol 1, then one request in flight at a time,
/// answered by a `response` with the same id, until `shutdown` or EOF.
struct ShellSession {
    enum State: Equatable {
        case awaitingReady
        case idle
        case inFlight(id: Int)
        case finished
    }

    enum Event: Equatable {
        case ready(ReadyInfo)
        case response(id: Int, ShellResponse)
        case shutdown
    }

    private(set) var state = State.awaitingReady
    private var lastID = 0

    /// Allocates the next request id; the session must be idle.
    mutating func beginRequest() throws -> Int {
        switch state {
        case .awaitingReady: throw SessionError.notReady
        case .inFlight: throw SessionError.requestInFlight
        case .finished: throw SessionError.unexpectedFrame("request")
        case .idle: break
        }

        lastID += 1
        state = .inFlight(id: lastID)

        return lastID
    }

    /// Feeds a frame the worker sent.
    mutating func receive(_ frame: Frame) throws -> Event {
        switch (state, frame) {
        case let (.awaitingReady, .ready(info)):
            guard info.protocolVersion == FrameProtocol.version else { throw SessionError.protocolMismatch(info.protocolVersion) }
            state = .idle

            return .ready(info)
        case (.awaitingReady, _):
            throw SessionError.firstFrameNotReady(Self.typeName(frame))
        case (_, .shutdown):
            state = .finished

            return .shutdown
        case let (.inFlight(id), .response(responseID, response)):
            guard responseID == id else { throw SessionError.wrongResponseID(expected: id, got: responseID) }
            state = .idle

            return .response(id: id, response)
        case let (_, .response(id, _)):
            throw SessionError.unsolicitedResponse(id: id)
        default:
            throw SessionError.unexpectedFrame(Self.typeName(frame))
        }
    }

    static func typeName(_ frame: Frame) -> String {
        switch frame {
        case .ready: return "ready"
        case .request: return "request"
        case .response: return "response"
        case .shutdown: return "shutdown"
        }
    }
}
